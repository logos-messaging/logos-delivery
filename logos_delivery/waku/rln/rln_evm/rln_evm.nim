{.push raises: [].}

import
  std/[sequtils, tables, times, deques],
  chronicles,
  chronos,
  stint,
  web3,
  json,
  web3/eth_api_types,
  eth/common/keys,
  results,
  stew/[byteutils, arrayops],
  brokers/broker_context

import
  ./group_manager,
  ./bindings,
  ./conversion_utils,
  ./constants,
  ./protocol_types,
  ../protocol_metrics,
  ./nonce_manager,
  ./types,
  ./config,
  ./proof,
  ./nullifier_log

import
  logos_delivery/waku/
    [api/events/health_events, common/error_handling, waku_core, waku_keystore]
import logos_delivery/waku/rln/types as rln_api_types
import logos_delivery/waku/rln/rln_plugin

# Re-export the submodules so existing `import rln`
# callers see the moved symbols
# (RlnEvm, WakuRlnConfig, generateRLNProof, etc.).
export types, config, proof, nullifier_log

logScope:
  topics = "waku rln"

proc monitorEpochs(rlnEvm: RlnEvm) {.async.}

proc pause*(rlnEvm: RlnEvm) {.async: (raises: [CancelledError]).} =
  ## Stops epoch monitoring and closes the Ethereum RPC connection.
  ## Keeps credentials and the RLN instance intact for `resume`.
  if not rlnEvm.epochMonitorFuture.isNil():
    await rlnEvm.epochMonitorFuture.cancelAndWait()
    rlnEvm.epochMonitorFuture = nil

  if not rlnEvm.groupManager.isNil():
    await rlnEvm.groupManager.pause()

proc resume*(rlnEvm: RlnEvm) {.gcsafe, raises: [].} =
  ## Reconnects Ethereum RPC in the background and restarts epoch monitoring.
  if not rlnEvm.groupManager.isNil():
    rlnEvm.groupManager.resume()

  if rlnEvm.epochMonitorFuture.isNil() or rlnEvm.epochMonitorFuture.finished():
    rlnEvm.epochMonitorFuture = monitorEpochs(rlnEvm)

proc stop*(rlnEvm: RlnEvm) {.async: (raises: [CancelledError]).} =
  ## stops the rln protocol and epochmonitoring

  if not rlnEvm.epochMonitorFuture.isNil():
    await rlnEvm.epochMonitorFuture.cancelAndWait()
    rlnEvm.epochMonitorFuture = nil

  # stop the group sync, and flush data to tree db
  info "stopping rln"
  await rlnEvm.groupManager.stop()

proc validateMessage*(
    rlnEvm: RlnEvm, msg: WakuMessage, mode = ValidationMode.Live
): Future[MessageValidationResult] {.async.} =
  ## validate the supplied `msg` based on the waku-rln-relay routing protocol i.e.,
  ## the `msg`'s epoch is within MaxEpochGap of the current epoch
  ## the `msg` has valid rate limit proof
  ## the `msg` does not violate the rate limit
  ## `timeOption` indicates Unix epoch time (fractional part holds sub-seconds)
  ## if `timeOption` is supplied, then the current epoch is calculated based on that
  ## `mode` `Historic` also accepts a `msg` that is up to `rlnHistoricRangeSec` older,
  ## and it accepts again the `msg` that the nullifier log holds for the proof

  let proof = RateLimitProof.init(msg.proof).valueOr:
    return MessageValidationResult.Invalid

  # checks if the message's timestamp is within acceptable range
  let currentTime = getTime().toUnixFloat()
  let messageTime = msg.timestamp.float64 / 1e9

  let timeDiff = uint64(abs(currentTime - messageTime))

  trace "Time info",
    currentTime = currentTime, messageTime = messageTime, msg_hash = msg.hash

  # The historic range extends the window into the past only: a timestamp
  # ahead of the clock is as wrong in a historic message as in a live one.
  let maxTimestampGap =
    if mode == ValidationMode.Historic and messageTime < currentTime:
      rlnEvm.rlnHistoricRangeSec + rlnEvm.rlnMaxTimestampGap
    else:
      rlnEvm.rlnMaxTimestampGap

  if timeDiff > maxTimestampGap:
    debug "Invalid message: timestamp difference exceeds threshold",
      timeDiff = timeDiff,
      maxTimestampGap = maxTimestampGap,
      contentTopic = msg.contentTopic
    return MessageValidationResult.Invalid

  let computedEpoch = rlnEvm.calcEpoch(messageTime)
  if proof.epoch != computedEpoch:
    debug "Invalid message: timestamp mismatches epoch",
      proofEpoch = fromEpoch(proof.epoch),
      computedEpoch = fromEpoch(computedEpoch),
      contentTopic = msg.contentTopic
    return MessageValidationResult.Invalid

  let rootValidationRes = await rlnEvm.groupManager.validateRoot(proof.merkleRoot)
  if not rootValidationRes:
    debug "Unknown root: provided root does not belong to acceptable window of roots",
      provided = proof.merkleRoot.inHex(),
      validRoots = rlnEvm.groupManager.validRoots.mapIt(it.inHex()),
      contentTopic = msg.contentTopic
    return MessageValidationResult.UnknownRoot

  # verify the proof
  let
    contentTopicBytes = toBytes(msg.contentTopic)
    timestampBytes = toBytes(msg.timestamp.uint64)
    input = concat(msg.payload, contentTopicBytes, @(timestampBytes))

  let proofVerificationRes = rlnEvm.groupManager.verifyProof(msg.toRLNSignal(), proof)

  proofVerificationRes.isOkOr:
    logos_delivery_rln_errors_total.inc(labelValues = ["proof_verification"])
    debug "Invalid message: proof verification failed",
      payloadLen = msg.payload.len, contentTopic = msg.contentTopic
    return MessageValidationResult.Invalid

  if not proofVerificationRes.value():
    # invalid proof
    debug "Invalid message: invalid proof",
      payloadLen = msg.payload.len, contentTopic = msg.contentTopic
    return MessageValidationResult.Invalid

  # check if double messaging has happened
  let proofMetadata = proof.extractMetadata().valueOr:
    logos_delivery_rln_errors_total.inc(labelValues = ["proof_metadata_extraction"])
    return MessageValidationResult.Invalid

  let msgEpoch = proof.epoch
  case rlnEvm.checkNullifier(msgEpoch, proofMetadata, msg.messageDigest())
  of NullifierCheck.Unseen:
    discard
  of NullifierCheck.DuplicateMessage:
    # Store sync has to archive a message that this node has validated but not
    # stored, so the message that the log holds is valid again as a historic one.
    if mode != ValidationMode.Historic:
      trace "duplicate message: the message is already in the nullifier log",
        payloadLen = msg.payload.len, contentTopic = msg.contentTopic
      return MessageValidationResult.Duplicate
  of NullifierCheck.DuplicateSignal:
    trace "duplicate message: the proof is in the nullifier log for another message",
      payloadLen = msg.payload.len, contentTopic = msg.contentTopic
    return MessageValidationResult.Duplicate
  of NullifierCheck.RateLimitViolation:
    trace "invalid message: message is spam",
      payloadLen = msg.payload.len, contentTopic = msg.contentTopic
    return MessageValidationResult.Spam

  trace "message is valid",
    payloadLen = msg.payload.len, contentTopic = msg.contentTopic
  # Metric increment moved to validator to include shard label
  return MessageValidationResult.Valid

proc validateMessageAndUpdateLog*(
    rlnEvm: RlnEvm, msg: WakuMessage, mode = ValidationMode.Live
): Future[MessageValidationResult] {.async.} =
  ## validates the message and updates the log to prevent double messaging
  ## in future messages

  let isValidMessage = await rlnEvm.validateMessage(msg, mode)

  let msgProof = RateLimitProof.init(msg.proof).valueOr:
    return MessageValidationResult.Invalid

  let proofMetadata = msgProof.extractMetadata().valueOr:
    return MessageValidationResult.Invalid

  # insert the message to the log (never errors) only if the
  # message is valid.
  if isValidMessage == MessageValidationResult.Valid:
    discard rlnEvm.updateLog(msgProof.epoch, proofMetadata, msg.messageDigest())

  return isValidMessage

proc monitorEpochs(rlnEvm: RlnEvm) {.async.} =
  while true:
    try:
      if rlnEvm.groupManager.userMessageLimit.isSome():
        logos_delivery_rln_remaining_proofs_per_epoch.set(
          rlnEvm.groupManager.userMessageLimit.get().float64
        )
      else:
        debug "userMessageLimit is not set in monitorEpochs"
    except CatchableError:
      error "Error in epoch monitoring", error = getCurrentExceptionMsg()

    let nextEpochTime = rlnEvm.nextEpoch(epochTime())
    let sleepDuration = int((nextEpochTime - epochTime()) * 1000)
    await sleepAsync(chronos.milliseconds(sleepDuration))

proc mount(
    conf: WakuRlnConfig,
    brokerCtx: Opt[BrokerContext],
    registrationHandler = Opt.none(RegistrationHandler),
): Future[Result[RlnEvm, string]] {.async.} =
  var
    groupManager: RlnEvmGroupManagerBase
    rlnEvm: RlnEvm
  # create an RLN instance
  let rlnInstance = createRLNInstance().valueOr:
    return err("could not create RLN instance: " & $error)

  let (rlnRelayCredPath, rlnRelayCredPassword) =
    if conf.creds.isSome:
      (Opt.some(conf.creds.get().path), Opt.some(conf.creds.get().password))
    else:
      (Opt.none(string), Opt.none(string))

  let onReadinessChanged =
    if brokerCtx.isSome():
      let ctx = brokerCtx.get()
      proc(ready: bool) {.gcsafe, raises: [].} =
        EventRlnReadinessChange.emit(ctx, ready)
    else:
      nil

  groupManager = RlnEvmGroupManager(
    userMessageLimit: Opt.some(conf.userMessageLimit),
    ethClientUrls: conf.ethClientUrls,
    ethContractAddress: $conf.ethContractAddress,
    chainId: conf.chainId,
    rlnInstance: rlnInstance,
    registrationHandler: registrationHandler,
    keystorePath: rlnRelayCredPath,
    keystorePassword: rlnRelayCredPassword,
    ethPrivateKey: conf.ethPrivateKey,
    membershipIndex: conf.credIndex,
    onFatalErrorAction: conf.onFatalErrorAction,
    onReadinessChanged: onReadinessChanged,
  )

  # Initialize the groupManager; free Rust RLN and RPC state on error or cancel.
  var initComplete = false
  defer:
    if not initComplete:
      try:
        await noCancel groupManager.stop()
      except CatchableError as e:
        debug "Failed to clean up RLN group manager after failed init", error = e.msg

  (await groupManager.init()).isOkOr:
    return err("could not initialize the group manager: " & $error)
  initComplete = true

  # Prefetch the Merkle proof path so readiness does not wait for a publish.
  if groupManager.idCredentials.isSome():
    groupManager.scheduleMerkleProofRefresh()

  rlnEvm = RlnEvm(
    groupManager: groupManager,
    nonceManager: NonceManager.init(conf.userMessageLimit),
    brokerCtx: brokerCtx,
    reserveLock: newAsyncLock(),
    rlnEpochSizeSec: conf.epochSizeSec,
    rlnMaxEpochGap: max(uint64(MaxClockGapSeconds / float64(conf.epochSizeSec)), 1),
    rlnMaxTimestampGap: uint64(MaxClockGapSeconds),
    rlnHistoricRangeSec: conf.historicRangeSec,
    onFatalErrorAction: conf.onFatalErrorAction,
  )

  # Start epoch monitoring in the background
  rlnEvm.epochMonitorFuture = monitorEpochs(rlnEvm)

  return ok(rlnEvm)

proc isReady*(rlnEvm: RlnEvm): Future[bool] {.async: (raises: [CancelledError]).} =
  ## returns true if the rln-relay protocol is ready to relay messages
  ## returns false otherwise

  # could be nil during startup
  if rlnEvm.groupManager == nil:
    return false
  try:
    return await rlnEvm.groupManager.isReady()
  except CancelledError as exc:
    raise exc
  except CatchableError:
    debug "could not check if the rln-relay protocol is ready",
      err = getCurrentExceptionMsg()
    return false

proc toRlnPlugin*(rlnEvm: RlnEvm): RlnPlugin =
  ## The node's handle on this backend (`node.rlnPlugin`). The closures
  ## capture this instance, so each node reaches only its own backend.
  proc pauseBackend(): Future[void] {.async: (raises: [CancelledError]).} =
    await rlnEvm.pause()

  proc resumeBackend() {.gcsafe, raises: [].} =
    rlnEvm.resume()

  proc stopBackend(): Future[void] {.async.} =
    await rlnEvm.stop()

  proc backendReady(): Future[bool] {.async: (raises: [CancelledError]).} =
    return await rlnEvm.isReady()

  proc proofRejected() =
    rlnEvm.groupManager.scheduleMerkleProofRefresh()

  proc validateIn(
      message: WakuMessage, mode: ValidationMode
  ): Future[Result[ValidationResult, RlnError]] {.async.} =
    ## Drops nullifier-log epochs outside the accepted window, then validates
    ## the proof and logs it if valid; the in-node nullifier log does duplicate
    ## and spam detection.
    rlnEvm.clearNullifierLog()

    let msgProof = protocol_types.RateLimitProof.init(message.proof).valueOr:
      trace "Rln validator reject", error = error
      return ok(ValidationResult(verdict: ProofVerdict.Invalid))

    let validationRes = await rlnEvm.validateMessageAndUpdateLog(message, mode)
    trace "Rln proof checked",
      validation = validationRes,
      root = inHex(msgProof.merkleRoot),
      shareX = inHex(msgProof.shareX),
      shareY = inHex(msgProof.shareY),
      nullifier = inHex(msgProof.nullifier)

    let verdict =
      case validationRes
      of MessageValidationResult.Valid:
        ProofVerdict.Valid
      of MessageValidationResult.Invalid:
        ProofVerdict.Invalid
      of MessageValidationResult.Spam:
        ProofVerdict.RateLimitViolation
      of MessageValidationResult.Duplicate:
        ProofVerdict.Duplicate
      of MessageValidationResult.UnknownRoot:
        # No verdict, so the relay ignores instead of penalising a forwarder
        # whose eth RPC is ahead of ours or whose root landed mid-throttle.
        return err(RlnError.transient("proof root unknown to this node"))
    return ok(ValidationResult(verdict: verdict))

  proc validate(
      message: WakuMessage
  ): Future[Result[ValidationResult, RlnError]] {.async.} =
    return await validateIn(message, ValidationMode.Live)

  proc validateHistoric(
      message: WakuMessage
  ): Future[Result[ValidationResult, RlnError]] {.async.} =
    return await validateIn(message, ValidationMode.Historic)

  proc generate(message: WakuMessage): Future[Result[seq[byte], RlnError]] {.async.} =
    ## The proof's epoch is the message timestamp's, the epoch validators
    ## check the proof against (`validateMessage`), so a message that waited
    ## in the send service's task cache still carries a consistent proof. The
    ## root-refreshing generator covers the group root moving on chain during
    ## that wait.
    if message.timestamp <= 0:
      return err(RlnError.permanent("the message has not been timestamped"))
    return await rlnEvm.generateRLNProofWithRootRefresh(
      message.toRLNSignal(), float64(message.timestamp) / 1e9
    )

  proc quota(timestamp: uint64): Future[Result[EpochQuota, RlnError]] {.async.} =
    ## The membership has a single implicit scope, and the nonce manager
    ## tracks spent budget only for the epoch it last drew from. The budget is
    ## read once the message id store has loaded, so ids spent before a
    ## restart count; until it loads the quota is `NotReady`. An epoch before
    ## `refusedUntil` (a stored epoch ahead of the clock) has no budget: its
    ## draws would be refused.
    let limit = rlnEvm.groupManager.userMessageLimit.valueOr:
      return err(RlnError.notReady("the user message limit is not set"))

    await rlnEvm.reserveLock.acquire()
    defer:
      rlnEvm.reserveLock.release2()
    ?(await rlnEvm.ensureMessageIdsLoaded())

    let rateLimit = uint64(limit)
    let epochIndex = rlnEvm.epochIndexOf(timestamp.float64)
    let spent =
      if epochIndex < rlnEvm.refusedUntil:
        rateLimit
      else:
        min(rlnEvm.nonceManager.spent(epochIndex), rateLimit)

    return ok(
      EpochQuota(
        epochIndex: epochIndex, rateLimit: rateLimit, remaining: rateLimit - spent
      )
    )

  var plugin = RlnPlugin(
    name: "onchain",
    pause: pauseBackend,
    resume: resumeBackend,
    stop: stopBackend,
    isReady: backendReady,
    onProofRejected: proofRejected,
    validateProof: validate,
    generateProof: generate,
    proofSize: Opt.some(protocol_types.RateLimitProof().encode().len),
    epochSizeSec: Opt.some(rlnEvm.rlnEpochSizeSec),
    getEpochQuota: quota,
  )
  if rlnEvm.rlnHistoricRangeSec > 0:
    plugin.validateHistoricProof = validateHistoric
  return plugin

proc new*(
    T: type RlnEvm,
    conf: WakuRlnConfig,
    brokerCtx = Opt.none(BrokerContext),
    registrationHandler = Opt.none(RegistrationHandler),
): Future[Result[RlnEvm, string]] {.async.} =
  ## Mounts the rln-relay protocol on the node.
  ## The rln-relay protocol can be mounted in two modes: on-chain and off-chain.
  ## Returns an error if the rln-relay protocol could not be mounted.
  ## `brokerCtx` is the node's context (`WakuNode.brokerCtx`), which proof
  ## generation needs; a backend mounted without one can only validate proofs.
  try:
    return await mount(conf, brokerCtx, registrationHandler)
  except CatchableError:
    return err("could not mount the rln-relay protocol: " & getCurrentExceptionMsg())

proc mountOnchain*(
    conf: WakuRlnConfig,
    brokerCtx = Opt.none(BrokerContext),
    registrationHandler = Opt.none(RegistrationHandler),
): Future[Result[RlnEvm, string]] {.async.} =
  ## `RlnEvm.new` plus the contract-limit check, shared by this backend's
  ## descriptor and code that mounts the backend directly (tests, example
  ## apps).
  let rln = ?(await RlnEvm.new(conf, brokerCtx, registrationHandler))
  if conf.userMessageLimit > rln.groupManager.rlnRelayMaxMessageLimit:
    error "Rln-user-message-limit can't exceed the MAX_MESSAGE_LIMIT in the rln contract"
  return ok(rln)

proc rlnEvmDescriptor*(
    conf: Opt[RlnEvmConf],
    onFatalErrorAction: OnFatalErrorHandler,
    brokerCtx: BrokerContext,
    historicRangeSec: uint64 = 0,
): RlnPluginDescriptor =
  ## Selected when on-chain RLN configuration came from the CLI or a preset.
  ## `brokerCtx` is the node's context, handed to the mounted backend.
  ## `historicRangeSec` is `WakuRlnConfig.historicRangeSec`.
  proc present(): bool =
    conf.isSome()

  proc mount(): Future[Result[RlnPlugin, string]] {.async.} =
    let evmConf = conf.get()
    let rlnConf = WakuRlnConfig(
      dynamic: evmConf.dynamic,
      credIndex: evmConf.credIndex,
      ethContractAddress: evmConf.ethContractAddress,
      chainId: evmConf.chainId,
      ethClientUrls: evmConf.ethClientUrls,
      creds: evmConf.creds,
      userMessageLimit: evmConf.userMessageLimit,
      epochSizeSec: evmConf.epochSizeSec,
      onFatalErrorAction: onFatalErrorAction,
      historicRangeSec: historicRangeSec,
    )
    let rln = (await mountOnchain(rlnConf, Opt.some(brokerCtx))).valueOr:
      return err(
        "failed to mount waku RLN relay protocol: failed to set rln validator: " & error
      )
    return ok(rln.toRlnPlugin())

  return RlnPluginDescriptor(name: "onchain", matches: present, mount: mount)
