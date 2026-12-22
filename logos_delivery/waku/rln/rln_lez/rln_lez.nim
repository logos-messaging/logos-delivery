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
import brokers/broker_context
import logos_delivery/api/events/kernel_events
import logos_delivery/waku/waku_core/message/message
import ../types, ../signal, ./transport
import ../rln_api, ../rln_plugin

export types

logScope:
  topics = "waku rln lez"

const StatusReadRetryInterval = 5.seconds
  ## The pause before `watchStatus` reads the status again after a failed read.

type RlnLez* = ref object
  ## The typed calls below are the RlnInterface backend proper. The fields are
  ## the node's cached view of whether it may send: the host's implementation
  ## knows which membership that refers to.
  membershipVerified*: bool
    ## The membership check has passed once; `attachRlnProof` skips the
    ## registry read on later sends. Unused with a host that reports a status.
  status: RateLimitStatus ## The last status the host reported.
  brokerCtx: Opt[BrokerContext] ## Where `RateLimitStatusChangedEvent` goes.
  statusHandle: Future[void].Raising([CancelledError])

proc init*(T: type RlnLez, brokerCtx = Opt.none(BrokerContext)): T =
  RlnLez(brokerCtx: brokerCtx, status: RateLimitStatus.init(RateLimitState.Pending))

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

proc generateProof*(
    m: RlnLez, signal: seq[byte], timestamp: uint64
): Future[Result[RateLimitProof, RlnError]] {.async: (raises: [CancelledError]).} =
  let response = (await rlnGenerateProof(signal.toHex(), timestamp)).valueOr:
    return err(toRlnError(error))
  let blob = ?parseRlnGeneratedProof(response)
  # `proof` is the authoritative canonical serialization; the decoded
  # public-value view stays zeroed — the module recomputes it on verification.
  var proof = RateLimitProof()
  copyMem(addr proof.proof[0], unsafeAddr blob[0], RlnProofSize)
  return ok(proof)

proc validateProof*(
    m: RlnLez, signal: seq[byte], timestamp: uint64, proof: RateLimitProof
): Future[Result[ValidationResult, RlnError]] {.async: (raises: [CancelledError]).} =
  let proofJson = $(%*{"proof": proof.proof.toHex()})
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

proc applyStatus(lez: RlnLez, statusJson: string): bool =
  ## Takes a status from the host. False when it cannot be read.
  let status = parseRlnStatus(statusJson).valueOr:
    warn "Unreadable status from the RLN backend", error = $error
    return false
  if status == lez.status:
    return true
  info "RLN backend status", state = $status.state, detail = status.detail
  lez.status = status
  if lez.brokerCtx.isSome():
    RateLimitStatusChangedEvent.emit(lez.brokerCtx.get(), status)
  return true

proc watchStatus(lez: RlnLez) {.async: (raises: [CancelledError]).} =
  ## Reads the host's status once, then follows the statuses it reports. A
  ## status reported during the read is the newer one, so it wins.
  let watch = RlnStatusWatch.new().valueOr:
    error "Cannot follow the status of the RLN backend", error = error
    return
  defer:
    watch.close()

  var
    seen = 0'u64
    known = false
  while true:
    let reported = rlnStatusSince(seen)
    if reported.isSome():
      seen = reported.get().serial
      known = lez.applyStatus(reported.get().json) or known
      continue

    if not known:
      let before = rlnStatusSerial()
      let reply = await rlnGetStatus()
      if rlnStatusSerial() != before:
        continue
      known = reply.isOk() and lez.applyStatus(reply.get())
      if not known:
        debug "The RLN backend did not give its status", error = reply.errorOr("")
        await sleepAsync(StatusReadRetryInterval)
      continue

    try:
      await watch.wait()
    except AsyncError as exc:
      error "Cannot follow the status of the RLN backend", error = exc.msg
      return

proc toRlnPlugin*(lez: RlnLez): RlnPlugin =
  ## The node's handle on this backend (`node.rlnPlugin`). The host owns the
  ## backend's lifecycle, health and proof refresh, so those closures stay nil.
  let reportsStatus = rlnPluginReportsStatus()

  proc validate(
      message: WakuMessage
  ): Future[Result[ValidationResult, RlnError]] {.async.} =
    ## Local checks, then the host's verdict over `./transport`.
    if message.timestamp < 0:
      trace "RLN validator reject", error = "Negative message timestamp"
      return ok(ValidationResult(verdict: ProofVerdict.Invalid))
    if message.proof.len == 0:
      trace "RLN validator reject", error = "Message has no RLN proof"
      return ok(ValidationResult(verdict: ProofVerdict.Invalid))
    let timestamp = uint64(message.timestamp div 1_000_000_000)

    let proofJson = $(%*{"proof": message.proof.toHex()})
    let response = (
      await rlnValidateProof(message.toRLNSignal().toHex(), timestamp, proofJson)
    ).valueOr:
      return err(toRlnError(error))
    return parseRlnValidationResult(response)

  proc generate(message: WakuMessage): Future[Result[seq[byte], RlnError]] {.async.} =
    ## The status or membership gate, then the host's proof over `./transport`.
    ## A passed membership gate is cached on `lez`, which `nodeStarted` below
    ## also sets.
    if message.timestamp <= 0:
      return err(RlnError.permanent("the message has not been timestamped"))
    let timestamp = uint64(message.timestamp div 1_000_000_000)

    if reportsStatus:
      if lez.status.state != RateLimitState.Ready:
        return err(RlnError.notReady("the RLN backend is " & $lez.status.state))
    elif not lez.membershipVerified:
      let status = (await lez.verifyMembership()).valueOr:
        return err(RlnError.transient("could not verify the RLN membership: " & error))
      if not lez.membershipVerified:
        return err(RlnError.notReady("no usable RLN membership: " & $status))

    let response = (await rlnGenerateProof(message.toRLNSignal().toHex(), timestamp)).valueOr:
      return err(toRlnError(error))
    return parseRlnGeneratedProof(response)

  proc quota(timestamp: uint64): Future[Result[EpochQuota, RlnError]] {.async.} =
    return await lez.getEpochQuota(timestamp)

  proc nodeStarted(): Future[void] {.async: (raises: [CancelledError]).} =
    ## The node's first call to the host. Membership only gates sending, so no
    ## outcome stops startup: a validate-only node has no membership, and a
    ## Pending one can settle later. An error means the host did not answer:
    ## NotReady when its backend is not initialised, Transient for a timeout.
    ## A pass is cached on `lez` so the send path skips the registry read;
    ## anything else is retried per send. A host that reports a status says the
    ## same through it, so there the status is followed instead.
    if reportsStatus:
      lez.statusHandle = lez.watchStatus()
      return
    let membershipRes = await lez.verifyMembership()
    if membershipRes.isErr():
      warn "RLN backend did not answer the startup membership check; sends and proof validation fail until it does",
        error = membershipRes.error
    elif not membershipRes.get().isUsable():
      notice "No usable RLN membership; proof validation is unaffected, sends fail until it is active",
        status = $membershipRes.get()
    else:
      info "RLN membership verified", status = $membershipRes.get()

  proc stopWatching(): Future[void] {.async.} =
    if not lez.statusHandle.isNil():
      await lez.statusHandle.cancelAndWait()
      lez.statusHandle = nil

  var plugin = RlnPlugin(
    name: "external",
    validateProof: validate,
    generateProof: generate,
    proofSize: Opt.some(RlnProofSize),
    getEpochQuota: quota,
    onNodeStarted: nodeStarted,
  )
  if reportsStatus:
    plugin.stop = stopWatching
    plugin.status = proc(): RateLimitStatus =
      lez.status
  return plugin

proc rlnLezDescriptor*(brokerCtx: BrokerContext): RlnPluginDescriptor =
  ## Selected when the host has installed its RLN plugin over the C ABI
  ## (`logosdelivery_rln_set_plugin`); the host owns the backend's parameters.
  ## Registration is all that selection checks: mounting makes no call to the
  ## host, so whether its backend is initialised first shows in `nodeStarted`.
  ## `brokerCtx` is the node's context, where the backend's status changes go.
  proc present(): bool =
    rlnPluginRegistered()

  proc mount(): Future[Result[RlnPlugin, string]] {.async.} =
    return ok(RlnLez.init(Opt.some(brokerCtx)).toRlnPlugin())

  return RlnPluginDescriptor(name: "external", matches: present, mount: mount)

{.pop.}
