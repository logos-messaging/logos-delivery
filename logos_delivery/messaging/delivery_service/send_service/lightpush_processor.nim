import chronicles, chronos, results, metrics, brokers/broker_context
import logos_delivery/waku/waku_core, logos_delivery/waku/waku
import logos_delivery/waku/api/publish
import logos_delivery/messaging/messaging_metrics

import ./[delivery_task, send_processor]

logScope:
  topics = "send service lightpush processor"

const ResendTimeout = chronos.seconds(5)
  ## Bounds dial + RPC for one Store-miss resend so a stalled dial leaves room
  ## for remaining resends within `DeliveryWindow`.

type LightpushSendProcessor* = ref object of BaseSendProcessor
  waku: Waku
  resendTimeout: Duration = ResendTimeout

proc new*(
    T: typedesc[LightpushSendProcessor], waku: Waku, brokerCtx: BrokerContext
): T =
  return T(waku: waku, brokerCtx: brokerCtx)

method isValidProcessor*(
    self: LightpushSendProcessor, task: DeliveryTask
): bool {.gcsafe.} =
  return self.waku.lightpushPeerAvailable(task.pubsubTopic)

method canResend*(self: LightpushSendProcessor, task: DeliveryTask): bool {.gcsafe.} =
  return self.waku.lightpushPeerAvailable(task.pubsubTopic)

method resendImpl*(
    self: LightpushSendProcessor, task: DeliveryTask
) {.async: (raises: [CancelledError]).} =
  ## Sends a message that no Store node reported once more. A service node that
  ## has not seen the message, such as a Store node that joined the mesh after the
  ## first propagation, relays it. Relay is not used, as GossipSub drops a message
  ## that it already saw.
  task.resendCount.inc()
  try:
    (
      await self.waku.lightpushPublishToAny(
        task.pubsubTopic, task.msg, timeout = Opt.some(self.resendTimeout)
      )
    ).isOkOr:
      debug "Lightpush resend failed",
        msg_hash = task.loggedHash(), error = error.desc.get($error.code)
      return
    debug "Message resent via Lightpush after a Store miss",
      msg_hash = task.msgHash.to0xHex(), resendCount = task.resendCount
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    debug "Lightpush resend failed", msg_hash = task.loggedHash(), error = exc.msg

method sendImpl*(
    self: LightpushSendProcessor, task: DeliveryTask
): Future[void] {.async.} =
  task.tryCount.inc()
  debug "Trying message delivery via Lightpush",
    msg_hash = task.msgHash.to0xHex(), tryCount = task.tryCount

  # A stop of the send service during the publish must leave `deanonymized` set.
  let wasDeanonymized = task.deanonymized
  task.deanonymized = true
  let published = await self.waku.lightpushPublishToAny(task.pubsubTopic, task.msg)
  if published.isErr() and published.error.localErrorCode.notSent():
    task.deanonymized = wasDeanonymized
  let numLightpushServers = published.valueOr:
    if error.localErrorCode.isDuplicate():
      task.markSeenOnNetwork()
      debug "Lightpush service rejected the message as already seen",
        msg_hash = task.loggedHash()
      return
    let errorMessage = error.desc.get($error.code)
    # Added for the logging policy
    logos_delivery_send_attempt_failures.inc(labelValues = ["lightpush"])
    debug "Lightpush send attempt failed",
      msg_hash = task.loggedHash(), tryCount = task.tryCount, error = errorMessage

    if error.localErrorCode.isRlnRejection():
      task.parkForRlnProofRefresh(self.waku, error)
      return

    case error.code
    of LightPushErrorCode.NO_PEERS_TO_RELAY, LightPushErrorCode.TOO_MANY_REQUESTS,
        LightPushErrorCode.OUT_OF_RLN_PROOF, LightPushErrorCode.SERVICE_NOT_AVAILABLE,
        LightPushErrorCode.INTERNAL_SERVER_ERROR:
      task.state = DeliveryState.NextRoundRetry
    else:
      # the message is malformed, send error
      task.state = DeliveryState.FailedToDeliver
      task.errorDesc = errorMessage
    return

  if numLightpushServers > 0:
    debug "Message propagated via Lightpush", msg_hash = task.msgHash.to0xHex()
    task.state = DeliveryState.SuccessfullyPropagated
    if task.firstPropagatedTime.isNone():
      task.firstPropagatedTime = Opt.some(Moment.now())
    # TODO: with a simple retry processor it might be more accurate to say `Sent`
  else:
    # Controversial state, publish says ok but no peer. It should not happen.
    debug "Lightpush publish returned zero peers, the task waits for a retry",
      msg_hash = task.loggedHash()
    task.state = DeliveryState.NextRoundRetry

  return
