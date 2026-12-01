import chronos, results
import logos_delivery/waku/[waku_node, waku_core, waku_core/publish_errors]

type PublisherError* = object
  localErrorCode*: PublishLocalErrorCode
  desc*: string

type PublisherBase* = ref object of RootObj
  wakuNode*: WakuNode

method send*(
    self: PublisherBase,
    topic: PubsubTopic,
    message: WakuMessage,
    servicePeer: RemotePeerInfo,
): Future[Result[void, PublisherError]] {.base, async.} =
  discard
