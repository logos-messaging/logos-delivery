## Waku layer API — content-topic subscription operations.
##
## These wrap the node's `SubscriptionManager`, which resolves each content
## topic to its autosharding shard. They give the layers above (messaging) a
## kernel-level entry point so they never reach into `waku.node` internals.
{.push raises: [].}

import std/sets
import results

import logos_delivery/waku/waku
import logos_delivery/waku/[waku_core, node/waku_node, node/subscription_manager]
import logos_delivery/waku/api/capabilities

export capabilities

proc subscribe*(
    self: Waku, contentTopic: ContentTopic, via: ReceivePath
): Result[void, string] =
  ## Subscribes to `contentTopic`, resolving its shard via autosharding. `via` is
  ## the path the caller expects: a relay node receives only through relay, and a
  ## node without relay only through filter. Any other `via` returns an error.
  case via
  of ReceivePath.Relay:
    if self.node.wakuRelay.isNil():
      return err("cannot receive through relay: relay is not mounted: " & contentTopic)
  of ReceivePath.Filter:
    if self.node.wakuFilterClient.isNil():
      return err(
        "cannot receive through filter: the filter client is not mounted: " &
          contentTopic
      )
    if not self.node.wakuRelay.isNil():
      return err(
        "cannot receive through filter: a relay node receives through relay: " &
          contentTopic
      )
  return self.node.subscriptionManager.subscribe(contentTopic)

proc unsubscribe*(self: Waku, contentTopic: ContentTopic): Result[void, string] =
  ## Unsubscribes from `contentTopic`, resolving its shard via autosharding.
  return self.node.subscriptionManager.unsubscribe(contentTopic)

proc isSubscribed*(self: Waku, contentTopic: ContentTopic): Result[bool, string] =
  ## True if the node already subscribes to `contentTopic`.
  return self.node.subscriptionManager.isSubscribed(contentTopic)

proc isContentSubscribed*(
    self: Waku, shard: PubsubTopic, contentTopic: ContentTopic
): bool =
  ## True if `contentTopic` is subscribed on the given `shard` (pubsub topic).
  return self.node.subscriptionManager.isContentSubscribed(shard, contentTopic)

proc isAutoshardingConfigured*(self: Waku): bool =
  ## True when content topics resolve to shards (a network preset or
  ## --num-shards-in-network is set).
  return self.node.wakuAutoSharding.isSome()

proc subscribedContentTopics*(self: Waku): seq[(PubsubTopic, HashSet[ContentTopic])] =
  ## Snapshot of every shard with its non-empty content-topic set.
  var res: seq[(PubsubTopic, HashSet[ContentTopic])]
  for shard, contentTopics in self.node.subscriptionManager.subscribedContentTopics:
    res.add((shard, contentTopics))
  return res

proc resolveContentTopicShards*(
    self: Waku, contentTopic: ContentTopic
): Result[seq[PubsubTopic], string] =
  ## Maps `contentTopic` to its primary shard plus any extra listen shards.
  if self.isNil() or self.node.isNil():
    return err("Waku node is not initialized")
  let primary =
    (?self.node.deduceRelayShard(contentTopic, Opt.none(PubsubTopic))).toPubsubTopic()
  var shards = @[primary]
  if not self.node.subscriptionManager.isNil():
    for extra in self.node.subscriptionManager.extraListenShards:
      if extra notin shards:
        shards.add(extra)
  return ok(shards)
