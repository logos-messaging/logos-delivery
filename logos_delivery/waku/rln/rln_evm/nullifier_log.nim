{.push raises: [].}

import std/tables
import chronicles, results

import ./types, ./protocol_types, ./conversion_utils, ./proof

logScope:
  topics = "waku rln nullifier_log"

proc checkNullifier*(
    rlnEvm: RlnEvm, epoch: Epoch, proofMetadata: ProofMetadata
): NullifierCheck =
  ## Compares `proofMetadata` with the record that the `nullifierLog` of `rlnEvm`
  ## holds for the same epoch and nullifier.
  let nullifier = proofMetadata.nullifier
  if not rlnEvm.nullifierLog.hasKey(epoch):
    return NullifierCheck.Unseen
  try:
    if not rlnEvm.nullifierLog[epoch].hasKey(nullifier):
      return NullifierCheck.Unseen
    if rlnEvm.nullifierLog[epoch][nullifier].shareX == proofMetadata.shareX:
      return NullifierCheck.Duplicate
    return NullifierCheck.RateLimitViolation
  except KeyError:
    raiseAssert "both keys were found before the lookup: " & getCurrentExceptionMsg()

proc updateLog*(
    rlnEvm: RlnEvm, epoch: Epoch, proofMetadata: ProofMetadata
): Result[void, string] =
  ## saves supplied proofMetadata `proofMetadata`
  ## in the `nullifierLog` of the `rlnEvm`
  ## Returns an error if it cannot update the log

  # check if the epoch exists
  if not rlnEvm.nullifierLog.hasKeyOrPut(
    epoch, {proofMetadata.nullifier: proofMetadata}.toTable()
  ):
    return ok()

  try:
    # check if an identical record exists
    if rlnEvm.nullifierLog[epoch].hasKeyOrPut(proofMetadata.nullifier, proofMetadata):
      # the above condition could be `discarded` but it is kept for clarity, that slashing will
      # be implemented here
      # TODO: slashing logic
      return ok()
    return ok()
  except KeyError:
    return
      err("the epoch was not found: " & getCurrentExceptionMsg()) # should never happen

proc clearNullifierLog*(rlnEvm: RlnEvm) =
  # clear the epochs that are too far from the current one to be validated
  # against: rlnMaxEpochGap ahead of it, pastEpochGap behind it
  let currentEpoch = fromEpoch(rlnEvm.getCurrentEpoch())

  # The oldest historic timestamp can lie one timestamp gap before the range,
  # and neither end of that span has to fall on an epoch boundary: + 2.
  let pastEpochGap =
    if rlnEvm.rlnHistoricRangeSec == 0:
      # No historic validation: the live epoch gap is enough.
      rlnEvm.rlnMaxEpochGap
    else:
      max(
        rlnEvm.rlnMaxEpochGap,
        (rlnEvm.rlnHistoricRangeSec + rlnEvm.rlnMaxTimestampGap) div
          rlnEvm.rlnEpochSizeSec + 2,
      )

  var epochsToRemove: seq[Epoch] = @[]
  for epoch in rlnEvm.nullifierLog.keys():
    let epochInt = fromEpoch(epoch)

    # clean all epochs that are rlnMaxEpochGap after or pastEpochGap before the current epoch
    if (currentEpoch + rlnEvm.rlnMaxEpochGap) <= epochInt or
        epochInt <= (currentEpoch - pastEpochGap):
      epochsToRemove.add(epoch)

  for epochRemove in epochsToRemove:
    trace "clearing epochs from the nullifier log",
      currentEpoch = currentEpoch, cleanedEpoch = fromEpoch(epochRemove)
    rlnEvm.nullifierLog.del(epochRemove)
