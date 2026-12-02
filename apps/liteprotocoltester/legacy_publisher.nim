import std/strutils, chronos, results
import logos_delivery/waku/[waku_node, waku_core, waku_core/publish_errors]
import publisher_base

type LegacyPublisher* = ref object of PublisherBase

proc new*(T: type LegacyPublisher, wakuNode: WakuNode): T =
  if isNil(wakuNode.wakuLegacyLightpushClient):
    wakuNode.mountLegacyLightPushClient()

  return LegacyPublisher(wakuNode: wakuNode)

method send*(
    self: LegacyPublisher,
    topic: PubsubTopic,
    message: WakuMessage,
    servicePeer: RemotePeerInfo,
): Future[Result[void, PublisherError]] {.async.} =
  discard (
    await self.wakuNode.legacyLightpushPublish(Opt.some(topic), message, servicePeer)
  ).valueOr:
    # The legacy client returns text. Keep its dial classification here.
    let localErrorCode =
      if error.toLower().contains("dial"):
        PublishLocalErrorCode.DialFailure
      else:
        PublishLocalErrorCode.OtherError
    return err(PublisherError(localErrorCode: localErrorCode, desc: error))
  return ok()
