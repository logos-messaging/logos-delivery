## FFI transport to the external RLN module: one typed C callback per RLN
## function; every result returns as JSON via `logosdelivery_rln_response`.
## Wire contract: `library/liblogosdelivery_rln.h`.
## `node_api.nim` imports this module to keep the C entry points compiled in.
##
## Host callbacks may complete on a foreign thread, so the crossing uses
## `ThreadSignalPtr` + `allocShared` only, with one `Lock` over the callback
## table and in-flight list.

import std/[json, locks]
import chronos, chronos/threadsync, results
import stew/byteutils
import ../types

export types

type
  LogosDeliveryRlnGetMembershipStateFn* =
    proc(reqId: uint64, userData: pointer) {.cdecl, gcsafe, raises: [].}

  LogosDeliveryRlnGetEpochQuotaFn* = proc(
    reqId: uint64, timestamp: uint64, userData: pointer
  ) {.cdecl, gcsafe, raises: [].}

  LogosDeliveryRlnGenerateProofFn* = proc(
    reqId: uint64, signalHex: cstring, timestamp: uint64, userData: pointer
  ) {.cdecl, gcsafe, raises: [].}

  LogosDeliveryRlnValidateProofFn* = proc(
    reqId: uint64,
    signalHex: cstring,
    timestamp: uint64,
    proofJson: cstring,
    userData: pointer,
  ) {.cdecl, gcsafe, raises: [].}

  LogosDeliveryRlnGetStatusFn* =
    proc(reqId: uint64, userData: pointer) {.cdecl, gcsafe, raises: [].}

  LogosDeliveryMixRlnCallFn = proc(
    reqId: uint64, methodName, argsJson: cstring, userData: pointer
  ) {.cdecl, gcsafe, raises: [].}

  LogosDeliveryRlnPlugin* = object
    get_membership_state*: LogosDeliveryRlnGetMembershipStateFn
    get_epoch_quota*: LogosDeliveryRlnGetEpochQuotaFn
    generate_proof*: LogosDeliveryRlnGenerateProofFn
    validate_proof*: LogosDeliveryRlnValidateProofFn
    get_status*: LogosDeliveryRlnGetStatusFn

  Pending = object
    reqId: uint64
    signal: ThreadSignalPtr # how the awaiting call gets woken
    resultBuf: cstring # allocShared copy of the host's JSON result; nil until answered
    completed: bool
    mixRequest: bool
    next: ptr Pending # intrusive in-flight list — no GC memory, cross-thread safe

  StatusWatch = object
    signal: ThreadSignalPtr
    next: ptr StatusWatch

  RlnStatusWatch* = ptr StatusWatch
    ## Wakes its owner when the host reports a status. One per mounted backend.

# The host may report a status from a thread that Nim did not create, where
# `allocShared` has no allocator to use.
proc c_malloc(size: csize_t): pointer {.importc: "malloc", header: "<stdlib.h>".}
proc c_free(p: pointer) {.importc: "free", header: "<stdlib.h>".}

var
  gLock: Lock
  gPlugin: LogosDeliveryRlnPlugin # all-nil struct = "no plugin installed"
  gUserData: pointer
  gPending: ptr Pending # head of the in-flight request list
  gNextReqId: uint64
  gMixCall: LogosDeliveryMixRlnCallFn
  gMixUserData: pointer
  gRegistered: bool # a plugin has been installed
  gStatusJson: cstring # c_malloc copy of the last status the host reported
  gStatusSerial: uint64 # counts the reported statuses
  gStatusWatches: ptr StatusWatch

initLock(gLock)

# --- transport primitives -----------------------------------------------------

proc newPending(): ptr Pending =
  ## Allocate a pending node with a fresh signal. nil on signal-alloc failure.
  let p = cast[ptr Pending](allocShared0(sizeof(Pending)))
  p.signal = ThreadSignalPtr.new().valueOr:
    deallocShared(p)
    return nil
  p

proc linkPending(p: ptr Pending) =
  ## Assign `p` a req id and link it into the in-flight list. Caller holds gLock.
  p.reqId = gNextReqId
  inc gNextReqId
  p.next = gPending
  gPending = p

proc unlinkPending(target: ptr Pending) =
  ## Remove `target` from the in-flight list. Caller holds gLock. Safe if unlinked.
  if gPending == target:
    gPending = target.next
    return
  var p = gPending
  while not p.isNil and p.next != target:
    p = p.next
  if not p.isNil:
    p.next = target.next

const
  RlnTimeoutOverhead = 10.seconds
  RlnLocalTimeout = 5.seconds + RlnTimeoutOverhead
  RlnRegistryReadTimeout = 90.seconds + RlnTimeoutOverhead

func mixRlnTimeout(methodName: string): Duration =
  case methodName
  of "register_membership", "generate_proof", "get_registry_parameters",
      "get_membership_state", "get_merkle_proof", "get_valid_roots":
    RlnRegistryReadTimeout
  else:
    RlnLocalTimeout

proc awaitResult(
    p: ptr Pending, timeout: Duration
): Future[Result[string, string]] {.async: (raises: [CancelledError]).} =
  ## Await the host's response for an already-registered node; always unlinks + frees.
  defer:
    withLock gLock:
      unlinkPending(p)
    discard p.signal.close()
    if not p.resultBuf.isNil:
      deallocShared(p.resultBuf)
    deallocShared(p)

  let answered = await p.signal.wait().withTimeout(timeout)
  if not answered:
    return err("timeout")
  if not p.completed:
    return err("RLN module unregistered while awaiting response")
  return ok($p.resultBuf)

# --- outbound calls (one per RLN function) ------------------------------------
# Each: allocate + register a pending node, capture its callback + userData under
# the lock, fire the callback (outside the lock, so a synchronous host response
# can't deadlock), then await the JSON result.

proc rlnGetMembershipState*(): Future[Result[string, string]] {.
    async: (raises: [CancelledError])
.} =
  var cb: LogosDeliveryRlnGetMembershipStateFn
  var ud: pointer
  let pending = newPending()
  if pending.isNil:
    return err("failed to allocate RLN request")
  withLock gLock:
    cb = gPlugin.get_membership_state
    if cb.isNil:
      discard pending.signal.close()
      deallocShared(pending)
      return err("RLN module not registered")
    ud = gUserData
    linkPending(pending)
  cb(pending.reqId, ud)
  return await awaitResult(pending, RlnRegistryReadTimeout)

proc rlnGetEpochQuota*(
    timestamp: uint64
): Future[Result[string, string]] {.async: (raises: [CancelledError]).} =
  var cb: LogosDeliveryRlnGetEpochQuotaFn
  var ud: pointer
  let pending = newPending()
  if pending.isNil:
    return err("failed to allocate RLN request")
  withLock gLock:
    cb = gPlugin.get_epoch_quota
    if cb.isNil:
      discard pending.signal.close()
      deallocShared(pending)
      return err("RLN module not registered")
    ud = gUserData
    linkPending(pending)
  cb(pending.reqId, timestamp, ud)
  return await awaitResult(pending, RlnLocalTimeout)

proc rlnGenerateProof*(
    signalHex: string, timestamp: uint64
): Future[Result[string, string]] {.async: (raises: [CancelledError]).} =
  var cb: LogosDeliveryRlnGenerateProofFn
  var ud: pointer
  let pending = newPending()
  if pending.isNil:
    return err("failed to allocate RLN request")
  withLock gLock:
    cb = gPlugin.generate_proof
    if cb.isNil:
      discard pending.signal.close()
      deallocShared(pending)
      return err("RLN module not registered")
    ud = gUserData
    linkPending(pending)
  cb(pending.reqId, signalHex.cstring, timestamp, ud)
  return await awaitResult(pending, RlnRegistryReadTimeout)

proc rlnValidateProof*(
    signalHex: string, timestamp: uint64, proofJson: string
): Future[Result[string, string]] {.async: (raises: [CancelledError]).} =
  var cb: LogosDeliveryRlnValidateProofFn
  var ud: pointer
  let pending = newPending()
  if pending.isNil:
    return err("failed to allocate RLN request")
  withLock gLock:
    cb = gPlugin.validate_proof
    if cb.isNil:
      discard pending.signal.close()
      deallocShared(pending)
      return err("RLN module not registered")
    ud = gUserData
    linkPending(pending)
  cb(pending.reqId, signalHex.cstring, timestamp, proofJson.cstring, ud)
  return await awaitResult(pending, RlnLocalTimeout)

proc rlnGetStatus*(): Future[Result[string, string]] {.
    async: (raises: [CancelledError])
.} =
  var cb: LogosDeliveryRlnGetStatusFn
  var ud: pointer
  let pending = newPending()
  if pending.isNil:
    return err("failed to allocate RLN request")
  withLock gLock:
    cb = gPlugin.get_status
    if cb.isNil:
      discard pending.signal.close()
      deallocShared(pending)
      return err("RLN module not registered")
    ud = gUserData
    linkPending(pending)
  cb(pending.reqId, ud)
  return await awaitResult(pending, RlnLocalTimeout)

proc new*(T: type RlnStatusWatch): Result[T, string] =
  let watch = cast[ptr StatusWatch](allocShared0(sizeof(StatusWatch)))
  watch.signal = ThreadSignalPtr.new().valueOr:
    deallocShared(watch)
    return err(error)
  withLock gLock:
    watch.next = gStatusWatches
    gStatusWatches = watch
  return ok(watch)

proc close*(watch: RlnStatusWatch) =
  withLock gLock:
    if gStatusWatches == watch:
      gStatusWatches = watch.next
    else:
      var w = gStatusWatches
      while not w.isNil and w.next != watch:
        w = w.next
      if not w.isNil:
        w.next = watch.next
  discard watch.signal.close()
  deallocShared(watch)

proc wait*(
    watch: RlnStatusWatch
): Future[void] {.async: (raises: [CancelledError, AsyncError]).} =
  ## Returns once the host has reported a status since the last `wait`.
  await watch.signal.wait()

proc rlnStatusSerial*(): uint64 =
  withLock gLock:
    return gStatusSerial

proc rlnStatusSince*(serial: uint64): Opt[tuple[serial: uint64, json: string]] =
  ## The last status the host reported, unless `serial` already covers it.
  withLock gLock:
    if gStatusSerial == serial or gStatusJson.isNil:
      return Opt.none(tuple[serial: uint64, json: string])
    return Opt.some((serial: gStatusSerial, json: $gStatusJson))

proc rlnMixCall*(
    methodName: string, args: JsonNode
): Future[Result[JsonNode, string]] {.async: (raises: [CancelledError]).} =
  var cb: LogosDeliveryMixRlnCallFn
  var ud: pointer
  let pending = newPending()
  if pending.isNil:
    return err("failed to allocate Mix RLN request")
  withLock gLock:
    cb = gMixCall
    if cb.isNil:
      discard pending.signal.close()
      deallocShared(pending)
      return err("Mix RLN module callback not installed")
    var count = 0
    var active = gPending
    while not active.isNil:
      if active.mixRequest:
        inc count
      active = active.next
    if count >= 64:
      discard pending.signal.close()
      deallocShared(pending)
      return err("Too many pending Mix RLN requests")
    ud = gMixUserData
    pending.mixRequest = true
    linkPending(pending)
  let encoded = $args
  cb(pending.reqId, methodName.cstring, encoded.cstring, ud)
  let raw = (await awaitResult(pending, mixRlnTimeout(methodName))).valueOr:
    return err(error)
  try:
    return ok(parseJson(raw))
  except CatchableError as exc:
    return err("Invalid Mix RLN reply: " & exc.msg)

proc logosdelivery_mix_rln_set_callback*(
    callback: LogosDeliveryMixRlnCallFn, userData: pointer
): cint {.exportc, cdecl, dynlib.} =
  withLock gLock:
    gMixCall = callback
    gMixUserData = userData
    if callback.isNil:
      var p = gPending
      while not p.isNil:
        if p.mixRequest:
          p.completed = false
          discard p.signal.fireSync()
        p = p.next
  return 0

# --- C entry points -----------------------------------------------------------

proc logosdelivery_rln_set_plugin*(
    plugin: ptr LogosDeliveryRlnPlugin, userData: pointer
): cint {.exportc, cdecl, dynlib.} =
  # copy the struct (or clear on nil), stash userData; nil fails all pending
  withLock gLock:
    # A status belongs to the plugin that reported it.
    c_free(gStatusJson)
    gStatusJson = nil
    if plugin.isNil:
      gPlugin = LogosDeliveryRlnPlugin()
      gUserData = nil
      gRegistered = false
      var p = gPending
      while not p.isNil:
        if not p.mixRequest:
          p.completed = false # signals "module cleared", not a real completion
          discard p.signal.fireSync()
        p = p.next
    else:
      gPlugin = plugin[]
      gUserData = userData
      gRegistered = true
    return 0

proc logosdelivery_rln_status_changed*(
    statusJson: cstring
): cint {.exportc, cdecl, dynlib.} =
  if statusJson.isNil:
    return 1
  withLock gLock:
    if not gRegistered:
      return 1
    let n = statusJson.len()
    let copy = c_malloc(csize_t(n + 1))
    if copy.isNil:
      return 1
    copyMem(copy, statusJson, n + 1)
    c_free(gStatusJson)
    gStatusJson = cast[cstring](copy)
    inc gStatusSerial
    var w = gStatusWatches
    while not w.isNil:
      discard w.signal.fireSync()
      w = w.next
    return 0

proc rlnPluginReportsStatus*(): bool =
  ## Whether the installed plugin has the optional `get_status`.
  withLock gLock:
    return not gPlugin.get_status.isNil

proc rlnPluginRegistered*(): bool =
  ## Whether the host has installed an RLN plugin. This is what enables RLN
  ## over it: there is no separate configuration switch. It says nothing about
  ## whether the host's backend is ready to answer.
  withLock gLock:
    return gRegistered

proc logosdelivery_rln_response*(
    reqId: uint64, resultJson: cstring
): cint {.exportc, cdecl, dynlib.} =
  # under lock: find pending by reqId, copy the JSON in, fireSync the signal.
  # unknown reqId → non-zero (late response after timeout)
  withLock gLock:
    var p = gPending
    while not p.isNil and p.reqId != reqId:
      p = p.next
    if p.isNil or p.completed:
      return 1
    let n = resultJson.len()
    p.resultBuf = cast[cstring](allocShared0(n + 1)) # shared heap: safe on any thread
    copyMem(p.resultBuf, resultJson, n)
    p.completed = true
    discard p.signal.fireSync()
    return 0

# --- reply parsing ------------------------------------------------------------
# Two dialects (see liblogosdelivery_rln.h): `result` methods answer with the
# {"success","value","error"} envelope, `tstr` methods with compact JSON and an
# in-band {"error":{...}}. Decode failures map to Transient.

proc toRlnError(errNode: JsonNode): RlnError =
  let kind =
    case errNode{"class"}.getStr("transient")
    of "not_ready": RlnErrorKind.NotReady
    of "budget_exhausted": RlnErrorKind.BudgetExhausted
    of "permanent": RlnErrorKind.Permanent
    else: RlnErrorKind.Transient
  var msg = errNode{"message"}.getStr("")
  let wireKind = errNode{"kind"}.getStr("")
  if wireKind.len > 0:
    msg.add " (kind: " & wireKind & ")"
  RlnError.init(kind, msg)

proc parseRlnVerdict(s: string): Result[ProofVerdict, RlnError] =
  case s
  of "valid":
    ok(ProofVerdict.Valid)
  of "invalid":
    ok(ProofVerdict.Invalid)
  of "duplicate":
    ok(ProofVerdict.Duplicate)
  of "rate_limit_violation":
    ok(ProofVerdict.RateLimitViolation)
  else:
    err(RlnError.transient("unknown verdict: " & s))

proc parseRlnJson(resultJson: string): Result[JsonNode, RlnError] =
  ## Parses a module reply, tolerating the SDK's known double-encoding quirk
  ## (a JSON string containing the actual JSON reply).
  var node =
    try:
      parseJson(resultJson)
    except CatchableError as e:
      return err(RlnError.transient("invalid module reply JSON: " & e.msg))
  if node.kind == JString:
    try:
      node = parseJson(node.getStr())
    except CatchableError:
      return err(RlnError.transient("module reply is a plain string: " & node.getStr()))
  if node.kind != JObject:
    return err(RlnError.transient("module reply is not a JSON object"))
  ok(node)

proc parseRlnResultEnvelope*(resultJson: string): Result[JsonNode, RlnError] =
  ## `result`-dialect reply: returns the envelope's `value` on success.
  let node = ?parseRlnJson(resultJson)
  if not node.hasKey("success"):
    return err(RlnError.transient("module reply has no success field"))
  if not node{"success"}.getBool(false):
    let errField = node{"error"}
    if not errField.isNil() and errField.kind == JString:
      let errObj =
        try:
          parseJson(errField.getStr())
        except CatchableError:
          return err(RlnError.transient(errField.getStr()))
      return err(toRlnError(errObj))
    return err(RlnError.transient("module call failed with no error detail"))
  var value = node{"value"}
  if value.isNil():
    return err(RlnError.transient("module reply has no value field"))
  if value.kind == JString:
    # the value itself may arrive JSON-encoded; a genuine string stays as-is
    try:
      value = parseJson(value.getStr())
    except CatchableError:
      discard
  ok(value)

proc parseRlnTstrReply*(resultJson: string): Result[JsonNode, RlnError] =
  ## `tstr`-dialect reply: the compact JSON object, or the in-band error.
  let node = ?parseRlnJson(resultJson)
  if node.hasKey("error"):
    return err(toRlnError(node{"error"}))
  ok(node)

proc parseRlnValidationResult*(resultJson: string): Result[ValidationResult, RlnError] =
  ## validate_proof reply: a result envelope whose value is the verdict object
  ## {"verdict":str}, plus "recovered_secret" (hex) on rate_limit_violation.
  ## An invalid proof is a verdict, not an error — an error means the module
  ## failed to answer.
  let value = ?parseRlnResultEnvelope(resultJson)
  let verdict = ?parseRlnVerdict(value{"verdict"}.getStr(""))
  var validation = ValidationResult(verdict: verdict)
  let recovered = value{"recovered_secret"}
  if not recovered.isNil() and recovered.kind == JString:
    var secret: array[RlnFieldElementSize, byte]
    try:
      hexToByteArray(recovered.getStr(), secret)
    except ValueError:
      return err(RlnError.transient("recovered_secret is not a 32-byte hex string"))
    validation.recoveredSecret = some(secret)
  return ok(validation)

proc parseRlnGeneratedProof*(resultJson: string): Result[seq[byte], RlnError] =
  ## generate_proof reply: a result envelope whose value carries
  ## "proof_canonical" — the full zerokit serialization as hex, the one blob
  ## a message carries and validate_proof accepts alone.
  let value = ?parseRlnResultEnvelope(resultJson)
  let hexStr = value{"proof_canonical"}.getStr("")
  if hexStr.len == 0:
    return err(RlnError.transient("generate_proof reply carries no proof_canonical"))
  try:
    let blob = hexToSeqByte(hexStr)
    if blob.len != RlnProofSize:
      return err(
        RlnError.transient(
          "proof_canonical is " & $blob.len & " bytes, expected " & $RlnProofSize
        )
      )
    return ok(blob)
  except ValueError as e:
    return err(RlnError.transient("proof_canonical is not valid hex: " & e.msg))

proc parseRlnEpochQuota*(resultJson: string): Result[EpochQuota, RlnError] =
  ## get_epoch_quota reply: a result envelope whose value is
  ## {"epoch_index","rate_limit","remaining"}, plus "resets_at" from a host
  ## that states it.
  let value = ?parseRlnResultEnvelope(resultJson)
  var quota = EpochQuota(
    epochIndex: value{"epoch_index"}.getBiggestInt(0).uint64,
    rateLimit: value{"rate_limit"}.getBiggestInt(0).uint64,
    remaining: value{"remaining"}.getBiggestInt(0).uint64,
  )
  let resetsAt = value{"resets_at"}.getBiggestInt(0)
  if resetsAt > 0:
    quota.resetsAt = some(resetsAt.uint64)
  return ok(quota)

proc parseRlnStatus*(statusJson: string): Result[RateLimitStatus, RlnError] =
  ## A get_status reply or a reported status: {"state":str} plus an optional
  ## "detail".
  let node = ?parseRlnTstrReply(statusJson)
  let detail = node{"detail"}.getStr("")
  let name = node{"state"}.getStr("")
  for state in RateLimitState:
    if $state == name:
      return ok(RateLimitStatus.init(state, detail))
  return err(RlnError.transient("unknown rate-limit state: " & name))

proc parseRlnMembershipStatus*(s: string): Result[MembershipStatus, RlnError] =
  case s
  of "unknown":
    ok(MembershipStatus.Unknown)
  of "pending":
    ok(MembershipStatus.Pending)
  of "failed":
    ok(MembershipStatus.Failed)
  of "active":
    ok(MembershipStatus.Active)
  of "grace_period":
    ok(MembershipStatus.GracePeriod)
  of "expired":
    ok(MembershipStatus.Expired)
  of "erased_awaits_withdrawal":
    ok(MembershipStatus.ErasedAwaitsWithdrawal)
  of "erased":
    ok(MembershipStatus.Erased)
  of "slashed":
    ok(MembershipStatus.Slashed)
  else:
    err(RlnError.transient("unknown membership state: " & s))

proc parseRlnMembershipState*(resultJson: string): Result[MembershipState, RlnError] =
  ## get_membership_state reply: {"state":str} plus membership_hash /
  ## leaf_index / rate_limit once the membership data is known.
  let node = ?parseRlnTstrReply(resultJson)
  let status = ?parseRlnMembershipStatus(node{"state"}.getStr(""))
  var state = MembershipState(status: status)
  let hashHex = node{"membership_hash"}.getStr("")
  if hashHex.len > 0:
    var hash: array[RlnFieldElementSize, byte]
    try:
      hexToByteArray(hashHex, hash)
    except ValueError:
      return err(RlnError.transient("membership_hash is not a 32-byte hex string"))
    state.membership = some(
      Membership(
        membershipHash: hash,
        rateLimit: node{"rate_limit"}.getBiggestInt(0).uint64,
        leafIndex: node{"leaf_index"}.getBiggestInt(0).uint64,
      )
    )
  return ok(state)
