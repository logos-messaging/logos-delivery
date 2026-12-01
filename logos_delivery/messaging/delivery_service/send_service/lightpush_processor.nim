import std/sets
import chronicles, chronos, results, metrics, brokers/broker_context
import logos_delivery/waku/waku_core, logos_delivery/waku/waku
import logos_delivery/waku/api/publish
import logos_delivery/messaging/messaging_metrics

import ./[delivery_task, send_processor]

logScope:
  topics = "send service lightpush processor"

const LightpushAttemptTimeout = chronos.seconds(5)
  ## Bounds each attempt so a stalled peer leaves time to try another.

type LightpushSendProcessor* = ref object of BaseSendProcessor
  waku: Waku

proc new*(
    T: typedesc[LightpushSendProcessor], waku: Waku, brokerCtx: BrokerContext
): T =
  return T(waku: waku, brokerCtx: brokerCtx)

method isValidProcessor*(
    self: LightpushSendProcessor, task: DeliveryTask
): bool {.gcsafe.} =
  return self.waku.lightpushPeerAvailable(task.pubsubTopic)

method canResend*(self: LightpushSendProcessor, task: DeliveryTask): bool {.gcsafe.} =
  return self.waku.selectLightpushPeer(task.pubsubTopic, task.lightpushRelayed).isSome()

proc selectAttemptPeer(
    self: LightpushSendProcessor, task: DeliveryTask
): Opt[RemotePeerInfo] =
  let excluded = task.lightpushFailed + task.lightpushRelayed
  let peer = self.waku.selectLightpushPeer(task.pubsubTopic, excluded)
  if peer.isSome() or task.lightpushFailed.len == 0:
    return peer

  # A transient failure gets the other peers a turn. Start a new pass when
  # every eligible peer has failed.
  task.lightpushFailed.clear()
  return self.waku.selectLightpushPeer(task.pubsubTopic, task.lightpushRelayed)

method resendImpl*(
    self: LightpushSendProcessor, task: DeliveryTask
) {.async: (raises: [CancelledError]).} =
  ## Sends a message that no Store node reported once more. A service node that
  ## has not seen the message, such as a Store node that joined the mesh after the
  ## first propagation, relays it. Relay is not used, as GossipSub drops a message
  ## that it already saw.
  let peer = self.selectAttemptPeer(task).valueOr:
    return
  task.resendCount.inc()
  try:
    let publish = self.waku.lightpushPublishToPeer(task.pubsubTopic, task.msg, peer)
    if not await publish.withTimeout(LightpushAttemptTimeout):
      task.lightpushFailed.incl(peer.peerId)
      debug "Lightpush resend timed out", msgHash = task.loggedHash()
      return
    let relayed = publish.read().valueOr:
      debug "Lightpush resend failed",
        msgHash = task.loggedHash(), error = error.desc.get($error.code)
      if error.localErrorCode in {
        PublishLocalErrorCode.RlnProofNotReady,
        PublishLocalErrorCode.RlnProofBudgetExhausted,
        PublishLocalErrorCode.RlnProofAttachmentFailed,
        PublishLocalErrorCode.RlnProofAttachmentRejected,
      }:
        task.resendCount.dec()
      elif not error.localErrorCode.isRlnRejection() and (
        not error.localErrorCode.notSent() or
        error.localErrorCode == PublishLocalErrorCode.DialFailure
      ):
        task.lightpushFailed.incl(peer.peerId)
      return
    if relayed == 0:
      task.lightpushFailed.incl(peer.peerId)
      return
    task.lightpushRelayed.incl(peer.peerId)
    debug "Message resent via Lightpush after a Store miss",
      msgHash = task.msgHash.to0xHex(), resendCount = task.resendCount
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    debug "Lightpush resend failed", msgHash = task.loggedHash(), error = exc.msg

method sendImpl*(
    self: LightpushSendProcessor, task: DeliveryTask
): Future[void] {.async.} =
  let peer = self.selectAttemptPeer(task).valueOr:
    task.state = DeliveryState.NextRoundRetry
    return
  task.tryCount.inc()
  debug "Trying message delivery via Lightpush",
    msgHash = task.msgHash.to0xHex(), tryCount = task.tryCount

  # A stop of the send service during the publish must leave `deanonymized` set.
  let wasDeanonymized = task.deanonymized
  task.deanonymized = true
  let publish = self.waku.lightpushPublishToPeer(task.pubsubTopic, task.msg, peer)
  if not await publish.withTimeout(LightpushAttemptTimeout):
    logos_delivery_send_attempt_failures.inc(labelValues = ["lightpush"])
    task.lightpushFailed.incl(peer.peerId)
    task.state = DeliveryState.NextRoundRetry
    debug "Lightpush send timed out", msgHash = task.loggedHash()
    return

  let published = publish.read()
  if published.isErr() and published.error.localErrorCode.notSent():
    task.deanonymized = wasDeanonymized
  let numLightpushServers = published.valueOr:
    let errorMessage = error.desc.get($error.code)
    # Added for the logging policy
    logos_delivery_send_attempt_failures.inc(labelValues = ["lightpush"])
    debug "Lightpush send attempt failed",
      msgHash = task.loggedHash(), tryCount = task.tryCount, error = errorMessage

    if error.localErrorCode.isRlnRejection():
      task.parkForRlnProofRefresh(self.waku, error)
      return

    case error.code
    of LightPushErrorCode.NO_PEERS_TO_RELAY, LightPushErrorCode.TOO_MANY_REQUESTS,
        LightPushErrorCode.SERVICE_NOT_AVAILABLE,
        LightPushErrorCode.INTERNAL_SERVER_ERROR:
      task.state = DeliveryState.NextRoundRetry
      if not error.localErrorCode.notSent() or
          error.localErrorCode == PublishLocalErrorCode.DialFailure:
        task.lightpushFailed.incl(peer.peerId)
    of LightPushErrorCode.OUT_OF_RLN_PROOF:
      task.state = DeliveryState.NextRoundRetry
    else:
      # Request rejections and unknown statuses end this delivery.
      task.state = DeliveryState.FailedToDeliver
      task.errorDesc = errorMessage
    return

  if numLightpushServers > 0:
    debug "Message propagated via Lightpush", msgHash = task.msgHash.to0xHex()
    task.state = DeliveryState.SuccessfullyPropagated
    if task.firstPropagatedTime.isNone():
      task.firstPropagatedTime = Opt.some(Moment.now())
    # A resend after a Store miss must reach a node that has not seen the
    # message, so the peer that relayed it is demoted from the resend path.
    task.lightpushRelayed.incl(peer.peerId)
    # TODO: with a simple retry processor it might be more accurate to say `Sent`
  else:
    task.lightpushFailed.incl(peer.peerId)
    # Controversial state, publish says ok but no peer. It should not happen.
    debug "Lightpush publish returned zero peers, the task waits for a retry",
      msgHash = task.loggedHash()
    task.state = DeliveryState.NextRoundRetry

  return
