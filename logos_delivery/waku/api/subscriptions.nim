## Waku layer API — content-topic subscription operations.
##
## These wrap the node's `SubscriptionManager`, which resolves each content
## topic to its autosharding shard. They give the layers above (messaging) a
## kernel-level entry point so they never reach into `waku.node` internals.
{.push raises: [].}

import std/[sets, strutils]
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

proc isNetworkShard*(self: Waku, topic: PubsubTopic): bool =
  ## True when a message of the network of this node can be on the pubsub topic `topic`.
  ## With auto-sharding, `topic` must be a network shard or an extra listen shard.
  ## With no auto-sharding, `topic` must be the exact text of a shard topic.
  # `RelayShard.parse` raises a Defect for a text that is only the prefix.
  if not topic.startsWith("/waku/2/rs/"):
    return false
  let shard = RelayShard.parse(topic).valueOr:
    return false
  # A text with more characters, as in a shard `00`, is not a shard topic.
  if $shard != topic:
    return false
  if topic in self.node.subscriptionManager.extraListenShards:
    return true
  let sharding = self.node.wakuAutoSharding.valueOr:
    return true
  return shard.clusterId == sharding.clusterId and shard.shardId in sharding.shards

proc resolveContentTopicShards*(
    self: Waku, contentTopic: ContentTopic
): Result[seq[PubsubTopic], string] =
  ## Maps `contentTopic` to its primary shard plus any extra listen shards.
  return self.node.subscriptionManager.contentTopicShards(contentTopic)
