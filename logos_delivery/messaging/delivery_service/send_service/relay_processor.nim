import results, chronos, chronicles, metrics
import brokers/broker_context
import logos_delivery/waku/waku_core
import logos_delivery/waku/waku, logos_delivery/waku/api/publish
import logos_delivery/waku/requests/health_requests
import logos_delivery/api/types
import logos_delivery/messaging/messaging_metrics
import ./[delivery_task, send_processor]

logScope:
  topics = "send service relay processor"

type RelaySendProcessor* = ref object of BaseSendProcessor
  waku: Waku
  publishProc: PushMessageHandler
  fallbackStateToSet: DeliveryState

proc new*(
    T: typedesc[RelaySendProcessor],
    lightpushAvailable: bool,
    publishProc: PushMessageHandler,
    waku: Waku,
    brokerCtx: BrokerContext,
): RelaySendProcessor =
  let fallbackStateToSet =
    if lightpushAvailable:
      DeliveryState.FallbackRetry
    else:
      DeliveryState.FailedToDeliver

  return RelaySendProcessor(
    waku: waku,
    publishProc: publishProc,
    fallbackStateToSet: fallbackStateToSet,
    brokerCtx: brokerCtx,
  )

proc isTopicHealthy(self: RelaySendProcessor, topic: PubsubTopic): bool {.gcsafe.} =
  let healthReport = RequestShardTopicsHealth.request(self.brokerCtx, @[topic]).valueOr:
    debug "isTopicHealthy: failed to get health report", topic = topic, error = error
    return false

  if healthReport.topicHealth.len() < 1:
    debug "isTopicHealthy: no topic health entries", topic = topic
    return false
  let health = healthReport.topicHealth[0].health
  debug "isTopicHealthy: topic health is ", topic = topic, health = health
  return health == MINIMALLY_HEALTHY or health == SUFFICIENTLY_HEALTHY

method isValidProcessor*(
    self: RelaySendProcessor, task: DeliveryTask
): bool {.gcsafe.} =
  # Topic health query is not reliable enough after a fresh subscribe...
  # return self.isTopicHealthy(task.pubsubTopic)
  return true

method sendImpl*(self: RelaySendProcessor, task: DeliveryTask) {.async.} =
  task.tryCount.inc()
  debug "Trying message delivery via Relay",
    msg_hash = task.msgHash.to0xHex(), tryCount = task.tryCount

  # A stop of the send service during the publish must leave `deanonymized` set.
  let wasDeanonymized = task.deanonymized
  task.deanonymized = true
  let published = await self.publishProc(task.pubsubTopic, task.msg)
  if published.isErr() and published.error.localErrorCode.notSent():
    task.deanonymized = wasDeanonymized
  let noOfPublishedPeers = published.valueOr:
    if error.localErrorCode.isDuplicate():
      task.markSeenOnNetwork()
      debug "Relay rejected the message as already seen", msg_hash = task.loggedHash()
      return
    let errorMessage = error.desc.get($error.code)
    # Added for the logging policy
    logos_delivery_send_attempt_failures.inc(labelValues = ["relay"])
    debug "Relay send attempt failed",
      msg_hash = task.loggedHash(), tryCount = task.tryCount, error = errorMessage

    if error.localErrorCode.isRlnRejection():
      task.parkForRlnProofRefresh(self.waku, error)
      return

    task.state =
      if error.localErrorCode == PublishLocalErrorCode.NoRelayPeer:
        self.fallbackStateToSet
      else:
        DeliveryState.FailedToDeliver
    if task.state == DeliveryState.FailedToDeliver:
      task.errorDesc = errorMessage
    return

  if noOfPublishedPeers > 0:
    debug "Message propagated via Relay",
      msg_hash = task.msgHash.to0xHex(), noOfPeers = noOfPublishedPeers
    task.state = DeliveryState.SuccessfullyPropagated
    if task.firstPropagatedTime.isNone():
      task.firstPropagatedTime = Opt.some(Moment.now())
  else:
    # It shall not happen, but still covering it
    task.state = self.fallbackStateToSet
