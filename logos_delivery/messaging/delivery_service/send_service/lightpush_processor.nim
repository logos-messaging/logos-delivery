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
  handled: HashSet[PeerId] ## may already have the message, skipped on a resend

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

proc peerHistoryFor(
    self: LightpushSendProcessor, msgHash: WakuMessageHash
): LightpushPeerHistory =
  let now = Moment.now()
  self.peerHistory.expire(now)
  if msgHash notin self.peerHistory:
    return LightpushPeerHistory()
  return self.peerHistory.mgetOrPut(msgHash, LightpushPeerHistory(), now)

proc recordFailedPeer(
    self: LightpushSendProcessor, msgHash: WakuMessageHash, peerId: PeerId
) =
  self.peerHistory.mgetOrPut(msgHash, LightpushPeerHistory()).failed.incl(peerId)

proc recordHandledPeer(
    self: LightpushSendProcessor, msgHash: WakuMessageHash, peerId: PeerId
) =
  self.peerHistory.mgetOrPut(msgHash, LightpushPeerHistory()).handled.incl(peerId)

func markRetryableFailure(history: var LightpushPeerHistory, peerId: PeerId) =
  history.handled.excl(peerId)
  history.failed.incl(peerId)

method isValidProcessor*(
    self: LightpushSendProcessor, task: DeliveryTask
): bool {.gcsafe.} =
  return self.waku.lightpushPeerAvailable(task.pubsubTopic)

method canResend*(
    self: LightpushSendProcessor, task: DeliveryTask
): bool {.gcsafe, raises: [].} =
  return self.waku.lightpushPeerAvailable(
    task.pubsubTopic, self.peerHistoryFor(task.msgHash).handled
  )

method resendImpl*(
    self: LightpushSendProcessor, task: DeliveryTask
) {.async: (raises: [CancelledError]).} =
  ## Sends a message that no Store node reported once more. A service node that
  ## has not seen the message, such as a Store node that joined the mesh after the
  ## first propagation, relays it. Relay is not used, as GossipSub drops a message
  ## that it already saw.
  let history = self.peerHistoryFor(task.msgHash)
  let peer = self.waku.selectLightpushPeer(
    task.pubsubTopic, history.handled, history.failed
  ).valueOr:
    debug "Lightpush resend skipped, no eligible peer", msg_hash = task.loggedHash()
    return
  task.resendCount.inc()
  # Record before await so a cancel or post-write failure still excludes this peer.
  self.recordHandledPeer(task.msgHash, peer.peerId)
  (
    await self.waku.lightpushPublishToPeer(
      task.pubsubTopic, task.msg, peer, timeout = Opt.some(self.attemptTimeout)
    )
  ).isOkOr:
    if error.localErrorCode.notSent() or
        error.code == LightPushErrorCode.TOO_MANY_REQUESTS:
      # The peer did not get or refused the message, so a later resend can try it again.
      self.peerHistory
        .mgetOrPut(task.msgHash, LightpushPeerHistory())
        .markRetryableFailure(peer.peerId)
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
    task.pubsubTopic, deprioritize = self.peerHistoryFor(task.msgHash).failed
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
      self.recordHandledPeer(task.msgHash, peer.peerId)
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
        self.recordHandledPeer(task.msgHash, peer.peerId)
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
    self.recordHandledPeer(task.msgHash, peer.peerId)
    # TODO: with a simple retry processor it might be more accurate to say `Sent`
  else:
    # Controversial state, publish says ok but no peer. It should not happen.
    debug "Lightpush publish returned zero peers, the task waits for a retry",
      msg_hash = task.loggedHash(), peerId = shortLog(peer.peerId)
    task.state = DeliveryState.NextRoundRetry

  return
