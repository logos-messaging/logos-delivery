{.push raises: [].}

import std/tables
import chronicles, results

import ./types, ./protocol_types, ./conversion_utils, ./proof

logScope:
  topics = "waku rln nullifier_log"

proc checkNullifier*(
    rlnEvm: RlnEvm, epoch: Epoch, proofMetadata: ProofMetadata
): Result[NullifierCheck, string] =
  ## Looks up `proofMetadata`'s nullifier in the log of `epoch` and judges a
  ## logged one by its `shareX`, as RLN-API `validate_proof` does.
  if not rlnEvm.nullifierLog.hasKey(epoch):
    return ok(NullifierCheck.Unseen)
  try:
    if not rlnEvm.nullifierLog[epoch].hasKey(proofMetadata.nullifier):
      return ok(NullifierCheck.Unseen)
    if rlnEvm.nullifierLog[epoch][proofMetadata.nullifier].shareX == proofMetadata.shareX:
      return ok(NullifierCheck.Retransmission)
    return ok(NullifierCheck.DoubleSignal)
  except KeyError:
    return err("the epoch was not found: " & getCurrentExceptionMsg())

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
  # clear the first MaxEpochGap epochs of the nullifer log
  # if more than MaxEpochGap epochs are in the log
  let currentEpoch = fromEpoch(rlnEvm.getCurrentEpoch())

  var epochsToRemove: seq[Epoch] = @[]
  for epoch in rlnEvm.nullifierLog.keys():
    let epochInt = fromEpoch(epoch)

    # clean all epochs that are +- rlnMaxEpochGap from the current epoch
    if (currentEpoch + rlnEvm.rlnMaxEpochGap) <= epochInt or
        epochInt <= (currentEpoch - rlnEvm.rlnMaxEpochGap):
      epochsToRemove.add(epoch)

  for epochRemove in epochsToRemove:
    trace "clearing epochs from the nullifier log",
      currentEpoch = currentEpoch, cleanedEpoch = fromEpoch(epochRemove)
    rlnEvm.nullifierLog.del(epochRemove)
