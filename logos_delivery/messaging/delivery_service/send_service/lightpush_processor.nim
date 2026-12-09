import
  std/sets, chronicles, chronos, results, metrics, brokers/broker_context, libp2p/peerid
import logos_delivery/waku/[waku, waku_core, common/rate_limit/timed_map]
import logos_delivery/waku/api/publish
import logos_delivery/messaging/messaging_metrics

import ./[delivery_task, send_processor]

logScope:
  topics = "send service lightpush processor"

const AttemptTimeout = chronos.seconds(5)
  ## Bounds dial and RPC for one lightpush send or Store-miss resend.
  ## Leaves room for retries within `DeliveryWindow` when a peer stalls.

const DefaultPeerHistoryWindow = chronos.seconds(15)
  ## Default TTL for per-message peer history.
  ## `setupSendProcessorChain` passes `DeliveryWindow`.

type LightpushPeerHistory = object
  failed: HashSet[PeerId] ## tried last on a retry

type LightpushSendProcessor* = ref object of BaseSendProcessor
  waku: Waku
  attemptTimeout: Duration = AttemptTimeout
  peerHistory: TimedMap[WakuMessageHash, LightpushPeerHistory]

proc new*(
    T: typedesc[LightpushSendProcessor],
    waku: Waku,
    brokerCtx: BrokerContext,
    peerHistoryWindow: Duration = DefaultPeerHistoryWindow,
): T =
  return T(
    waku: waku,
    brokerCtx: brokerCtx,
    peerHistory: TimedMap[WakuMessageHash, LightpushPeerHistory].init(peerHistoryWindow),
  )

proc failedPeersFor(
    self: LightpushSendProcessor, msgHash: WakuMessageHash
): HashSet[PeerId] =
  let now = Moment.now()
  self.peerHistory.expire(now)
  if msgHash notin self.peerHistory:
    return default(HashSet[PeerId])
  return self.peerHistory.mgetOrPut(msgHash, LightpushPeerHistory(), now).failed

proc recordFailedPeer(
    self: LightpushSendProcessor, msgHash: WakuMessageHash, peerId: PeerId
) =
  self.peerHistory.mgetOrPut(msgHash, LightpushPeerHistory()).failed.incl(peerId)

method isValidProcessor*(
    self: LightpushSendProcessor, task: DeliveryTask
): bool {.gcsafe.} =
  return self.waku.lightpushPeerAvailable(task.pubsubTopic)

method canResend*(self: LightpushSendProcessor, task: DeliveryTask): bool {.gcsafe.} =
  return
    self.waku.lightpushPeerAvailable(task.pubsubTopic, exclude = task.resendExclude)

method resendImpl*(
    self: LightpushSendProcessor, task: DeliveryTask
) {.async: (raises: [CancelledError]).} =
  ## Sends a message that no Store node reported once more. A service node that
  ## has not seen the message, such as a Store node that joined the mesh after the
  ## first propagation, relays it. Relay is not used, as GossipSub drops a message
  ## that it already saw.
  let peer = self.waku.selectLightpushPeer(
    task.pubsubTopic,
    exclude = task.resendExclude,
    deprioritize = self.failedPeersFor(task.msgHash),
  ).valueOr:
    debug "Lightpush resend skipped, no eligible peer", msg_hash = task.loggedHash()
    return
  task.resendCount.inc()
  # Each resend goes to another peer, also after a resend that failed.
  task.resendExclude.incl(peer.peerId)
  (
    await self.waku.lightpushPublishToPeer(
      task.pubsubTopic, task.msg, peer, timeout = Opt.some(self.attemptTimeout)
    )
  ).isOkOr:
    debug "Lightpush resend failed",
      msg_hash = task.loggedHash(),
      peerId = shortLog(peer.peerId),
      error = error.desc.get($error.code)
    return
  debug "Message resent via Lightpush after a Store miss",
    msg_hash = task.loggedHash(),
    peerId = shortLog(peer.peerId),
    resendCount = task.resendCount

method sendImpl*(
    self: LightpushSendProcessor, task: DeliveryTask
): Future[void] {.async.} =
  task.tryCount.inc()
  debug "Trying message delivery via Lightpush",
    msg_hash = task.loggedHash(), tryCount = task.tryCount

  let peer = self.waku.selectLightpushPeer(
    task.pubsubTopic, deprioritize = self.failedPeersFor(task.msgHash)
  ).valueOr:
    logos_delivery_send_attempt_failures.inc(labelValues = ["lightpush"])
    debug "Lightpush send attempt failed, no peer available",
      msg_hash = task.loggedHash(), tryCount = task.tryCount
    task.state = DeliveryState.NextRoundRetry
    return

  # A stop of the send service during the publish must leave `deanonymized` set.
  let wasDeanonymized = task.deanonymized
  task.deanonymized = true
  let published = await self.waku.lightpushPublishToPeer(
    task.pubsubTopic, task.msg, peer, timeout = Opt.some(self.attemptTimeout)
  )
  if published.isErr() and published.error.localErrorCode.notSent():
    task.deanonymized = wasDeanonymized
  let numLightpushServers = published.valueOr:
    if error.localErrorCode.isDuplicate():
      task.resendExclude.incl(peer.peerId)
      task.markSeenOnNetwork()
      debug "Lightpush service rejected the message as already seen",
        msg_hash = task.loggedHash(), peerId = shortLog(peer.peerId)
      return
    let errorMessage = error.desc.get($error.code)
    # Added for the logging policy
    logos_delivery_send_attempt_failures.inc(labelValues = ["lightpush"])
    debug "Lightpush send attempt failed",
      msg_hash = task.loggedHash(),
      peerId = shortLog(peer.peerId),
      tryCount = task.tryCount,
      error = errorMessage

    if error.localErrorCode.isRlnRejection():
      task.parkForRlnProofRefresh(self.waku, error)
      return

    case error.code
    of LightPushErrorCode.NO_PEERS_TO_RELAY, LightPushErrorCode.TOO_MANY_REQUESTS,
        LightPushErrorCode.OUT_OF_RLN_PROOF, LightPushErrorCode.SERVICE_NOT_AVAILABLE,
        LightPushErrorCode.INTERNAL_SERVER_ERROR:
      # Rotate away from peers that failed to dial or failed after the request left.
      if not error.localErrorCode.notSent() or
          error.localErrorCode == PublishLocalErrorCode.DialFailure:
        self.recordFailedPeer(task.msgHash, peer.peerId)
      if error.localErrorCode == PublishLocalErrorCode.ResponseReadFailed:
        # The request was written before the timeout/read failure, so the peer
        # may still publish late; skip it on Store-miss resends as well.
        task.resendExclude.incl(peer.peerId)
      task.state = DeliveryState.NextRoundRetry
    else:
      # the message is malformed, send error
      task.state = DeliveryState.FailedToDeliver
      task.errorDesc = errorMessage
    return

  if numLightpushServers > 0:
    debug "Message propagated via Lightpush",
      msg_hash = task.loggedHash(), peerId = shortLog(peer.peerId)
    task.state = DeliveryState.SuccessfullyPropagated
    if task.firstPropagatedTime.isNone():
      task.firstPropagatedTime = Opt.some(Moment.now())
    task.resendExclude.incl(peer.peerId)
    # TODO: with a simple retry processor it might be more accurate to say `Sent`
  else:
    # Controversial state, publish says ok but no peer. It should not happen.
    debug "Lightpush publish returned zero peers, the task waits for a retry",
      msg_hash = task.loggedHash(), peerId = shortLog(peer.peerId)
    task.state = DeliveryState.NextRoundRetry

  return
