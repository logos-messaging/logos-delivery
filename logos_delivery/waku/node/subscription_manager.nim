import std/[sequtils, sets, tables], chronos, chronicles, metrics, results

import libp2p/[peerid, peerinfo]
import brokers/broker_context

import
  logos_delivery/waku/[
    waku_core,
    waku_core/topics/sharding,
    node/waku_node,
    node/node_telemetry,
    waku_relay,
    waku_archive,
    waku_store_sync,
    waku_filter_v2/common as filter_common,
    waku_filter_v2/client as filter_client,
    waku_filter_v2/protocol as filter_protocol,
    api/events/health_events,
    api/events/peer_events,
    api/events/subscription_events,
    requests/health_requests,
    node/peer_manager,
    node/health_monitor/topic_health,
    node/health_monitor/connection_status,
  ]
import logos_delivery/api/events/kernel_events

{.push raises: [].}

proc registerRelayHandler(
    node: WakuNode, shard: PubsubTopic, appHandler: WakuRelayHandler = nil
): bool =
  ## Returns true iff we did a new (and only) subscription for this shard in GossipSub.
  let alreadySubscribed = node.wakuRelay.isSubscribed(shard)

  if not appHandler.isNil():
    if not alreadySubscribed or not node.legacyAppHandlers.hasKey(shard):
      node.legacyAppHandlers[shard] = appHandler
    else:
      debug "Legacy appHandler already exists for active shard, ignoring new handler",
        shard

  if alreadySubscribed:
    return false

  proc traceHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
    let msgSizeKB = msg.payload.len / 1000

    logos_delivery_node_messages.inc(labelValues = ["relay"])
    logos_delivery_histogram_message_size.observe(msgSizeKB)

  proc filterHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
    if node.wakuFilter.isNil():
      return

    await node.wakuFilter.handleMessage(topic, msg)

  proc archiveHandler(
      topic: PubsubTopic, msg: WakuMessage
  ): Future[bool] {.async, gcsafe.} =
    ## Tells whether the message may be offered to sync peers: only one the archive
    ## holds. A message it rejected must stay out of the sync index, or sync would
    ## never fetch it, and a node without an archive holds nothing.
    if node.wakuArchive.isNil():
      return false

    return (await node.wakuArchive.handleMessage(topic, msg)).isOk()

  proc syncHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
    if node.wakuStoreReconciliation.isNil():
      return

    node.wakuStoreReconciliation.messageIngress(topic, msg)

  proc internalHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
    MessageSeenEvent.emit(node.brokerCtx, topic, msg)

  proc serveHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
    ## What the node does with a message it holds, whether it received or published it.
    await filterHandler(topic, msg)
    if await archiveHandler(topic, msg):
      await syncHandler(topic, msg)

  let uniqueTopicHandler = proc(
      topic: PubsubTopic, msg: WakuMessage
  ): Future[void] {.async, gcsafe.} =
    await traceHandler(topic, msg)
    # `internalHandler` emits `MessageSeenEvent`, and a send waits for that event.
    # So it runs before `serveHandler`, which pushes to filter and writes the archive.
    await internalHandler(topic, msg)
    await serveHandler(topic, msg)

    if node.legacyAppHandlers.hasKey(topic) and not node.legacyAppHandlers[topic].isNil():
      await node.legacyAppHandlers[topic](topic, msg)

  if node.wakuRelay.ownMessageHandler.isNil():
    node.wakuRelay.ownMessageHandler = serveHandler
  node.wakuRelay.subscribe(shard, uniqueTopicHandler)
  return true

proc unregisterRelayHandler(node: WakuNode, shard: PubsubTopic): bool =
  ## Returns true iff we had a subscription for this shard in GossipSub and it was removed.
  if node.legacyAppHandlers.hasKey(shard):
    node.legacyAppHandlers.del(shard)

  if node.wakuRelay.isSubscribed(shard):
    node.wakuRelay.unsubscribe(shard)
    return true
  return false

proc doRelaySubscribe(
    node: WakuNode, shard: PubsubTopic, appHandler: WakuRelayHandler = nil
): bool =
  ## Subscribes the node to a shard.
  ## Returns true if we actually subscribed (transitioned from unsubscribed to subscribed).
  ## Emit the shard subscription event if we actually subscribed.
  let installed = node.registerRelayHandler(shard, appHandler)
  if installed:
    ShardSubscribedEvent.emit(node.brokerCtx, ShardSubscribedEvent(topic: shard))
  return installed

proc doRelayUnsubscribe(node: WakuNode, shard: PubsubTopic): bool =
  ## Unsubscribes the node from a shard.
  ## Returns true if we actually unsubscribed (transitioned from subscribed to unsubscribed).
  ## Emit the shard unsubscription event if we actually unsubscribed.
  let unsubscribed = node.unregisterRelayHandler(shard)
  if unsubscribed:
    ShardUnsubscribedEvent.emit(node.brokerCtx, ShardUnsubscribedEvent(topic: shard))
  return unsubscribed

const EdgeFilterLoopInterval = chronos.seconds(30)
  ## Interval for the edge filter health ping loop, and for the new
  ## reconciliation of a shard with too few filter peers.
const EdgeFilterSubLoopDebounce = chronos.seconds(1)
  ## Debounce delay to coalesce rapid-fire wakeups into a single reconciliation pass.
const EdgeFilterFailedPeerTtl = chronos.minutes(2)
  ## How long a peer that failed a filter RPC or ping stays deprioritized on a shard.

proc new*(T: type SubscriptionManager, node: WakuNode): T =
  T(
    node: node,
    shards: initTable[PubsubTopic, ShardSubscription](),
    edgeFilterSubStates: initTable[PubsubTopic, EdgeFilterSubState](),
    edgeFilterWakeup: newAsyncEvent(),
    edgeFilterPassEnd: newAsyncEvent(),
    edgeFilterLoopInterval: EdgeFilterLoopInterval,
    edgeFilterSubLoopDebounce: EdgeFilterSubLoopDebounce,
    edgeFilterFailedPeerTtl: EdgeFilterFailedPeerTtl,
  )

func wanted(entry: ShardSubscription): bool =
  ## True if the shard has content-topic interest or a direct subscription.
  return entry.contentTopics.len > 0 or entry.directShardSub

proc isContentSubscribed*(
    self: SubscriptionManager, shard: PubsubTopic, contentTopic: ContentTopic
): bool =
  self.shards.withValue(shard, sub):
    return contentTopic in sub.contentTopics
  return false

iterator subscribedContentTopics*(
    self: SubscriptionManager
): (PubsubTopic, HashSet[ContentTopic]) =
  ## Yields each shard with its non-empty content-topic set.
  for shard, sub in self.shards.pairs:
    if sub.contentTopics.len > 0:
      yield (shard, sub.contentTopics)

func toTopicHealth*(peersCount: int): TopicHealth =
  if peersCount >= HealthyThreshold:
    return TopicHealth.SUFFICIENTLY_HEALTHY
  elif peersCount > 0:
    return TopicHealth.MINIMALLY_HEALTHY
  else:
    return TopicHealth.UNHEALTHY

proc edgeFilterPeerCount*(self: SubscriptionManager, shard: PubsubTopic): int =
  self.edgeFilterSubStates.withValue(shard, state):
    return state.peers.len
  return 0

proc reportedShardHealth(self: SubscriptionManager, shard: PubsubTopic): TopicHealth =
  ## The stored health of `shard`, which the health loops compare a new
  ## health with. `UNHEALTHY` when the node stores none.
  if not self.node.wakuRelay.isNil():
    return self.node.wakuRelay.topicsHealth.getOrDefault(shard, TopicHealth.UNHEALTHY)
  self.edgeFilterSubStates.withValue(shard, state):
    return state.currentHealth
  return TopicHealth.UNHEALTHY

proc getShardForContentTopic(
    self: SubscriptionManager, topic: ContentTopic
): Result[PubsubTopic, string] =
  if self.node.wakuAutoSharding.isSome():
    let shardObj = ?self.node.wakuAutoSharding.get().getShard(topic)
    return ok($shardObj)

  return err("autosharding is not configured; pass an explicit shard")

proc subscribeShard*(
    self: SubscriptionManager, shard: PubsubTopic, handler: WakuRelayHandler = nil
): Result[void, string] =
  ## Subscribes to the shard directly and joins the relay mesh.
  var added = false
  self.shards.withValue(shard, entry):
    if not entry.directShardSub:
      entry.directShardSub = true
      added = true
  do:
    self.shards[shard] = ShardSubscription(
      contentTopics: initHashSet[ContentTopic](), directShardSub: true
    )
    added = true
  if added:
    self.edgeFilterWakeup.fire()
  if not isNil(self.node.wakuRelay):
    discard self.node.doRelaySubscribe(shard, handler)
  return ok()

proc unsubscribeShard*(
    self: SubscriptionManager, shard: PubsubTopic
): Result[void, string] =
  ## Drops the direct shard subscription; unsubscribes the mesh if no content topic wants it.
  var removed = false
  var shardEmpty = false
  self.shards.withValue(shard, entry):
    if entry.directShardSub:
      entry.directShardSub = false
      removed = true
      shardEmpty = not entry[].wanted()
  if removed:
    self.edgeFilterWakeup.fire()
    if shardEmpty:
      self.shards.del(shard)
      if not isNil(self.node.wakuRelay):
        discard self.node.doRelayUnsubscribe(shard)
  return ok()

proc subscribe*(
    self: SubscriptionManager,
    shard: PubsubTopic,
    contentTopic: ContentTopic,
    handler: WakuRelayHandler = nil,
): Result[void, string] =
  ## Adds content-topic interest on the shard and joins the relay mesh.
  var added = false
  self.shards.withValue(shard, entry):
    if contentTopic notin entry.contentTopics:
      entry.contentTopics.incl(contentTopic)
      added = true
  do:
    var entry = ShardSubscription(contentTopics: initHashSet[ContentTopic]())
    entry.contentTopics.incl(contentTopic)
    self.shards[shard] = entry
    added = true
  if added:
    self.edgeFilterWakeup.fire()
  if not isNil(self.node.wakuRelay):
    discard self.node.doRelaySubscribe(shard, handler)
  if added:
    ContentTopicSubscribedEvent.emit(self.node.brokerCtx, shard, contentTopic)
    # A listener learns the health of the shard at each subscribe, and the
    # health loops report each change after it.
    EventShardTopicHealthChange.emit(
      self.node.brokerCtx, shard, self.reportedShardHealth(shard)
    )
    # The stored health can be stale, so the relay calculates it again and
    # reports a change. On an edge, the wake of `edgeFilterSubLoop` does it.
    if not self.node.wakuRelay.isNil():
      self.node.wakuRelay.recalculateTopicHealth(shard)
  return ok()

proc unsubscribe*(
    self: SubscriptionManager, shard: PubsubTopic, contentTopic: ContentTopic
): Result[void, string] =
  ## Drops content-topic interest on the shard; unsubscribes the mesh if nothing else wants it.
  var removed = false
  var shardEmpty = false
  self.shards.withValue(shard, entry):
    if contentTopic in entry.contentTopics:
      entry.contentTopics.excl(contentTopic)
      removed = true
      shardEmpty = not entry[].wanted()
  if removed:
    self.edgeFilterWakeup.fire()
    if shardEmpty:
      self.shards.del(shard)
      if not isNil(self.node.wakuRelay):
        discard self.node.doRelayUnsubscribe(shard)
    ContentTopicUnsubscribedEvent.emit(self.node.brokerCtx, shard, contentTopic)
  return ok()

proc hasContentTopic(
    self: SubscriptionManager, shard: PubsubTopic, contentTopic: ContentTopic
): bool =
  self.shards.withValue(shard, entry):
    return contentTopic in entry.contentTopics
  return false

proc topicShards(self: SubscriptionManager, shard: PubsubTopic): seq[PubsubTopic] =
  result = @[shard]
  for listenShard in self.extraListenShards:
    if listenShard != shard:
      result.add(listenShard)

proc subscribe*(self: SubscriptionManager, topic: ContentTopic): Result[void, string] =
  ## Subscribes to a content topic, resolving its shard via autosharding, and
  ## on every extra listen shard. On failure, drops the subscriptions it added.
  let shard = ?self.getShardForContentTopic(topic)
  var added: seq[PubsubTopic]
  for target in self.topicShards(shard):
    let isNew = not self.hasContentTopic(target, topic)
    self.subscribe(target, topic).isOkOr:
      for prev in added:
        discard self.unsubscribe(prev, topic)
      return err(error)
    if isNew:
      added.add(target)
  return ok()

proc unsubscribe*(
    self: SubscriptionManager, topic: ContentTopic
): Result[void, string] =
  ## Unsubscribes from a content topic, resolving its shard via autosharding,
  ## and from every extra listen shard. A failure on one shard does not stop
  ## the others; the first error is returned.
  let shard = ?self.getShardForContentTopic(topic)
  var firstError = Opt.none(string)
  for target in self.topicShards(shard):
    self.unsubscribe(target, topic).isOkOr:
      if firstError.isNone():
        firstError = Opt.some(error)
  if firstError.isSome():
    return err(firstError.get())
  return ok()

proc unsubscribeAll*(
    self: SubscriptionManager, shard: PubsubTopic
): Result[void, string] =
  ## Drops every content topic on the shard, then the direct subscription.
  var snapshot: seq[ContentTopic]
  self.shards.withValue(shard, sub):
    snapshot = toSeq(sub.contentTopics)
  for contentTopic in snapshot:
    ?self.unsubscribe(shard, contentTopic)
  return self.unsubscribeShard(shard)

proc isSubscribed*(
    self: SubscriptionManager, topic: ContentTopic
): Result[bool, string] =
  let shard = ?self.getShardForContentTopic(topic)
  return ok(self.isContentSubscribed(shard, topic))

proc subscribeConfiguredShards*(
    self: SubscriptionManager, clusterId: uint16, shards: openArray[uint16]
): Result[void, string] =
  ## Subscribes the relay to the shards the node is configured for, so that what
  ## the ENR and metadata advertise is what the relay is actually on.
  if self.node.wakuRelay.isNil():
    return ok()

  for shardId in shards:
    let shard = $RelayShard(clusterId: clusterId, shardId: shardId)
    self.subscribeShard(PubsubTopic(shard)).isOkOr:
      return
        err("could not subscribe relay to configured shard: " & shard & ": " & error)

  return ok()

{.pop.}

const EdgeFilterPingTimeout = chronos.seconds(5)
  ## Timeout for a filter ping health check.
const EdgeFilterResubscribeTimeout = chronos.seconds(20)
  ## The longest `edgeFilterHeartbeat` waits for the subscribes that replace
  ## the filter peers that failed its ping.
const MaxStaticFilterPeerTries = 3
  ## The maximum number of failed tries to filter-subscribe a shard through the
  ## configured filter peer, at each tick of `edgeFilterConnectionLoop`.

type
  EdgeFilterSubscribeTask = object
    peer: RemotePeerInfo
    shard: PubsubTopic
    topics: seq[ContentTopic]

  EdgeFilterPingTask = object
    peerId: PeerId
    fut: Future[FilterSubscribeResult].Raising([CancelledError])

proc pruneFailedPeers(
    self: SubscriptionManager, state: var EdgeFilterSubState, now: Moment
) =
  let peerStore = self.node.peerManager.switch.peerStore
  for peerId in toSeq(state.failedPeers.keys):
    if now - state.failedPeers.getOrDefault(peerId) >= self.edgeFilterFailedPeerTtl or
        not peerStore.peerExists(peerId):
      state.failedPeers.del(peerId)

proc updateShardHealth(
    self: SubscriptionManager, shard: PubsubTopic, state: var EdgeFilterSubState
) =
  ## Recompute and emit health for a shard after its peer set changed.
  let newHealth = toTopicHealth(state.peers.len)
  if newHealth != state.currentHealth:
    state.currentHealth = newHealth
    EventShardTopicHealthChange.emit(self.node.brokerCtx, shard, newHealth)

proc removePeer(self: SubscriptionManager, shard: PubsubTopic, peerId: PeerId) =
  ## Remove a peer from edgeFilterSubStates for the given shard,
  ## update health, and wake the sub loop to filter-subscribe a replacement.
  ## Best-effort unsubscribe so the service peer stops pushing to us.
  self.edgeFilterSubStates.withValue(shard, state):
    var idx = -1
    for i, p in state.peers:
      if p.peerId == peerId:
        idx = i
        break
    if idx < 0:
      return

    let peer = state.peers[idx]
    state.peers.del(idx)
    self.updateShardHealth(shard, state[])
    self.edgeFilterWakeup.fire()

    if not self.node.wakuFilterClient.isNil():
      self.shards.withValue(shard, sub):
        let ct = toSeq(sub.contentTopics)
        if ct.len > 0:
          proc doUnsubscribe() {.async: (raises: []).} =
            try:
              (await self.node.wakuFilterClient.unsubscribe(peer, shard, ct)).isOkOr:
                trace "Background filter unsubscribe failed",
                  shard = shard, peerId = shortLog(peer.peerId), error = $error
            except CancelledError:
              discard

          asyncSpawn doUnsubscribe()

type SendChunkedFilterRpcKind = enum
  FilterSubscribe
  FilterUnsubscribe

proc sendChunkedFilterRpc(
    self: SubscriptionManager,
    peer: RemotePeerInfo,
    shard: PubsubTopic,
    topics: seq[ContentTopic],
    kind: SendChunkedFilterRpcKind,
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## Send a chunked filter subscribe or unsubscribe RPC. Returns true on
  ## success. On failure the peer is removed and false is returned. A cancel
  ## passes through.
  var i = 0
  while i < topics.len:
    let chunk =
      topics[i ..< min(i + filter_protocol.MaxContentTopicsPerRequest, topics.len)]
    let res =
      case kind
      of FilterSubscribe:
        await self.node.wakuFilterClient.subscribe(peer, shard, chunk)
      of FilterUnsubscribe:
        await self.node.wakuFilterClient.unsubscribe(peer, shard, chunk)
    if res.isErr():
      debug "Filter RPC chunk failed",
        op = kind, shard = shard, peerId = shortLog(peer.peerId), error = $res.error
      if kind != FilterUnsubscribe or
          res.error.kind != filter_common.FilterSubscribeErrorKind.NOT_FOUND:
        self.edgeFilterSubStates.withValue(shard, state):
          state.failedPeers[peer.peerId] = Moment.now()
      self.removePeer(shard, peer.peerId)
      return false
    i.inc(filter_protocol.MaxContentTopicsPerRequest)
  return true

proc syncFilterDeltas(
    self: SubscriptionManager,
    peer: RemotePeerInfo,
    shard: PubsubTopic,
    added: seq[ContentTopic],
    removed: seq[ContentTopic],
) {.async.} =
  ## Push content topic changes (adds/removes) to an already-tracked peer.
  if added.len > 0:
    if not await self.sendChunkedFilterRpc(peer, shard, added, FilterSubscribe):
      return

  if removed.len > 0:
    discard await self.sendChunkedFilterRpc(peer, shard, removed, FilterUnsubscribe)

proc countStaticFilterPeerFailure(
    self: SubscriptionManager, remotePeerId: PeerId, shard: PubsubTopic
) =
  ## Count a failed try to filter-subscribe `shard` through the configured
  ## filter peer, and wake `edgeFilterSubLoop` to try it again or to select
  ## another peer.

  # A failure after the stop, or for a shard that the edge dropped, needs no
  # count.
  if self.edgeFilterSubLoopFut.isNil() or
      self.shards.getOrDefault(shard).contentTopics.len == 0:
    return

  self.node.peerManager.serviceSlots.withValue(
    filter_common.WakuFilterSubscribeCodec, slot
  ):
    if slot[].peerId != remotePeerId:
      return
    self.edgeFilterSubStates.withValue(shard, state):
      state.staticFilterPeerTries.inc()
      logos_delivery_node_errors.inc(labelValues = ["static_filter_peer_failure"])
      error "Failed to filter-subscribe through the configured filter peer",
        shard = shard,
        peer = remotePeerId,
        attempt = state.staticFilterPeerTries,
        maxAttempts = MaxStaticFilterPeerTries
      self.edgeFilterWakeup.fire()

proc subscribeFilterPeer(
    self: SubscriptionManager,
    peer: RemotePeerInfo,
    shard: PubsubTopic,
    contentTopics: seq[ContentTopic],
) {.async.} =
  ## Filter-subscribe to a service peer for all content topics on a shard and
  ## start tracking it (note that the filter client dials the peer if not connected).
  self.edgeFilterSubStates.withValue(shard, state):
    state.pendingPeers.incl(peer.peerId)

  try:
    if not await self.sendChunkedFilterRpc(peer, shard, contentTopics, FilterSubscribe):
      self.countStaticFilterPeerFailure(peer.peerId, shard)
      return

    self.edgeFilterSubStates.withValue(shard, state):
      state.failedPeers.del(peer.peerId)
      if state.peers.anyIt(it.peerId == peer.peerId):
        trace "subscribeFilterPeer: peer already tracked, skipping duplicate",
          shard = shard, peer = peer.peerId
        return

      state.peers.add(peer)
      self.updateShardHealth(shard, state[])
      trace "subscribeFilterPeer: successfully subscribed to all chunks",
        shard = shard, peer = peer.peerId, totalPeers = state.peers.len
    do:
      trace "subscribeFilterPeer: shard removed while subscribing, discarding result",
        shard = shard, peer = peer.peerId
  finally:
    self.edgeFilterSubStates.withValue(shard, state):
      state.pendingPeers.excl(peer.peerId)

proc pingEdgeFilterPeers(self: SubscriptionManager): Future[bool] {.async.} =
  ## Pings all tracked filter service peers to verify they are still alive at
  ## the application layer. Peers that fail the ping are removed. It also wakes
  ## `edgeFilterSubLoop` when a shard has too few filter peers, and then returns
  ## true.
  if self.node.wakuFilterClient.isNil():
    debug "filter client is nil within edge filter connection loop"
    return false

  var connected = initTable[PeerId, RemotePeerInfo]()
  for state in self.edgeFilterSubStates.values:
    for peer in state.peers:
      if self.node.peerManager.switch.peerStore.isConnected(peer.peerId):
        connected[peer.peerId] = peer

  var alive = initHashSet[PeerId]()
  var droppedSubscription = initHashSet[PeerId]()

  if connected.len > 0:
    var pingTasks: seq[EdgeFilterPingTask]
    for peer in connected.values:
      pingTasks.add(
        EdgeFilterPingTask(
          peerId: peer.peerId,
          fut: self.node.wakuFilterClient.ping(peer, Opt.some(EdgeFilterPingTimeout)),
        )
      )

    try:
      await allFutures(pingTasks.mapIt(it.fut))
    finally:
      await cancelAndWait(pingTasks.mapIt(it.fut))

    for task in pingTasks:
      if task.fut.completed():
        let res = task.fut.read()
        if res.isOk():
          alive.incl(task.peerId)
        elif res.error.kind == filter_common.FilterSubscribeErrorKind.NOT_FOUND:
          # The peer answered and merely no longer holds our subscription;
          # re-subscribe without demoting it behind unconnected peers.
          droppedSubscription.incl(task.peerId)

  var changed = false
  var tooFewPeers = false
  let now = Moment.now()
  for shard, state in self.edgeFilterSubStates.mpairs:
    for peer in state.peers:
      if peer.peerId in connected and peer.peerId notin alive and
          peer.peerId notin droppedSubscription:
        state.failedPeers[peer.peerId] = now
    let oldLen = state.peers.len
    state.peers.keepItIf(it.peerId notin connected or alive.contains(it.peerId))

    # Prune expired failures and peers evicted from the peer store.
    self.pruneFailedPeers(state, now)

    if state.peers.len < oldLen:
      changed = true
      self.updateShardHealth(shard, state)
      trace "Edge Filter health degraded by Ping failure",
        shard = shard, new = state.currentHealth

    # A shard with too few peers gets a new reconciliation, so the edge retries
    # a filter peer that starts later, such as the configured one. Each such
    # tick gives the configured peer its tries again.
    if state.peers.len < HealthyThreshold:
      tooFewPeers = true
      state.staticFilterPeerTries = 0

  if changed or tooFewPeers:
    self.edgeFilterWakeup.fire()
    return true
  return false

proc edgeFilterConnectionLoop(self: SubscriptionManager) {.async.} =
  ## Runs `pingEdgeFilterPeers` at each `edgeFilterLoopInterval`.
  while true:
    await sleepAsync(self.edgeFilterLoopInterval)
    discard await self.pingEdgeFilterPeers()

proc missesShard(
    self: SubscriptionManager, remotePeerId: PeerId, pubsubTopic: PubsubTopic
): bool =
  ## True when the metadata of `remotePeerId` gave its shards and neither they
  ## nor its ENR have `pubsubTopic`. With no metadata yet, the result is false.
  let shardInfo = RelayShard.parse(pubsubTopic).valueOr:
    return false
  let peerStore = self.node.peerManager.switch.peerStore

  if peerStore.getPeer(remotePeerId).shards.len == 0:
    return false

  if peerStore.hasShard(remotePeerId, shardInfo.clusterId, shardInfo.shardId):
    return false

  return true

proc missesFilterProtocol(self: SubscriptionManager, remotePeerId: PeerId): bool =
  ## True when the peer store has the protocols of `remotePeerId` and they do
  ## not have the filter protocol. With no protocols yet, the result is false.
  let protocols = self.node.peerManager.switch.peerStore.getPeer(remotePeerId).protocols

  if protocols.len == 0:
    return false

  if filter_common.WakuFilterSubscribeCodec in protocols:
    return false

  return true

proc staticFilterPeer(
    self: SubscriptionManager,
    shard: PubsubTopic,
    state: var EdgeFilterSubState,
    exclude: HashSet[PeerId],
): Opt[RemotePeerInfo] =
  ## The configured filter peer, when the edge tries it for `shard` now. Until a
  ## connection learns its protocols and shards, `selectPeers` does not return
  ## it. The edge skips it when the peer store shows that it does not serve the
  ## filter protocol or `shard`. The edge tries it at most
  ## `MaxStaticFilterPeerTries` times when the shard first needs peers, and
  ## again at each tick of `edgeFilterConnectionLoop` that finds the shard with
  ## fewer than `HealthyThreshold` peers. So the edge does not dial a peer that
  ## is down, or that is on another cluster, on each wake.
  self.node.peerManager.serviceSlots.withValue(
    filter_common.WakuFilterSubscribeCodec, slot
  ):
    let peer = slot[]
    if peer.peerId in exclude or state.staticFilterPeerTries >= MaxStaticFilterPeerTries:
      return Opt.none(RemotePeerInfo)
    if self.missesFilterProtocol(peer.peerId):
      error "Configured filter peer does not serve the filter protocol, skipping it",
        shard = shard, peer = peer.peerId
      logos_delivery_node_errors.inc(labelValues = ["static_filter_peer_no_filter"])
      state.staticFilterPeerTries = MaxStaticFilterPeerTries
      return Opt.none(RemotePeerInfo)
    if self.missesShard(peer.peerId, shard):
      error "Configured filter peer does not serve the shard, skipping it",
        shard = shard, peer = peer.peerId
      logos_delivery_node_errors.inc(labelValues = ["static_filter_peer_no_shard"])
      state.staticFilterPeerTries = MaxStaticFilterPeerTries
      return Opt.none(RemotePeerInfo)
    return Opt.some(peer)
  return Opt.none(RemotePeerInfo)

proc selectFilterCandidates(
    self: SubscriptionManager,
    shard: PubsubTopic,
    exclude: HashSet[PeerId],
    needed: int,
    staticPeer: Opt[RemotePeerInfo],
): seq[RemotePeerInfo] =
  ## Select filter service peer candidates for a shard.

  # Collect peer IDs already tracked on other shards
  var trackedOnOther = initHashSet[PeerId]()
  for otherShard, otherState in self.edgeFilterSubStates.pairs:
    if otherShard != shard:
      for peer in otherState.peers:
        trackedOnOther.incl(peer.peerId)

  let now = Moment.now()
  var failedOnShard = initHashSet[PeerId]()
  self.edgeFilterSubStates.withValue(shard, state):
    self.pruneFailedPeers(state[], now)
    for peerId in state.failedPeers.keys:
      failedOnShard.incl(peerId)

  # Prefer connected peers, then not-connected peers, keeping peers that failed
  # on this shard as a fallback while preserving PeerManager's random shuffle
  # within each group.
  var candidates = self.node.peerManager.selectPeers(
    filter_common.WakuFilterSubscribeCodec, Opt.some(shard), exclude, failedOnShard
  )

  # Among healthy connected peers, prefer peers already holding a filter
  # subscription on another shard so subscriptions stay consolidated.
  if trackedOnOther.len > 0:
    var preferred, rest: seq[RemotePeerInfo]
    for c in candidates:
      if c.peerId in trackedOnOther and c.peerId notin failedOnShard and
          self.node.peerManager.switch.isConnected(c.peerId):
        preferred.add(c)
      else:
        rest.add(c)
    candidates = preferred & rest

  # The configured filter peer comes first, as in `selectPeer`, and it is one of
  # the 'needed' peers. When it is down, it keeps its place until its tries are
  # done, and then `countStaticFilterPeerFailure` wakes the loop to fill it.
  if staticPeer.isSome():
    candidates.keepItIf(it.peerId != staticPeer.get().peerId)
    candidates.insert(staticPeer.get(), 0)

  # We need to return 'needed' peers only
  if candidates.len > needed:
    candidates.setLen(needed)
  return candidates

proc edgeFilterSubLoop(self: SubscriptionManager) {.async.} =
  ## Reconciles filter subscriptions with the desired state from SubscriptionManager.
  var lastSynced = initTable[PubsubTopic, HashSet[ContentTopic]]()

  while true:
    await self.edgeFilterWakeup.wait()
    await sleepAsync(self.edgeFilterSubLoopDebounce)
    self.edgeFilterWakeup.clear()
    trace "edgeFilterSubLoop: woke up"

    if isNil(self.node.wakuFilterClient):
      trace "edgeFilterSubLoop: wakuFilterClient is nil, skipping"
      continue
    inc self.edgeFilterPassesStarted

    var newSynced = initTable[PubsubTopic, HashSet[ContentTopic]]()
    var allShards: HashSet[PubsubTopic]
    for shard, sub in self.shards.pairs:
      if sub.contentTopics.len > 0:
        newSynced[shard] = sub.contentTopics
        allShards.incl(shard)
    for shard in lastSynced.keys:
      allShards.incl(shard)

    trace "edgeFilterSubLoop: desired state", numShards = newSynced.len

    # Step 1: read state across all shards at once and
    # create a list of peer filter-subscribe tasks and shard tracking to delete.

    var subscribeTasks: seq[EdgeFilterSubscribeTask]
    var shardsToDelete: seq[PubsubTopic]

    for shard in allShards:
      # Compute added/removed deltas via direct iteration; no HashSet copies.
      var addedTopics: seq[ContentTopic]
      var removedTopics: seq[ContentTopic]
      newSynced.withValue(shard, curr):
        lastSynced.withValue(shard, prev):
          for t in curr[]:
            if t notin prev[]:
              addedTopics.add(t)
          for t in prev[]:
            if t notin curr[]:
              removedTopics.add(t)
        do:
          for t in curr[]:
            addedTopics.add(t)
      do:
        lastSynced.withValue(shard, prev):
          for t in prev[]:
            removedTopics.add(t)

      discard self.edgeFilterSubStates.mgetOrPut(
        shard, EdgeFilterSubState(currentHealth: TopicHealth.UNHEALTHY)
      )

      self.edgeFilterSubStates.withValue(shard, state):
        state.peers.keepItIf(
          self.node.peerManager.switch.peerStore.isConnected(it.peerId)
        )
        # The edge can subscribe to a peer, such as the configured filter peer,
        # before its metadata shows that it does not serve the shard.
        # Unsubscribe from it.
        for peer in state.peers.filterIt(self.missesShard(it.peerId, shard)):
          debug "Filter peer does not serve the shard, unsubscribing from it",
            shard = shard, peer = peer.peerId
          self.removePeer(shard, peer.peerId)
        state.pending.keepItIf(not it.finished)

        if addedTopics.len > 0 or removedTopics.len > 0:
          for peer in state.peers:
            asyncSpawn self.syncFilterDeltas(peer, shard, addedTopics, removedTopics)

        if shard notin newSynced:
          shardsToDelete.add(shard)
        else:
          self.updateShardHealth(shard, state[])

          let needed = max(0, HealthyThreshold - state.peers.len - state.pending.len)

          if needed > 0:
            var tracked: HashSet[PeerId]
            for p in state.peers:
              tracked.incl(p.peerId)
            for p in state.pendingPeers:
              tracked.incl(p)
            let staticPeer = self.staticFilterPeer(shard, state[], tracked)
            let candidates =
              self.selectFilterCandidates(shard, tracked, needed, staticPeer)
            let toSubscribe = candidates.len

            trace "edgeFilterSubLoop: shard reconciliation",
              shard = shard,
              num_peers = state.peers.len,
              num_pending = state.pending.len,
              num_needed = needed,
              num_available = candidates.len,
              toSubscribe = toSubscribe

            var subscribeTopics: seq[ContentTopic]
            newSynced.withValue(shard, curr):
              subscribeTopics = toSeq(curr[])

            for i in 0 ..< toSubscribe:
              subscribeTasks.add(
                EdgeFilterSubscribeTask(
                  peer: candidates[i], shard: shard, topics: subscribeTopics
                )
              )

    # Step 2: execute deferred shard tracking deletion and filter-subscribe tasks.

    for shard in shardsToDelete:
      self.edgeFilterSubStates.withValue(shard, state):
        for fut in state.pending:
          if not fut.finished:
            await fut.cancelAndWait()
      # A subscribe during the wait can give the shard a content topic again.
      # Then the shard keeps its state, and the next pass reconciles it.
      if self.shards.getOrDefault(shard).contentTopics.len > 0:
        continue
      self.edgeFilterSubStates.del(shard)

    for task in subscribeTasks:
      let fut = self.subscribeFilterPeer(task.peer, task.shard, task.topics)
      self.edgeFilterSubStates.withValue(task.shard, state):
        state.pending.add(fut)

    lastSynced = newSynced
    inc self.edgeFilterPassesEnded
    self.edgeFilterPassEnd.fire()
    self.edgeFilterPassEnd.clear()

proc startEdgeFilterLoops(self: SubscriptionManager): Result[void, string] =
  ## Start the edge filter orchestration loops.
  ## Caller must ensure this is only called in edge mode (relay nil, filter client present).
  self.peerEventListener = WakuPeerEvent.listen(
    self.node.brokerCtx,
    proc(evt: WakuPeerEvent) {.async: (raises: []), gcsafe.} =
      if evt.kind == WakuPeerEventKind.EventDisconnected:
        # We know a peer is gone, so if it was a service filter peer for this
        # edge node, remove it from the list of service filter peers for each
        # shard it served and re-evaluate shard health for the affected shards.
        for shard, state in self.edgeFilterSubStates.mpairs:
          let oldLen = state.peers.len
          state.peers.keepItIf(it.peerId != evt.peerId)
          if state.peers.len < oldLen:
            self.updateShardHealth(shard, state)
        self.edgeFilterWakeup.fire()
      elif evt.kind in
          {WakuPeerEventKind.EventMetadataUpdated, WakuPeerEventKind.EventIdentified}:
        # identify lists the peer's protocols after the connection event
        self.edgeFilterWakeup.fire(),
  ).valueOr:
    return err("Failed to listen to peer events for edge filter: " & error)

  self.edgeFilterSubLoopFut = self.edgeFilterSubLoop()
  self.edgeFilterConnectionLoopFut = self.edgeFilterConnectionLoop()
  return ok()

proc stopEdgeFilterLoops(self: SubscriptionManager) {.async: (raises: []).} =
  ## Stop the edge filter orchestration loops and clean up pending futures.
  if isNil(self.edgeFilterSubLoopFut):
    # Not started, or `pauseEdgeFilter` stopped them already.
    return

  await self.edgeFilterSubLoopFut.cancelAndWait()
  self.edgeFilterSubLoopFut = nil

  if not isNil(self.edgeFilterConnectionLoopFut):
    await self.edgeFilterConnectionLoopFut.cancelAndWait()
    self.edgeFilterConnectionLoopFut = nil

  for shard, state in self.edgeFilterSubStates:
    for fut in state.pending:
      if not fut.finished:
        await fut.cancelAndWait()

  # A stopped edge has no filter peer, so each shard reports UNHEALTHY, as
  # `WakuRelay.stop` does for the relay. A restart tries the configured filter
  # peer again.
  for shard, state in self.edgeFilterSubStates.mpairs:
    state.peers.setLen(0)
    state.pending.setLen(0)
    state.pendingPeers.clear()
    state.failedPeers.clear()
    state.staticFilterPeerTries = 0
    self.updateShardHealth(shard, state)

  await WakuPeerEvent.dropListener(self.node.brokerCtx, self.peerEventListener)

proc start*(self: SubscriptionManager): Result[void, string] =
  let edgeShardHealthRes = RequestEdgeShardHealth.setProvider(
    self.node.brokerCtx,
    proc(shard: PubsubTopic): Result[RequestEdgeShardHealth, string] =
      self.edgeFilterSubStates.withValue(shard, state):
        return ok(RequestEdgeShardHealth(health: state.currentHealth))
      return ok(RequestEdgeShardHealth(health: TopicHealth.NOT_SUBSCRIBED)),
  )
  self.ownsEdgeShardHealthProvider = edgeShardHealthRes.isOk()
  if edgeShardHealthRes.isErr():
    error "Can't set provider for RequestEdgeShardHealth",
      error = edgeShardHealthRes.error

  let edgeFilterPeerCountRes = RequestEdgeFilterPeerCount.setProvider(
    self.node.brokerCtx,
    proc(): Result[RequestEdgeFilterPeerCount, string] =
      var minPeers = high(int)
      for state in self.edgeFilterSubStates.values:
        minPeers = min(minPeers, state.peers.len)
      if minPeers == high(int):
        minPeers = 0
      return ok(RequestEdgeFilterPeerCount(peerCount: minPeers)),
  )
  self.ownsEdgeFilterPeerCountProvider = edgeFilterPeerCountRes.isOk()
  if edgeFilterPeerCountRes.isErr():
    error "Can't set provider for RequestEdgeFilterPeerCount",
      error = edgeFilterPeerCountRes.error

  # Start Edge workers only when we are in Edge mode (relay not mounted)
  # AND the filter client is mounted (otherwise the loops have nothing
  # to talk to and just spam "filter client is nil" warnings).
  if self.node.wakuRelay.isNil() and not self.node.wakuFilterClient.isNil():
    return self.startEdgeFilterLoops()

  return ok()

proc stop*(self: SubscriptionManager) {.async: (raises: []).} =
  # Stop Edge workers if we started them in `start` (Edge mode + filter client).
  if self.node.wakuRelay.isNil() and not self.node.wakuFilterClient.isNil():
    await self.stopEdgeFilterLoops()

  # Only clear providers we actually registered: another SubscriptionManager
  # sharing this brokerCtx may have won the race, and clearing its provider
  # would leave the broker silently provider-less.
  if self.ownsEdgeShardHealthProvider:
    RequestEdgeShardHealth.clearProvider(self.node.brokerCtx)
    self.ownsEdgeShardHealthProvider = false
  if self.ownsEdgeFilterPeerCountProvider:
    RequestEdgeFilterPeerCount.clearProvider(self.node.brokerCtx)
    self.ownsEdgeFilterPeerCountProvider = false

proc pauseEdgeFilter*(self: SubscriptionManager) {.async: (raises: []).} =
  ## Stops the edge filter loops and forgets the filter peers. The wanted
  ## subscriptions stay, so `resumeEdgeFilter` subscribes them again.
  await self.stopEdgeFilterLoops()

proc holdEdgeFilterPings*(self: SubscriptionManager) {.async: (raises: []).} =
  ## Stops the periodic filter pings only: the filter peers stay subscribed,
  ## and `edgeFilterHeartbeat` pings them at the pace of the host.
  if not isNil(self.edgeFilterConnectionLoopFut):
    await self.edgeFilterConnectionLoopFut.cancelAndWait()
    self.edgeFilterConnectionLoopFut = nil

proc resumeEdgeFilter*(self: SubscriptionManager): Result[void, string] =
  ## Starts the loops that `pauseEdgeFilter` or `holdEdgeFilterPings` stopped.
  ## A no-op while they run.
  if not isNil(self.edgeFilterSubLoopFut):
    if isNil(self.edgeFilterConnectionLoopFut):
      self.edgeFilterConnectionLoopFut = self.edgeFilterConnectionLoop()
    return ok()

  self.startEdgeFilterLoops().isOkOr:
    return err("could not start the edge filter loops: " & error)

  # The new loop waits for a wake-up before it subscribes the wanted topics.
  self.edgeFilterWakeup.fire()
  return ok()

proc waitEdgeFilterResubscribe(
    self: SubscriptionManager
) {.async: (raises: [CancelledError]).} =
  ## Waits for the next pass of `edgeFilterSubLoop` to read the state, then for
  ## the subscribes it started.
  let pass = self.edgeFilterPassesStarted + 1
  while self.edgeFilterPassesEnded < pass:
    await self.edgeFilterPassEnd.wait()

  var subscribes: seq[Future[void]]
  for state in self.edgeFilterSubStates.values:
    subscribes.add(state.pending)
  await allFutures(subscribes)

proc edgeFilterHeartbeat*(
    self: SubscriptionManager
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Pings the filter peers now. When a peer fails, or a shard has too few
  ## peers, it ends once the new peers are subscribed, so that the host can let
  ## the device sleep.
  if isNil(self.edgeFilterSubLoopFut):
    return err("could not ping the filter peers: the edge filter loops are stopped")

  let wokeSubLoop =
    try:
      await self.pingEdgeFilterPeers()
    except CancelledError as exc:
      raise exc
    except CatchableError as exc:
      return err("could not ping the filter peers: " & exc.msg)
  if not wokeSubLoop:
    return ok()

  if not await self.waitEdgeFilterResubscribe().withTimeout(
    EdgeFilterResubscribeTimeout
  ):
    return err(
      "could not resubscribe the filter peers within: " & $EdgeFilterResubscribeTimeout
    )
  return ok()
