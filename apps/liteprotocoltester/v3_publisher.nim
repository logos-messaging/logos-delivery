import results, chronos
import logos_delivery/waku/[waku_node, waku_core, waku_lightpush, waku_lightpush/common]
import publisher_base

type V3Publisher* = ref object of PublisherBase

proc new*(T: type V3Publisher, wakuNode: WakuNode): T =
  if isNil(wakuNode.wakuLightpushClient):
    wakuNode.mountLightPushClient()

  return V3Publisher(wakuNode: wakuNode)

method send*(
    self: V3Publisher,
    topic: PubsubTopic,
    message: WakuMessage,
    servicePeer: RemotePeerInfo,
): Future[Result[void, PublisherError]] {.async.} =
  discard (
    await self.wakuNode.lightpushPublish(
      Opt.some(topic), message, Opt.some(servicePeer)
    )
  ).valueOr:
    let desc =
      if error.localErrorCode == PublishLocalErrorCode.DialFailure:
        "dial_failure"
      else:
        $error.code
    return err(PublisherError(localErrorCode: error.localErrorCode, desc: desc))
  return ok()
