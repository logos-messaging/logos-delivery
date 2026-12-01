{.push raises: [].}

## `RlnInterface` backend over the external RLN plugin (`./transport`).
## Implementation-agnostic: the library never names a membership or a registry,
## never configures the backend and never starts it — the host owns all of that
## and supplies whatever its implementation needs when it forwards a call.
## Calls fail NotReady until the host has installed its plugin
## (`logosdelivery_rln_set_plugin`).

import std/json
import chronos, chronicles, results
import stew/byteutils
import logos_delivery/waku/waku_core/message/message
import ../types, ../signal, ./transport
import ../rln_api, ../rln_plugin

export types

logScope:
  topics = "waku rln lez"

type RlnLez* = ref object
  ## The typed calls below are the RlnInterface backend proper. The single
  ## field is the node's cached view of whether it may send: the host's
  ## implementation knows which membership that refers to.
  membershipVerified*: bool
    ## The membership check has passed once; `attachRlnProof` skips the
    ## registry read on later sends.

proc init*(T: type RlnLez): T =
  RlnLez()

proc toRlnError(transportErr: string): RlnError =
  ## Transport-level failures never carry a wire error object: no callbacks
  ## installed yet is NotReady by the contract; timeouts and alloc failures
  ## are retryable.
  if transportErr == "RLN module not registered":
    RlnError.notReady(transportErr)
  else:
    RlnError.transient(transportErr)

proc getMembershipState*(
    m: RlnLez
): Future[Result[MembershipState, RlnError]] {.async: (raises: [CancelledError]).} =
  let response = (await rlnGetMembershipState()).valueOr:
    return err(toRlnError(error))
  return parseRlnMembershipState(response)

proc getEpochQuota*(
    m: RlnLez, timestamp: uint64
): Future[Result[EpochQuota, RlnError]] {.async: (raises: [CancelledError]).} =
  let response = (await rlnGetEpochQuota(timestamp)).valueOr:
    return err(toRlnError(error))
  return parseRlnEpochQuota(response)

const LezSingleMessageIdTag = 0x00'u8
  ## zerokit's `SingleV1` serialization tag, which the module's blob carries
  ## right after the Groth16 proof.

func readField(blob: openArray[byte], index: int): array[RlnFieldElementSize, byte] =
  ## Reads the `index`-th public value that follows the tag byte.
  let start = RlnZkProofSize + 1 + index * RlnFieldElementSize
  var field: array[RlnFieldElementSize, byte]
  for i in 0 ..< RlnFieldElementSize:
    field[i] = blob[start + i]
  return field

func toLezBlob*(proof: RateLimitProof): array[RlnProofSize, byte] =
  ## Joins `proof` into the blob that the RLN module exchanges: the Groth16
  ## proof, the tag byte, then root, external nullifier, share x, share y and
  ## nullifier. `epoch` is not part of the blob.
  var blob: array[RlnProofSize, byte]
  for i in 0 ..< RlnZkProofSize:
    blob[i] = proof.proof[i]
  blob[RlnZkProofSize] = LezSingleMessageIdTag
  var offset = RlnZkProofSize + 1
  for value in [
    proof.root, proof.externalNullifier, proof.shareX, proof.shareY, proof.nullifier
  ]:
    for i in 0 ..< RlnFieldElementSize:
      blob[offset + i] = value[i]
    offset += RlnFieldElementSize
  return blob

func fromLezBlob*(blob: openArray[byte]): Result[RateLimitProof, RlnError] =
  ## Splits the RLN module's blob into the proof fields; `epoch` stays empty.
  ## Another length or tag is a format this node cannot read, so the error is
  ## `Permanent`.
  if blob.len != RlnProofSize:
    return err(
      RlnError.permanent(
        "the RLN proof is " & $blob.len & " bytes, expected " & $RlnProofSize
      )
    )
  if blob[RlnZkProofSize] != LezSingleMessageIdTag:
    return err(
      RlnError.permanent(
        "the RLN proof has serialization tag " & $blob[RlnZkProofSize] & ", expected " &
          $LezSingleMessageIdTag
      )
    )
  var proof = RateLimitProof(
    root: blob.readField(0),
    externalNullifier: blob.readField(1),
    shareX: blob.readField(2),
    shareY: blob.readField(3),
    nullifier: blob.readField(4),
  )
  for i in 0 ..< RlnZkProofSize:
    proof.proof[i] = blob[i]
  return ok(proof)

proc generateProof*(
    m: RlnLez, signal: seq[byte], timestamp: uint64
): Future[Result[RateLimitProof, RlnError]] {.async: (raises: [CancelledError]).} =
  let response = (await rlnGenerateProof(signal.toHex(), timestamp)).valueOr:
    return err(toRlnError(error))
  let blob = ?parseRlnGeneratedProof(response)
  return fromLezBlob(blob)

proc validateProof*(
    m: RlnLez, signal: seq[byte], timestamp: uint64, proof: RateLimitProof
): Future[Result[ValidationResult, RlnError]] {.async: (raises: [CancelledError]).} =
  let proofJson = $(%*{"proof": proof.toLezBlob().toHex()})
  let response = (await rlnValidateProof(signal.toHex(), timestamp, proofJson)).valueOr:
    return err(toRlnError(error))
  return parseRlnValidationResult(response)

static:
  doAssert RlnLez is RlnInterface

proc verifyMembership*(
    w: RlnLez
): Future[Result[MembershipStatus, string]] {.async: (raises: [CancelledError]).} =
  ## Reads the membership state from the host's implementation; a usable
  ## result (Active/GracePeriod) sets `membershipVerified`.
  let state = (await w.getMembershipState()).valueOr:
    return err($error)
  if state.status.isUsable():
    w.membershipVerified = true
  return ok(state.status)

proc toRlnPlugin*(lez: RlnLez): RlnPlugin =
  ## The node's handle on this backend (`node.rlnPlugin`). The host owns the
  ## backend's lifecycle, health and proof refresh, so those closures stay nil.
  proc validate(
      message: WakuMessage
  ): Future[Result[ValidationResult, RlnError]] {.async.} =
    ## Local checks, then the host's verdict over `./transport`.
    if message.timestamp < 0:
      trace "RLN validator reject", error = "Negative message timestamp"
      return ok(ValidationResult(verdict: ProofVerdict.Invalid))
    let proof = fromLezBlob(message.proof).valueOr:
      trace "RLN validator reject", error = $error
      return ok(ValidationResult(verdict: ProofVerdict.Invalid))
    let timestamp = uint64(message.timestamp div 1_000_000_000)
    return await lez.validateProof(message.toRLNSignal(), timestamp, proof)

  proc generate(message: WakuMessage): Future[Result[seq[byte], RlnError]] {.async.} =
    ## The membership gate, then the host's proof over `./transport`. A passed
    ## gate is cached on `lez`, which `nodeStarted` below also sets.
    if message.timestamp <= 0:
      return err(RlnError.permanent("the message has not been timestamped"))
    let timestamp = uint64(message.timestamp div 1_000_000_000)

    if not lez.membershipVerified:
      let status = (await lez.verifyMembership()).valueOr:
        return err(RlnError.transient("could not verify the RLN membership: " & error))
      if not lez.membershipVerified:
        return err(RlnError.notReady("no usable RLN membership: " & $status))

    let proof = ?(await lez.generateProof(message.toRLNSignal(), timestamp))
    return ok(@(proof.toLezBlob()))

  proc quota(timestamp: uint64): Future[Result[EpochQuota, RlnError]] {.async.} =
    return await lez.getEpochQuota(timestamp)

  proc nodeStarted(): Future[void] {.async: (raises: [CancelledError]).} =
    ## The node's first call to the host. Membership only gates sending, so no
    ## outcome stops startup: a validate-only node has no membership, and a
    ## Pending one can settle later. An error means the host did not answer:
    ## NotReady when its backend is not initialised, Transient for a timeout.
    ## A pass is cached on `lez` so the send path skips the registry read;
    ## anything else is retried per send.
    let membershipRes = await lez.verifyMembership()
    if membershipRes.isErr():
      warn "RLN backend did not answer the startup membership check; sends and proof validation fail until it does",
        error = membershipRes.error
    elif not membershipRes.get().isUsable():
      notice "No usable RLN membership; proof validation is unaffected, sends fail until it is active",
        status = $membershipRes.get()
    else:
      info "RLN membership verified", status = $membershipRes.get()

  return RlnPlugin(
    name: "external",
    validateProof: validate,
    generateProof: generate,
    proofSize: Opt.some(RlnProofSize),
    getEpochQuota: quota,
    onNodeStarted: nodeStarted,
  )

proc rlnLezDescriptor*(): RlnPluginDescriptor =
  ## Selected when the host has installed its RLN plugin over the C ABI
  ## (`logosdelivery_rln_set_plugin`); the host owns the backend's parameters.
  ## Registration is all that selection checks: mounting makes no call to the
  ## host, so whether its backend is initialised first shows in `nodeStarted`.
  proc present(): bool =
    rlnPluginRegistered()

  proc mount(): Future[Result[RlnPlugin, string]] {.async.} =
    return ok(RlnLez.init().toRlnPlugin())

  return RlnPluginDescriptor(name: "external", matches: present, mount: mount)

{.pop.}
