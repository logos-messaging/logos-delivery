{.push raises: [].}

## Backend-agnostic RLN plugin surface.
##
## Node core refers to RLN backends only through these types: a mounted
## backend is an `RlnPlugin` record of closures, and the factory selects the
## backend to mount by walking `RlnPluginDescriptor`s. Concrete backend names
## appear only in each backend's own directory and at the composition root
## (the factory's descriptor list); nothing here enumerates them.
##
## Node core reaches the per-message operations (`validateProof`,
## `generateProof`) through the record as well.

import chronos, results

import
  logos_delivery/waku/waku_core/[time, message/message], ./types, ./protocol_metrics

export results

type
  SpamHandler* =
    proc(wakuMessage: WakuMessage): void {.gcsafe, closure, raises: [Defect].}
    ## Called by the RLN relay validator for a message whose proof shows a
    ## rate-limit violation.

  RlnPlugin* = object
    ## Node core's handle on the mounted RLN backend. Closure fields may be
    ## nil when the backend has no such concept.
    name*: string ## for logs and metrics only, never for dispatch
    stop*: proc(): Future[void] {.gcsafe, raises: [].}
    isReady*: proc(): Future[bool] {.async: (raises: [CancelledError]), gcsafe.}
    status*: proc(): RateLimitStatus {.gcsafe, raises: [].}
      ## The last status the backend reported. `RateLimitStatusChangedEvent`
      ## announces each change. Nil for a backend that reports none, which then
      ## counts as `Ready`.
    onProofRejected*: proc() {.gcsafe, raises: [].}
      ## Called when a publish was rejected as RLN-invalid, so the backend can
      ## refresh whatever the proof was built against. Must not block: callers
      ## such as the send service do not wait for the refresh. Nil for
      ## backends without such a concept.
    validateProof*: proc(
      message: WakuMessage
    ): Future[Result[ValidationResult, RlnError]] {.gcsafe, raises: [].}
      ## Verdict on a received message's proof. An error means the backend
      ## could not decide; the relay validator then ignores the message
      ## instead of rejecting it.
    validateHistoricProof*: proc(
      message: WakuMessage
    ): Future[Result[ValidationResult, RlnError]] {.gcsafe, raises: [].}
      ## Verdict on the proof of a message that may be as old as the backend's
      ## historic range. Nil for a backend that can only validate a proof
      ## against its live window.
      ## The message that this call or `validateProof` first accepted for a
      ## proof is `Valid` here each time, so that store sync can archive a
      ## message that the node validated but did not store. Another message
      ## with that proof is a `Duplicate` here, and `validateProof` gives
      ## `Duplicate` for a proof that this call has accepted.
      ## An error means the backend could not decide.
    generateProof*: proc(message: WakuMessage): Future[Result[seq[byte], RlnError]] {.
      gcsafe, raises: []
    .}
      ## Proof for an outgoing message, as the bytes its `proof` field carries.
      ## Each backend derives the epoch its own way.
    proofSize*: Opt[int]
      ## The exact encoded length of a generated proof. Size checks use this
      ## value before generation reserves a message id.
    epochSizeSec*: Opt[uint64]
      ## The length of an epoch in seconds.
      ## Only a backend whose epoch index is `unixTime div epochSizeSec` sets it.
    onNodeStarted*: proc(): Future[void] {.async: (raises: [CancelledError]), gcsafe.}
      ## Called once the node has started. The backend handles its own
      ## failures; only cancellation reaches the caller. Nil for backends with
      ## nothing to do at that point.
    getEpochQuota*: proc(timestamp: uint64): Future[Result[EpochQuota, RlnError]] {.
      gcsafe, raises: []
    .}
      ## Budget snapshot for the epoch derived from `timestamp` (Unix seconds),
      ## so the epoch and the remaining budget cannot straddle an epoch
      ## boundary. The answer must count message ids spent before a restart:
      ## the backend that draws the ids owns that state and must persist it.
      ## Nil for backends that keep no budget.

  RlnCommonConf* = object
    ## Node-side RLN relay settings, independent of the mounted backend. A
    ## backend's own parameters live in its own config module and are
    ## captured by its descriptor's closures at the composition root.
    disableValidation*: bool
      ## When true, published messages still get proofs attached, but
      ## received messages are not validated — they pass through unchecked.

  RlnPluginDescriptor* = object
    ## One mountable backend, as seen by the factory's selection walk.
    name*: string
    matches*: proc(): bool {.gcsafe, raises: [].}
      ## True when this backend's configuration source is present.
    mount*: proc(): Future[Result[RlnPlugin, string]] {.gcsafe, raises: [].}

proc selectRlnPlugin*(
    descriptors: openArray[RlnPluginDescriptor], rlnRelay = Opt.none(bool)
): Result[Opt[RlnPluginDescriptor], string] =
  ## Picks the single backend whose configuration source is present. More
  ## than one match is a configuration error; none means RLN stays off.
  ## `rlnRelay` is `rln-relay` as set: `false` selects none, whichever would
  ## match; `true` makes none an error.
  if rlnRelay == Opt.some(false):
    return ok(Opt.none(RlnPluginDescriptor))
  var selected = Opt.none(RlnPluginDescriptor)
  for descriptor in descriptors:
    if not descriptor.matches():
      continue
    if selected.isSome():
      return err(
        "two RLN backends requested: both '" & selected.get().name & "' and '" &
          descriptor.name & "' configuration sources are present"
      )
    selected = Opt.some(descriptor)
  if selected.isNone() and rlnRelay == Opt.some(true):
    return err("rln-relay is on, but no RLN backend is configured")
  return ok(selected)

proc rateLimitStatus*(plugin: Opt[RlnPlugin]): RateLimitStatus =
  ## The status of the mounted backend, `Ready` without one.
  if plugin.isNone() or plugin.get().status.isNil():
    return RateLimitStatus.init(RateLimitState.Ready)
  return plugin.get().status()

func needsProof*(plugin: Opt[RlnPlugin], message: WakuMessage): bool =
  ## True when the mounted backend makes a proof for `message`.
  if message.proof.len > 0:
    return false
  let backend = plugin.valueOr:
    return false
  return not backend.generateProof.isNil()

proc messageForSizeCheck*(
    plugin: Opt[RlnPlugin], message: WakuMessage
): Result[WakuMessage, RlnError] =
  ## Returns a message with the generated proof length. It reserves no message id.
  if not plugin.needsProof(message):
    return ok(message)
  let size = plugin.get().proofSize.valueOr:
    return err(RlnError.permanent("the RLN backend does not declare its proof size"))
  if size <= 0:
    return err(RlnError.permanent("the RLN backend declares an invalid proof size"))
  var sizedMessage = message
  sizedMessage.proof = newSeq[byte](size)
  return ok(sizedMessage)

proc attachProof*(
    plugin: Opt[RlnPlugin], message: WakuMessage
): Future[Result[WakuMessage, RlnError]] {.async.} =
  ## Returns `message` carrying a proof from the mounted backend. A message
  ## that already has one is returned untouched, so a retry neither redraws a
  ## nonce nor changes the bytes. Without a backend that generates proofs the
  ## message passes through unproven.
  if not plugin.needsProof(message):
    return ok(message)

  logos_delivery_rln_proof_generation_duration_seconds.nanosecondTime:
    let generated = await plugin.get().generateProof(message)

  var msgWithProof = message
  msgWithProof.proof = generated.valueOr:
    logos_delivery_rln_errors_total.inc(labelValues = ["proof_generation"])
    return err(error)
  logos_delivery_rln_total_generated_proofs.inc()
  return ok(msgWithProof)

proc epochQuota*(
    plugin: Opt[RlnPlugin], timestamp: uint64
): Future[Result[EpochQuota, RlnError]] {.async.} =
  ## The mounted backend's budget snapshot for the epoch derived from
  ## `timestamp` (Unix seconds). NotReady without a backend, since one can
  ## mount later; Permanent when the backend keeps no budget.
  let backend = plugin.valueOr:
    return err(RlnError.notReady("no RLN backend is mounted"))
  if backend.getEpochQuota.isNil():
    return err(RlnError.permanent("the mounted RLN backend keeps no epoch budget"))
  return await backend.getEpochQuota(timestamp)

proc notifyProofRejected*(plugin: Opt[RlnPlugin]): bool =
  ## Tells the mounted backend that a publish was rejected as RLN-invalid, so
  ## it can refresh whatever proofs are built against. False when there is no
  ## backend or it has no such hook.
  let backend = plugin.valueOr:
    return false
  if backend.onProofRejected.isNil():
    return false
  backend.onProofRejected()
  return true

{.pop.}
