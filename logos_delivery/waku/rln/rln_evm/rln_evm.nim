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
  ./nullifier_log,
  ./wrappers,
  ./api_proof

import logos_delivery/waku/[common/error_handling, waku_core, waku_keystore]
import logos_delivery/waku/rln/types as rln_api_types
import logos_delivery/waku/rln/rln_plugin
from logos_delivery/waku/rln/rln_api import RlnInterface

# Re-export the submodules so existing `import rln`
# callers see the moved symbols
# (RlnEvm, WakuRlnConfig, generateRLNProof, etc.).
export types, config, proof, nullifier_log

logScope:
  topics = "waku rln"

proc stop*(rlnEvm: RlnEvm) {.async: (raises: [CancelledError]).} =
  ## stops the rln protocol and epochmonitoring

  if not rlnEvm.epochMonitorFuture.isNil():
    await rlnEvm.epochMonitorFuture.cancelAndWait()

  # stop the group sync, and flush data to tree db
  info "stopping rln"
  await rlnEvm.groupManager.stop()

proc validateWireProof(
    rlnEvm: RlnEvm,
    signal: seq[byte],
    messageTime: float64,
    proof: protocol_types.RateLimitProof,
): Future[MessageValidationResult] {.async.} =
  ## Checks `proof` for `signal`, sent at `messageTime` (Unix seconds, the
  ## fractional part holds sub-seconds): the timestamp gap, the epoch, the root
  ## window, the zk proof and the nullifier log. Writes nothing to the log.

  # track message count for metrics
  logos_delivery_rln_messages_total.inc()

  # checks if the message's timestamp is within acceptable range
  let currentTime = getTime().toUnixFloat()
  let timeDiff = uint64(abs(currentTime - messageTime))

  trace "Time info", currentTime = currentTime, messageTime = messageTime

  if timeDiff > rlnEvm.rlnMaxTimestampGap:
    debug "Invalid message: timestamp difference exceeds threshold",
      timeDiff = timeDiff, maxTimestampGap = rlnEvm.rlnMaxTimestampGap
    logos_delivery_rln_invalid_messages_total.inc(labelValues = ["invalid_timestamp"])
    return MessageValidationResult.Invalid

  let computedEpoch = rlnEvm.calcEpoch(messageTime)
  if proof.epoch != computedEpoch:
    debug "Invalid message: timestamp mismatches epoch",
      proofEpoch = fromEpoch(proof.epoch), computedEpoch = fromEpoch(computedEpoch)
    logos_delivery_rln_invalid_messages_total.inc(labelValues = ["timestamp_mismatch"])
    return MessageValidationResult.Invalid

  # The zk check and the nullifier log use the identifier that the proof
  # carries. A proof for another identifier would verify, and its nullifier
  # would match none that this node has logged.
  if proof.rlnIdentifier != DefaultRlnIdentifier:
    debug "Invalid message: the proof is for another RLN identifier"
    logos_delivery_rln_invalid_messages_total.inc(
      labelValues = ["invalid_rln_identifier"]
    )
    return MessageValidationResult.Invalid

  let rootValidationRes = await rlnEvm.groupManager.validateRoot(proof.merkleRoot)
  if not rootValidationRes:
    debug "Unknown root: provided root does not belong to acceptable window of roots",
      provided = proof.merkleRoot.inHex(),
      validRoots = rlnEvm.groupManager.validRoots.mapIt(it.inHex())
    logos_delivery_rln_invalid_messages_total.inc(labelValues = ["invalid_root"])
    return MessageValidationResult.UnknownRoot

  # verify the proof
  logos_delivery_rln_proof_verification_total.inc()
  logos_delivery_rln_proof_verification_duration_seconds.nanosecondTime:
    let proofVerificationRes = rlnEvm.groupManager.verifyProof(signal, proof)

  proofVerificationRes.isOkOr:
    logos_delivery_rln_errors_total.inc(labelValues = ["proof_verification"])
    debug "Invalid message: proof verification failed", signalLen = signal.len
    return MessageValidationResult.Invalid

  if not proofVerificationRes.value():
    # invalid proof
    debug "Invalid message: invalid proof", signalLen = signal.len
    logos_delivery_rln_invalid_messages_total.inc(labelValues = ["invalid_proof"])
    return MessageValidationResult.Invalid

  # check if double messaging has happened
  let proofMetadata = proof.extractMetadata().valueOr:
    logos_delivery_rln_errors_total.inc(labelValues = ["proof_metadata_extraction"])
    return MessageValidationResult.Invalid

  let msgEpoch = proof.epoch
  let nullifierCheck = rlnEvm.checkNullifier(msgEpoch, proofMetadata).valueOr:
    logos_delivery_rln_errors_total.inc(labelValues = ["duplicate_check"])
    NullifierCheck.Unseen
  case nullifierCheck
  of NullifierCheck.Unseen:
    discard
  of NullifierCheck.Retransmission:
    trace "invalid message: proof already validated", signalLen = signal.len
    return MessageValidationResult.Duplicate
  of NullifierCheck.DoubleSignal:
    trace "invalid message: message is spam", signalLen = signal.len
    logos_delivery_rln_spam_messages_total.inc()
    return MessageValidationResult.Spam

  trace "message is valid", signalLen = signal.len
  # Metric increment moved to validator to include shard label
  return MessageValidationResult.Valid

proc validateWireProofAndUpdateLog(
    rlnEvm: RlnEvm,
    signal: seq[byte],
    messageTime: float64,
    proof: protocol_types.RateLimitProof,
): Future[MessageValidationResult] {.async.} =
  ## Checks `proof` as `validateWireProof` does and, when it is valid, logs
  ## its nullifier so that a later message can be judged against it.
  let res = await rlnEvm.validateWireProof(signal, messageTime, proof)
  if res == MessageValidationResult.Valid:
    let proofMetadata = proof.extractMetadata().valueOr:
      return MessageValidationResult.Invalid
    # never errors
    discard rlnEvm.updateLog(proof.epoch, proofMetadata)
  return res

proc validateMessage*(
    rlnEvm: RlnEvm, msg: WakuMessage
): Future[MessageValidationResult] {.async.} =
  ## Checks the proof that `msg` carries, without logging its nullifier.
  let proof = protocol_types.RateLimitProof.init(msg.proof).valueOr:
    return MessageValidationResult.Invalid
  return await rlnEvm.validateWireProof(
    msg.toRLNSignal(), msg.timestamp.float64 / 1e9, proof
  )

proc validateMessageAndUpdateLog*(
    rlnEvm: RlnEvm, msg: WakuMessage
): Future[MessageValidationResult] {.async.} =
  ## Checks the proof that `msg` carries and, when it is valid, logs its
  ## nullifier.
  let proof = protocol_types.RateLimitProof.init(msg.proof).valueOr:
    return MessageValidationResult.Invalid
  return await rlnEvm.validateWireProofAndUpdateLog(
    msg.toRLNSignal(), msg.timestamp.float64 / 1e9, proof
  )

func toVerdict(res: MessageValidationResult): Result[ValidationResult, RlnError] =
  ## Maps this backend's result to the RLN-API verdict.
  let verdict =
    case res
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

proc validateProof*(
    rlnEvm: RlnEvm,
    signal: seq[byte],
    timestamp: uint64,
    proof: rln_api_types.RateLimitProof,
): Future[Result[ValidationResult, RlnError]] {.async.} =
  ## RLN-API `validate_proof`: judges `proof` for `signal`, sent at `timestamp`
  ## (Unix seconds), and logs its nullifier when it is valid.
  rlnEvm.clearNullifierLog()
  # The zk check recomputes the external nullifier from the epoch, so a
  # mismatching field would otherwise go unnoticed.
  let externalNullifier = generateExternalNullifier(proof.epoch, DefaultRlnIdentifier).valueOr:
    return err(RlnError.transient("could not compute the external nullifier: " & error))
  if proof.externalNullifier != externalNullifier:
    debug "Invalid proof: the external nullifier does not match the epoch"
    return ok(ValidationResult(verdict: ProofVerdict.Invalid))
  let res = await rlnEvm.validateWireProofAndUpdateLog(
    signal, timestamp.float64, proof.toWireProof(DefaultRlnIdentifier)
  )
  return res.toVerdict()

func toMembershipStatus*(inSet, expired, inGracePeriod: bool): MembershipStatus =
  ## Maps the contract's `isInMembershipSet`, `isExpired` and `isInGracePeriod`
  ## views to the RLN-API status of a membership that this node holds.
  ## `isExpired` is also true for a commitment without a membership, so
  ## `inSet` decides first. The contract deletes an erased membership and
  ## keeps refunds per holder, so `ErasedAwaitsWithdrawal` cannot be told apart.
  if not inSet:
    MembershipStatus.Erased
  elif expired:
    MembershipStatus.Expired
  elif inGracePeriod:
    MembershipStatus.GracePeriod
  else:
    MembershipStatus.Active

proc getMembershipState*(
    rlnEvm: RlnEvm
): Future[Result[MembershipState, RlnError]] {.async.} =
  ## RLN-API `get_membership_state`: reads the status of this node's membership
  ## from the contract. A node without credentials has no membership
  ## (`Unknown`). `membership` stays unset: its hash needs a canonical eip155
  ## registry id, and the RLN-API defines none.
  let groupManager = RlnEvmGroupManager(rlnEvm.groupManager)
  let credentials = groupManager.idCredentials.valueOr:
    return ok(MembershipState(status: MembershipStatus.Unknown))
  let idCommitment = credentials.idCommitment

  func readFailed(error: string): RlnError =
    RlnError.transient("could not read the membership from the contract: " & error)

  let inSet = (await groupManager.fetchMembershipStatus(idCommitment)).valueOr:
    return err(readFailed(error))
  let expired = (await groupManager.fetchIsExpired(idCommitment)).valueOr:
    return err(readFailed(error))
  let inGracePeriod = (await groupManager.fetchIsInGracePeriod(idCommitment)).valueOr:
    return err(readFailed(error))

  return ok(MembershipState(status: toMembershipStatus(inSet, expired, inGracePeriod)))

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
  )

  # Initialize the groupManager
  (await groupManager.init()).isOkOr:
    return err("could not initialize the group manager: " & $error)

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

proc getEpochQuota*(
    rlnEvm: RlnEvm, timestamp: uint64
): Future[Result[EpochQuota, RlnError]] {.async.} =
  ## RLN-API `get_epoch_quota` for the epoch of `timestamp` (Unix seconds).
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

proc generateProof*(
    rlnEvm: RlnEvm, signal: seq[byte], timestamp: uint64
): Future[Result[rln_api_types.RateLimitProof, RlnError]] {.async.} =
  ## RLN-API `generate_proof`: draws a message id for the epoch of `timestamp`
  ## (Unix seconds) and proves `signal` with it.
  let encoded =
    ?(await rlnEvm.generateRLNProofWithRootRefresh(signal, timestamp.float64))
  let wireProof = protocol_types.RateLimitProof.init(encoded).valueOr:
    return err(RlnError.permanent("could not decode the generated proof: " & $error))
  let proof = wireProof.toApiProof().valueOr:
    return err(RlnError.transient("could not compute the external nullifier: " & error))
  return ok(proof)

static:
  doAssert RlnEvm is RlnInterface

proc toRlnPlugin*(rlnEvm: RlnEvm): RlnPlugin =
  ## The node's handle on this backend (`node.rlnPlugin`). The closures
  ## capture this instance, so each node reaches only its own backend.
  proc stopBackend(): Future[void] {.async.} =
    try:
      await rlnEvm.stop() ## this can raise an exception
    except CancelledError:
      error "exception stopping the node", error = getCurrentExceptionMsg()

  proc backendReady(): Future[bool] {.async: (raises: [CancelledError]).} =
    return await rlnEvm.isReady()

  proc proofRejected() =
    rlnEvm.groupManager.scheduleMerkleProofRefresh()

  proc validate(
      message: WakuMessage
  ): Future[Result[ValidationResult, RlnError]] {.async.} =
    ## Drops nullifier-log epochs outside the accepted window, then validates
    ## the proof and logs it if valid; the in-node nullifier log does duplicate
    ## and spam detection.
    rlnEvm.clearNullifierLog()

    let msgProof = protocol_types.RateLimitProof.init(message.proof).valueOr:
      trace "Rln validator reject", error = error
      return ok(ValidationResult(verdict: ProofVerdict.Invalid))

    let validationRes = await rlnEvm.validateMessageAndUpdateLog(message)
    trace "Rln proof checked",
      validation = validationRes,
      root = inHex(msgProof.merkleRoot),
      shareX = inHex(msgProof.shareX),
      shareY = inHex(msgProof.shareY),
      nullifier = inHex(msgProof.nullifier)

    return validationRes.toVerdict()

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
    return await rlnEvm.getEpochQuota(timestamp)

  return RlnPlugin(
    name: "onchain",
    stop: stopBackend,
    isReady: backendReady,
    onProofRejected: proofRejected,
    validateProof: validate,
    generateProof: generate,
    proofSize: Opt.some(protocol_types.RateLimitProof().encode().len),
    epochSizeSec: Opt.some(rlnEvm.rlnEpochSizeSec),
    getEpochQuota: quota,
  )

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
    conf: Opt[RlnConf],
    onFatalErrorAction: OnFatalErrorHandler,
    brokerCtx: BrokerContext,
): RlnPluginDescriptor =
  ## Selected when on-chain RLN configuration came from the CLI or a preset.
  ## `brokerCtx` is the node's context, handed to the mounted backend.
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
    )
    let rln = (await mountOnchain(rlnConf, Opt.some(brokerCtx))).valueOr:
      return err(
        "failed to mount waku RLN relay protocol: failed to set rln validator: " & error
      )
    return ok(rln.toRlnPlugin())

  return RlnPluginDescriptor(name: "onchain", matches: present, mount: mount)
