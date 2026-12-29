## Waku layer API — filter (light client) operations.
{.push raises: [].}

import results, chronos, chronicles

import logos_delivery/waku/waku
import
  logos_delivery/waku/[
    waku_core,
    waku_core/subscription/push_handler,
    node/waku_node,
    node/waku_node/filter,
    node/peer_manager,
    waku_filter_v2/client,
    waku_filter_v2/common,
  ]

const FilterOpTimeout = 5.seconds

proc filterSubscribe*(
    self: Waku,
    pubsubTopic: PubsubTopic,
    contentTopics: seq[ContentTopic],
    pushHandler: FilterPushHandler,
): Future[Result[bool, string]] {.async: (raises: [CancelledError]).} =
  ## Registers `pushHandler` for incoming filtered messages, selects a filter
  ## service peer, and subscribes.
  if self.isEdgePaused():
    return err("node is paused")
  if self.node.wakuFilterClient.isNil():
    return err("wakuFilterClient is not mounted")

  self.node.wakuFilterClient.registerPushHandler(pushHandler)

  let peer = self.node.peerManager.selectPeer(WakuFilterSubscribeCodec).valueOr:
    return err("could not find peer with WakuFilterSubscribeCodec when subscribing")

  (
    await self.node.filterSubscribe(
      Opt.some(pubsubTopic), contentTopics, peer, Opt.some(FilterOpTimeout)
    )
  ).isOkOr:
    return err("failed filter subscribe: " & $error)

  return ok(true)

proc filterUnsubscribe*(
    self: Waku, pubsubTopic: PubsubTopic, contentTopics: seq[ContentTopic]
): Future[Result[bool, string]] {.async: (raises: [CancelledError]).} =
  ## Selects a filter service peer and unsubscribes the given content topics.
  if self.isEdgePaused():
    return err("node is paused")
  if self.node.wakuFilterClient.isNil():
    return err("wakuFilterClient is not mounted")

  let peer = self.node.peerManager.selectPeer(WakuFilterSubscribeCodec).valueOr:
    return err("could not find peer with WakuFilterSubscribeCodec when unsubscribing")

  (
    await self.node.filterUnsubscribe(
      Opt.some(pubsubTopic), contentTopics, peer, Opt.some(FilterOpTimeout)
    )
  ).isOkOr:
    return err("failed filter unsubscribe: " & $error)

  return ok(true)

proc filterUnsubscribeAll*(
    self: Waku
): Future[Result[bool, string]] {.async: (raises: [CancelledError]).} =
  ## Selects a filter service peer and unsubscribes from everything.
  if self.isEdgePaused():
    return err("node is paused")
  if self.node.wakuFilterClient.isNil():
    return err("wakuFilterClient is not mounted")

  let peer = self.node.peerManager.selectPeer(WakuFilterSubscribeCodec).valueOr:
    return
      err("could not find peer with WakuFilterSubscribeCodec when unsubscribing all")

  (await self.node.filterUnsubscribeAll(peer, Opt.some(FilterOpTimeout))).isOkOr:
    return err("failed filter unsubscribe all: " & $error)

  return ok(true)
