{.used.}

import std/[importutils, sequtils, net, sets, tables], results
import chronos, metrics, testutils/unittests, stew/byteutils
import
  libp2p/[
    connmanager,
    peerid,
    peerinfo,
    peerstore,
    multiaddress,
    crypto/crypto,
    muxers/muxer,
    stream/connection,
    stream/lpstream,
    transports/quictransport,
  ]
import brokers/broker_context
import ../testlib/[wakucore, wakunode, wakunodeconf, testasync, short_intervals]
import logos_delivery/messaging/messaging_client
import logos_delivery/messaging/messaging_metrics

import
  logos_delivery,
  logos_delivery/waku/[
    waku_node,
    waku_core,
    waku_relay/protocol,
    node/waku_node/filter,
    node/delivery_dialer,
    node/peer_manager,
    node/subscription_manager {.all.},
    node/edge_filter_sub_state,
    node/node_telemetry,
    node/health_monitor/connection_status,
    node/health_monitor/node_health_monitor,
    node/health_monitor/online_monitor,
    waku_filter_v2/common,
    waku_filter_v2/protocol,
    waku_filter_v2/rpc,
    waku_filter_v2/rpc_codec,
    waku_filter_v2/subscriptions,
    waku_lightpush/common,
    api/events/peer_events,
  ]
import apps/logos_delivery_node/node_app_conf
import logos_delivery/api/conf/modes

const TestTimeout = chronos.seconds(10)
const NegativeTestTimeout = chronos.seconds(2)
const EdgeWaitTimeout = chronos.seconds(60)

type ReceiveEventListenerManager = ref object
  brokerCtx: BrokerContext
  receivedListener: MessageReceivedEventListener
  receivedEvent: AsyncEvent
  receivedMessages: seq[WakuMessage]
  receivedSources: seq[MessageSource] ## one per `receivedMessages` entry
  targetCount: int

proc newReceiveEventListenerManager(
    brokerCtx: BrokerContext, expectedCount: int = 1
): ReceiveEventListenerManager =
  let manager = ReceiveEventListenerManager(
    brokerCtx: brokerCtx, receivedMessages: @[], targetCount: expectedCount
  )
  manager.receivedEvent = newAsyncEvent()

  manager.receivedListener = MessageReceivedEvent
    .listen(
      brokerCtx,
      proc(event: MessageReceivedEvent) {.async: (raises: []).} =
        manager.receivedMessages.add(event.message)
        manager.receivedSources.add(event.source)

        if manager.receivedMessages.len >= manager.targetCount:
          manager.receivedEvent.fire()
      ,
    )
    .expect("Failed to listen to MessageReceivedEvent")

  return manager

proc teardown(manager: ReceiveEventListenerManager) {.async.} =
  await MessageReceivedEvent.dropListener(manager.brokerCtx, manager.receivedListener)

proc waitForEvents(
    manager: ReceiveEventListenerManager, timeout: Duration
): Future[bool] {.async.} =
  return await manager.receivedEvent.wait().withTimeout(timeout)

type TestNetwork = ref object
  publisher: WakuNode # Relay node that publishes messages in tests.
  meshBuddy: WakuNode # Extra relay peer for publisher's mesh (Edge tests only).
  subscriber: LogosDelivery
    # The receiver node in tests. Edge node in edge tests, Core node in relay tests.
  publisherPeerInfo: RemotePeerInfo

proc setupSubscriberNode(conf: NodeAppConf): Future[LogosDelivery] {.async.} =
  var node: LogosDelivery
  lockNewGlobalBrokerContext:
    node = (await LogosDelivery.new(conf)).expect("Failed to create subscriber node")
    node.shortenIntervals()
    (await node.start()).expect("Failed to start subscriber node")
  return node

proc setupNetwork(
    numShards: uint16 = 1, mode: modes.LogosDeliveryMode = modes.LogosDeliveryMode.Core
): Future[TestNetwork] {.async.} =
  var net = TestNetwork()

  lockNewGlobalBrokerContext:
    net.publisher = newTestWakuNode(generateSecp256k1Key())
    net.publisher.mountMetadata(TestClusterId, toSeq(0'u16 ..< numShards)).expect(
      "Failed to mount metadata"
    )
    (await net.publisher.mountRelay()).expect("Failed to mount relay")
    if mode == modes.LogosDeliveryMode.Edge:
      await net.publisher.mountFilter()
    await net.publisher.mountLibp2pPing()
    await net.publisher.start()

  net.publisherPeerInfo = net.publisher.peerInfo.toRemotePeerInfo()

  proc dummyHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
    discard

  var shards: seq[PubsubTopic]
  for i in 0 ..< numShards.int:
    shards.add(PubsubTopic("/waku/2/rs/3/" & $i))

  for shard in shards:
    net.publisher.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
      "Failed to sub publisher"
    )

  if mode == modes.LogosDeliveryMode.Edge:
    lockNewGlobalBrokerContext:
      net.meshBuddy = newTestWakuNode(generateSecp256k1Key())
      net.meshBuddy.mountMetadata(TestClusterId, toSeq(0'u16 ..< numShards)).expect(
        "Failed to mount metadata on meshBuddy"
      )
      (await net.meshBuddy.mountRelay()).expect("Failed to mount relay on meshBuddy")
      await net.meshBuddy.start()

    for shard in shards:
      net.meshBuddy.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
        "Failed to sub meshBuddy"
      )

    await net.meshBuddy.connectToNodes(@[net.publisherPeerInfo])

  net.subscriber = await setupSubscriberNode(defaultTestNodeConf(mode, numShards))

  await net.subscriber.waku.node.connectToNodes(@[net.publisherPeerInfo])

  return net

proc teardown(net: TestNetwork) {.async.} =
  if not isNil(net.subscriber):
    (await net.subscriber.stop()).expect("Failed to stop subscriber node")
    net.subscriber = nil

  if not isNil(net.meshBuddy):
    await net.meshBuddy.stop()
    net.meshBuddy = nil

  if not isNil(net.publisher):
    await net.publisher.stop()
    net.publisher = nil

proc getRelayShard(node: WakuNode, contentTopic: ContentTopic): PubsubTopic =
  let autoSharding = node.wakuAutoSharding.get()
  let shardObj = autoSharding.getShard(contentTopic).expect("Failed to get shard")
  return PubsubTopic($shardObj)

proc waitForMesh(node: WakuNode, shard: PubsubTopic) {.async.} =
  let deadline = Moment.now() + EdgeWaitTimeout
  while Moment.now() < deadline:
    if node.wakuRelay.getNumPeersInMesh(shard).valueOr(0) > 0:
      return
    await sleepAsync(100.milliseconds)
  raise newException(ValueError, "GossipSub Mesh failed to stabilize on " & shard)

proc waitForEdgeSubs(w: LogosDelivery, shard: PubsubTopic) {.async.} =
  let deadline = Moment.now() + EdgeWaitTimeout
  while Moment.now() < deadline:
    if w.waku.node.subscriptionManager.edgeFilterPeerCount(shard) > 0:
      return
    await sleepAsync(100.milliseconds)
  raise newException(ValueError, "Edge filter subscription failed on " & shard)

proc edgePeersReached(
    w: LogosDelivery, shard: PubsubTopic, n: int
): Future[bool] {.async.} =
  let deadline = Moment.now() + EdgeWaitTimeout
  while Moment.now() < deadline:
    if w.waku.node.subscriptionManager.edgeFilterPeerCount(shard) >= n:
      return true
    await sleepAsync(100.milliseconds)
  return false

proc edgePeersDroppedBelow(
    w: LogosDelivery, shard: PubsubTopic, n: int
): Future[bool] {.async.} =
  let deadline = Moment.now() + EdgeWaitTimeout
  while Moment.now() < deadline:
    if w.waku.node.subscriptionManager.edgeFilterPeerCount(shard) < n:
      return true
    await sleepAsync(100.milliseconds)
  return false

proc publishToMesh(
    net: TestNetwork, contentTopic: ContentTopic, payload: seq[byte]
): Future[Result[int, string]] {.async.} =
  # Publishes a message from "publisher" via relay into the gossipsub mesh.
  let shard = net.subscriber.waku.node.getRelayShard(contentTopic)
  await waitForMesh(net.publisher, shard)
  let msg = WakuMessage(
    payload: payload, contentTopic: contentTopic, version: 0, timestamp: now()
  )
  return await net.publisher.publish(Opt.some(shard), msg)

proc publishToMeshAfterEdgeReady(
    net: TestNetwork, contentTopic: ContentTopic, payload: seq[byte]
): Future[Result[int, string]] {.async.} =
  # First, ensure "subscriber" node (an edge node) is subscribed and ready to receive.
  # Afterwards, "publisher" (relay node) sends the message in the gossipsub network.
  let shard = net.subscriber.waku.node.getRelayShard(contentTopic)
  await waitForEdgeSubs(net.subscriber, shard)
  return await net.publishToMesh(contentTopic, payload)

proc serveShard(node: WakuNode, shard: PubsubTopic) =
  proc dummyHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
    discard

  node.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
    "Failed to sub filterNode"
  )

proc newFilterServiceNode(
    shard: PubsubTopic, clusterId = TestClusterId, bindPort = Port(0), start = true
): Future[WakuNode] {.async.} =
  ## A relay node that serves filter on `shard`. With `start` false, the caller
  ## starts it and subscribes it to `shard` with `serveShard`. A node with a
  ## `bindPort` has no QUIC, because only the TCP port is known to be free.
  let shardId = RelayShard.parse(shard).get().shardId
  var filterNode: WakuNode
  lockNewGlobalBrokerContext:
    filterNode = newTestWakuNode(
      generateSecp256k1Key(),
      parseIpAddress("127.0.0.1"),
      bindPort,
      quicEnabled = bindPort == Port(0),
    )
    filterNode.mountMetadata(clusterId, @[shardId]).expect(
      "Failed to mount metadata on filterNode"
    )
    (await filterNode.mountRelay()).expect("Failed to mount relay on filterNode")
    await filterNode.mountFilter()
    await filterNode.mountLibp2pPing()
    if start:
      await filterNode.start()
  if start:
    filterNode.serveShard(shard)
  return filterNode

proc multiaddrOf(node: WakuNode): string =
  let info = node.peerInfo.toRemotePeerInfo()
  return $info.addrs[0] & "/p2p/" & $info.peerId

proc checkEdgeSubscribesThroughFilternode(protocolsKnown: bool) {.async.} =
  ## An edge configured with only a filternode subscribes through it. With
  ## `protocolsKnown`, the peer store has the protocols of the filter node and
  ## no shards, as after peer persistence loads it from an earlier run.
  let shard = PubsubTopic("/waku/2/rs/3/0")

  let filterNode = await newFilterServiceNode(shard)
  defer:
    await filterNode.stop()

  let filterPeerInfo = filterNode.peerInfo.toRemotePeerInfo()
  let filterAddr = filterNode.multiaddrOf()

  var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Edge)
  conf.kernel.filternode = filterAddr
  let subscriber = await setupSubscriberNode(conf)
  defer:
    (await subscriber.stop()).expect("Failed to stop subscriber")

  let peerStore = subscriber.waku.node.peerManager.switch.peerStore
  if protocolsKnown:
    peerStore[ProtoBook][filterPeerInfo.peerId] = @[WakuFilterSubscribeCodec]
  check:
    subscriber.waku.node.peerManager.serviceSlots.getOrDefault(
      WakuFilterSubscribeCodec, RemotePeerInfo()
    ).peerId == filterPeerInfo.peerId
    peerStore.connectedness(filterPeerInfo.peerId) == NotConnected

  let testTopic = ContentTopic("/waku/2/filternode/proto")
  (await subscriber.messagingClient.subscribe(testTopic)).expect("Failed to subscribe")

  check subscriber.waku.node.getRelayShard(testTopic) == shard
  let edgePeerId = subscriber.waku.node.peerInfo.peerId
  checkUntilTimeout:
    edgePeerId in
      filterNode.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)
    subscriber.waku.node.subscriptionManager.edgeFilterPeerCount(shard) == 1
    peerStore.connectedness(filterPeerInfo.peerId) == Connected

suite "Messaging API, SubscriptionManager":
  asyncTest "Subscription API, relay node auto subscribe and receive message":
    let net = await setupNetwork(1)
    defer:
      await net.teardown()

    let testTopic = ContentTopic("/waku/2/test-content/proto")
    (await net.subscriber.messagingClient.subscribe(testTopic)).expect(
      "subscriberNode failed to subscribe"
    )

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    defer:
      await eventManager.teardown()

    let live = $MessageSource.Live
    let countBefore = logos_delivery_recv_messages.value([live])
    let bytesBefore = logos_delivery_recv_message_bytes.value([live])
    let payload = "Hello, world!".toBytes()
    discard (await net.publishToMesh(testTopic, payload)).expect("Publish failed")

    require await eventManager.waitForEvents(TestTimeout)
    require eventManager.receivedMessages.len == 1
    check eventManager.receivedMessages[0].contentTopic == testTopic
    check eventManager.receivedSources[0] == MessageSource.Live
    check logos_delivery_recv_messages.value([live]) == countBefore + 1
    check logos_delivery_recv_message_bytes.value([live]) ==
      bytesBefore + float64(payload.len)

  asyncTest "Subscription API, relay node ignores unsubscribed content topics on same shard":
    let net = await setupNetwork(1)
    defer:
      await net.teardown()

    let subbedTopic = ContentTopic("/waku/2/subbed-topic/proto")
    let ignoredTopic = ContentTopic("/waku/2/ignored-topic/proto")
    (await net.subscriber.messagingClient.subscribe(subbedTopic)).expect(
      "failed to subscribe"
    )

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    defer:
      await eventManager.teardown()

    discard (await net.publishToMesh(ignoredTopic, "Ghost Msg".toBytes())).expect(
      "Publish failed"
    )

    check not await eventManager.waitForEvents(NegativeTestTimeout)
    check eventManager.receivedMessages.len == 0

  asyncTest "Subscription API, relay node unsubscribe stops message receipt":
    let net = await setupNetwork(1)
    defer:
      await net.teardown()

    let testTopic = ContentTopic("/waku/2/unsub-test/proto")

    (await net.subscriber.messagingClient.subscribe(testTopic)).expect(
      "failed to subscribe"
    )
    net.subscriber.messagingClient.unsubscribe(testTopic).expect(
      "failed to unsubscribe"
    )

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    defer:
      await eventManager.teardown()

    discard (await net.publishToMesh(testTopic, "Should be dropped".toBytes())).expect(
      "Publish failed"
    )

    check not await eventManager.waitForEvents(NegativeTestTimeout)
    check eventManager.receivedMessages.len == 0

  asyncTest "Subscription API, overlapping topics on same shard maintain correct isolation":
    let net = await setupNetwork(1)
    defer:
      await net.teardown()

    let topicA = ContentTopic("/waku/2/topic-a/proto")
    let topicB = ContentTopic("/waku/2/topic-b/proto")
    (await net.subscriber.messagingClient.subscribe(topicA)).expect("failed to sub A")
    (await net.subscriber.messagingClient.subscribe(topicB)).expect("failed to sub B")

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    defer:
      await eventManager.teardown()

    net.subscriber.messagingClient.unsubscribe(topicA).expect("failed to unsub A")

    discard (await net.publishToMesh(topicA, "Dropped Message".toBytes())).expect(
      "Publish A failed"
    )
    discard
      (await net.publishToMesh(topicB, "Kept Msg".toBytes())).expect("Publish B failed")

    require await eventManager.waitForEvents(TestTimeout)
    require eventManager.receivedMessages.len == 1
    check eventManager.receivedMessages[0].contentTopic == topicB

  asyncTest "Subscription API, redundant subs tolerated and subs are removed":
    let net = await setupNetwork(1)
    defer:
      await net.teardown()

    let glitchTopic = ContentTopic("/waku/2/glitch/proto")

    (await net.subscriber.messagingClient.subscribe(glitchTopic)).expect(
      "failed to sub"
    )
    (await net.subscriber.messagingClient.subscribe(glitchTopic)).expect(
      "failed to double sub"
    )
    net.subscriber.messagingClient.unsubscribe(glitchTopic).expect("failed to unsub")

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    defer:
      await eventManager.teardown()

    discard (await net.publishToMesh(glitchTopic, "Ghost Msg".toBytes())).expect(
      "Publish failed"
    )

    check not await eventManager.waitForEvents(NegativeTestTimeout)
    check eventManager.receivedMessages.len == 0

  asyncTest "Subscription API, resubscribe to an unsubscribed topic":
    let net = await setupNetwork(1)
    defer:
      await net.teardown()

    let testTopic = ContentTopic("/waku/2/resub-test/proto")

    # Subscribe
    (await net.subscriber.messagingClient.subscribe(testTopic)).expect(
      "Initial sub failed"
    )

    var eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    discard
      (await net.publishToMesh(testTopic, "Msg 1".toBytes())).expect("Pub 1 failed")

    require await eventManager.waitForEvents(TestTimeout)
    await eventManager.teardown()

    # Unsubscribe and verify teardown
    net.subscriber.messagingClient.unsubscribe(testTopic).expect("Unsub failed")
    eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)

    discard
      (await net.publishToMesh(testTopic, "Ghost".toBytes())).expect("Ghost pub failed")

    check not await eventManager.waitForEvents(NegativeTestTimeout)
    await eventManager.teardown()

    # Resubscribe
    (await net.subscriber.messagingClient.subscribe(testTopic)).expect("Resub failed")
    eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)

    discard
      (await net.publishToMesh(testTopic, "Msg 2".toBytes())).expect("Pub 2 failed")

    require await eventManager.waitForEvents(TestTimeout)
    check eventManager.receivedMessages[0].payload == "Msg 2".toBytes()

  asyncTest "Subscription API, two content topics in different shards":
    let net = await setupNetwork(8)
    defer:
      await net.teardown()

    var topicA = ContentTopic("/appA/2/shard-test-a/proto")
    var topicB = ContentTopic("/appB/2/shard-test-b/proto")

    # generate two content topics that land in two different shards
    var i = 0
    while net.subscriber.waku.node.getRelayShard(topicA) ==
        net.subscriber.waku.node.getRelayShard(topicB):
      topicB = ContentTopic("/appB" & $i & "/2/shard-test-b/proto")
      inc i

    (await net.subscriber.messagingClient.subscribe(topicA)).expect("failed to sub A")
    (await net.subscriber.messagingClient.subscribe(topicB)).expect("failed to sub B")

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 2)
    defer:
      await eventManager.teardown()

    discard (await net.publishToMesh(topicA, "Msg on Shard A".toBytes())).expect(
      "Publish A failed"
    )
    discard (await net.publishToMesh(topicB, "Msg on Shard B".toBytes())).expect(
      "Publish B failed"
    )

    require await eventManager.waitForEvents(TestTimeout)
    require eventManager.receivedMessages.len == 2

  asyncTest "Subscription API, many content topics in many shards":
    let net = await setupNetwork(8)
    defer:
      await net.teardown()

    var allTopics: seq[ContentTopic]
    for i in 0 ..< 100:
      allTopics.add(ContentTopic("/stress-app-" & $i & "/2/state-test/proto"))

    var activeSubs: seq[ContentTopic]

    proc verifyNetworkState(expected: seq[ContentTopic]) {.async.} =
      let eventManager =
        newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, expected.len)

      for topic in allTopics:
        discard (await net.publishToMesh(topic, "Stress Payload".toBytes())).expect(
          "publish failed"
        )

      require await eventManager.waitForEvents(TestTimeout)

      # here we just give a chance for any messages that we don't expect to arrive
      await sleepAsync(1.seconds)
      await eventManager.teardown()

      # weak check (but catches most bugs)
      require eventManager.receivedMessages.len == expected.len

      # strict expected receipt test
      var receivedTopics = initHashSet[ContentTopic]()
      for msg in eventManager.receivedMessages:
        receivedTopics.incl(msg.contentTopic)
      var expectedTopics = initHashSet[ContentTopic]()
      for t in expected:
        expectedTopics.incl(t)

      check receivedTopics == expectedTopics

    # subscribe to all content topics we generated
    for t in allTopics:
      (await net.subscriber.messagingClient.subscribe(t)).expect("sub failed")
      activeSubs.add(t)

    await verifyNetworkState(activeSubs)

    # unsubscribe from some content topics
    for i in 0 ..< 50:
      let t = allTopics[i]
      net.subscriber.messagingClient.unsubscribe(t).expect("unsub failed")

      let idx = activeSubs.find(t)
      if idx >= 0:
        activeSubs.del(idx)

    await verifyNetworkState(activeSubs)

    # re-subscribe to some content topics
    for i in 0 ..< 25:
      let t = allTopics[i]
      (await net.subscriber.messagingClient.subscribe(t)).expect("resub failed")
      activeSubs.add(t)

    await verifyNetworkState(activeSubs)

  asyncTest "Subscription API, relay node configured with one shard is subscribed to that shard only":
    var conf = defaultTestNodeConf(numShards = 8)
    conf.kernel.shards = @[1'u16]
    let node = await setupSubscriberNode(conf)
    defer:
      (await node.stop()).expect("Failed to stop node")

    check:
      node.waku.node.wakuRelay.subscribedTopics().toHashSet() ==
        [$RelayShard(clusterId: TestClusterId, shardId: 1)].toHashSet()

  asyncTest "Subscription API, edge node subscribe and receive message":
    let net = await setupNetwork(1, modes.LogosDeliveryMode.Edge)
    defer:
      await net.teardown()

    let testTopic = ContentTopic("/waku/2/test-content/proto")
    (await net.subscriber.messagingClient.subscribe(testTopic)).expect(
      "failed to subscribe"
    )

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    defer:
      await eventManager.teardown()

    discard (await net.publishToMeshAfterEdgeReady(testTopic, "Hello, edge!".toBytes())).expect(
      "Publish failed"
    )

    require await eventManager.waitForEvents(TestTimeout)
    require eventManager.receivedMessages.len == 1
    check eventManager.receivedMessages[0].contentTopic == testTopic
    check eventManager.receivedSources[0] == MessageSource.Live

  asyncTest "Subscription API, edge node ignores unsubscribed content topics":
    let net = await setupNetwork(1, modes.LogosDeliveryMode.Edge)
    defer:
      await net.teardown()

    let subbedTopic = ContentTopic("/waku/2/subbed-topic/proto")
    let ignoredTopic = ContentTopic("/waku/2/ignored-topic/proto")
    (await net.subscriber.messagingClient.subscribe(subbedTopic)).expect(
      "failed to subscribe"
    )

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    defer:
      await eventManager.teardown()

    discard (await net.publishToMesh(ignoredTopic, "Ghost Msg".toBytes())).expect(
      "Publish failed"
    )

    check not await eventManager.waitForEvents(NegativeTestTimeout)
    check eventManager.receivedMessages.len == 0

  asyncTest "Subscription API, edge node unsubscribe stops message receipt":
    let net = await setupNetwork(1, modes.LogosDeliveryMode.Edge)
    defer:
      await net.teardown()

    let testTopic = ContentTopic("/waku/2/unsub-test/proto")

    (await net.subscriber.messagingClient.subscribe(testTopic)).expect(
      "failed to subscribe"
    )
    net.subscriber.messagingClient.unsubscribe(testTopic).expect(
      "failed to unsubscribe"
    )

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    defer:
      await eventManager.teardown()

    discard (await net.publishToMesh(testTopic, "Should be dropped".toBytes())).expect(
      "Publish failed"
    )

    check not await eventManager.waitForEvents(NegativeTestTimeout)
    check eventManager.receivedMessages.len == 0

  asyncTest "Subscription API, edge node overlapping topics isolation":
    let net = await setupNetwork(1, modes.LogosDeliveryMode.Edge)
    defer:
      await net.teardown()

    let topicA = ContentTopic("/waku/2/topic-a/proto")
    let topicB = ContentTopic("/waku/2/topic-b/proto")
    (await net.subscriber.messagingClient.subscribe(topicA)).expect("failed to sub A")
    (await net.subscriber.messagingClient.subscribe(topicB)).expect("failed to sub B")

    let shard = net.subscriber.waku.node.getRelayShard(topicA)
    await waitForEdgeSubs(net.subscriber, shard)

    let eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    defer:
      await eventManager.teardown()

    net.subscriber.messagingClient.unsubscribe(topicA).expect("failed to unsub A")

    discard (await net.publishToMesh(topicA, "Dropped Message".toBytes())).expect(
      "Publish A failed"
    )
    discard
      (await net.publishToMesh(topicB, "Kept Msg".toBytes())).expect("Publish B failed")

    require await eventManager.waitForEvents(TestTimeout)
    require eventManager.receivedMessages.len == 1
    check eventManager.receivedMessages[0].contentTopic == topicB

  asyncTest "Subscription API, edge node resubscribe after unsubscribe":
    let net = await setupNetwork(1, modes.LogosDeliveryMode.Edge)
    defer:
      await net.teardown()

    let testTopic = ContentTopic("/waku/2/resub-test/proto")

    (await net.subscriber.messagingClient.subscribe(testTopic)).expect(
      "Initial sub failed"
    )

    var eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
    discard (await net.publishToMeshAfterEdgeReady(testTopic, "Msg 1".toBytes())).expect(
      "Pub 1 failed"
    )

    require await eventManager.waitForEvents(TestTimeout)
    await eventManager.teardown()

    net.subscriber.messagingClient.unsubscribe(testTopic).expect("Unsub failed")
    eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)

    discard
      (await net.publishToMesh(testTopic, "Ghost".toBytes())).expect("Ghost pub failed")

    check not await eventManager.waitForEvents(NegativeTestTimeout)
    await eventManager.teardown()

    (await net.subscriber.messagingClient.subscribe(testTopic)).expect("Resub failed")
    eventManager = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)

    discard (await net.publishToMeshAfterEdgeReady(testTopic, "Msg 2".toBytes())).expect(
      "Pub 2 failed"
    )

    require await eventManager.waitForEvents(TestTimeout)
    check eventManager.receivedMessages[0].payload == "Msg 2".toBytes()

  asyncTest "Subscription API, edge node failover after service peer dies":
    # NOTE: This test is a bit more verbose because it defines a custom topology.
    #       It doesn't use the shared TestNetwork helper.
    #       This mounts two service peers for the edge node then fails one.
    let numShards: uint16 = 1
    let shards = @[PubsubTopic("/waku/2/rs/3/0")]

    proc dummyHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
      discard

    var publisher: WakuNode
    lockNewGlobalBrokerContext:
      publisher = newTestWakuNode(generateSecp256k1Key())
      publisher.mountMetadata(TestClusterId, toSeq(0'u16 ..< numShards)).expect(
        "Failed to mount metadata on publisher"
      )
      (await publisher.mountRelay()).expect("Failed to mount relay on publisher")
      await publisher.mountFilter()
      await publisher.mountLibp2pPing()
      await publisher.start()

    for shard in shards:
      publisher.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
        "Failed to sub publisher"
      )

    let publisherPeerInfo = publisher.peerInfo.toRemotePeerInfo()

    var meshBuddy: WakuNode
    lockNewGlobalBrokerContext:
      meshBuddy = newTestWakuNode(generateSecp256k1Key())
      meshBuddy.mountMetadata(TestClusterId, toSeq(0'u16 ..< numShards)).expect(
        "Failed to mount metadata on meshBuddy"
      )
      (await meshBuddy.mountRelay()).expect("Failed to mount relay on meshBuddy")
      await meshBuddy.mountFilter()
      await meshBuddy.mountLibp2pPing()
      await meshBuddy.start()

    for shard in shards:
      meshBuddy.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
        "Failed to sub meshBuddy"
      )

    let meshBuddyPeerInfo = meshBuddy.peerInfo.toRemotePeerInfo()

    await meshBuddy.connectToNodes(@[publisherPeerInfo])

    let conf = defaultTestWakuNodeConf(modes.LogosDeliveryMode.Edge, numShards)
    var subscriber: LogosDelivery
    # The shipped debounce keeps the drop below two peers long enough to observe.
    lockNewGlobalBrokerContext:
      subscriber = (await LogosDelivery.new(testNodeConf(conf))).expect(
        "Failed to create edge subscriber"
      )
      (await subscriber.start()).expect("Failed to start edge subscriber")

    # Connect edge subscriber to both filter servers so selectPeers finds both
    await subscriber.waku.node.connectToNodes(@[publisherPeerInfo, meshBuddyPeerInfo])

    let testTopic = ContentTopic("/waku/2/failover-test/proto")
    let shard = subscriber.waku.node.getRelayShard(testTopic)

    (await subscriber.messagingClient.subscribe(testTopic)).expect(
      "Failed to subscribe"
    )

    # Wait for dialing both filter servers (HealthyThreshold = 2)
    check await edgePeersReached(subscriber, shard, 2)

    # Verify message delivery with both servers alive
    await waitForMesh(publisher, shard)

    var eventManager = newReceiveEventListenerManager(subscriber.waku.brokerCtx, 1)
    let msg1 = WakuMessage(
      payload: "Before failover".toBytes(),
      contentTopic: testTopic,
      version: 0,
      timestamp: now(),
    )
    discard (await publisher.publish(Opt.some(shard), msg1)).expect("Publish 1 failed")

    require await eventManager.waitForEvents(TestTimeout)
    check eventManager.receivedMessages[0].payload == "Before failover".toBytes()
    await eventManager.teardown()

    # Disconnect meshBuddy from edge (keeps relay mesh alive for publishing)
    await subscriber.waku.node.disconnectNode(meshBuddyPeerInfo)

    # Wait for the dead peer to be pruned
    check await edgePeersDroppedBelow(subscriber, shard, 2)
    check subscriber.waku.node.subscriptionManager.edgeFilterPeerCount(shard) >= 1

    # Verify messages still arrive through the surviving filter server (publisher)
    eventManager = newReceiveEventListenerManager(subscriber.waku.brokerCtx, 1)
    let msg2 = WakuMessage(
      payload: "After failover".toBytes(),
      contentTopic: testTopic,
      version: 0,
      timestamp: now(),
    )
    discard (await publisher.publish(Opt.some(shard), msg2)).expect("Publish 2 failed")

    require await eventManager.waitForEvents(TestTimeout)
    check eventManager.receivedMessages[0].payload == "After failover".toBytes()
    await eventManager.teardown()

    (await subscriber.stop()).expect("Failed to stop subscriber")
    await meshBuddy.stop()
    await publisher.stop()

  asyncTest "Subscription API, edge node dials replacement after peer eviction":
    # 3 service peers: publisher, meshBuddy, sparePeer. Edge subscribes and
    # confirms 2 (HealthyThreshold). After one is disconnected, the sub loop
    # should detect the loss and dial the spare to recover back to threshold.
    let numShards: uint16 = 1
    let shards = @[PubsubTopic("/waku/2/rs/3/0")]

    proc dummyHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
      discard

    var publisher: WakuNode
    lockNewGlobalBrokerContext:
      publisher = newTestWakuNode(generateSecp256k1Key())
      publisher.mountMetadata(TestClusterId, toSeq(0'u16 ..< numShards)).expect(
        "Failed to mount metadata on publisher"
      )
      (await publisher.mountRelay()).expect("Failed to mount relay on publisher")
      await publisher.mountFilter()
      await publisher.mountLibp2pPing()
      await publisher.start()

    for shard in shards:
      publisher.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
        "Failed to sub publisher"
      )

    let publisherPeerInfo = publisher.peerInfo.toRemotePeerInfo()

    var meshBuddy: WakuNode
    lockNewGlobalBrokerContext:
      meshBuddy = newTestWakuNode(generateSecp256k1Key())
      meshBuddy.mountMetadata(TestClusterId, toSeq(0'u16 ..< numShards)).expect(
        "Failed to mount metadata on meshBuddy"
      )
      (await meshBuddy.mountRelay()).expect("Failed to mount relay on meshBuddy")
      await meshBuddy.mountFilter()
      await meshBuddy.mountLibp2pPing()
      await meshBuddy.start()

    for shard in shards:
      meshBuddy.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
        "Failed to sub meshBuddy"
      )

    let meshBuddyPeerInfo = meshBuddy.peerInfo.toRemotePeerInfo()

    var sparePeer: WakuNode
    lockNewGlobalBrokerContext:
      sparePeer = newTestWakuNode(generateSecp256k1Key())
      sparePeer.mountMetadata(TestClusterId, toSeq(0'u16 ..< numShards)).expect(
        "Failed to mount metadata on sparePeer"
      )
      (await sparePeer.mountRelay()).expect("Failed to mount relay on sparePeer")
      await sparePeer.mountFilter()
      await sparePeer.mountLibp2pPing()
      await sparePeer.start()

    for shard in shards:
      sparePeer.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
        "Failed to sub sparePeer"
      )

    let sparePeerInfo = sparePeer.peerInfo.toRemotePeerInfo()

    await meshBuddy.connectToNodes(@[publisherPeerInfo])
    await sparePeer.connectToNodes(@[publisherPeerInfo])

    let conf = defaultTestWakuNodeConf(modes.LogosDeliveryMode.Edge, numShards)
    var subscriber: LogosDelivery
    lockNewGlobalBrokerContext:
      subscriber = (await LogosDelivery.new(testNodeConf(conf))).expect(
        "Failed to create edge subscriber"
      )
      subscriber.shortenIntervals()
      (await subscriber.start()).expect("Failed to start edge subscriber")

    await subscriber.waku.node.connectToNodes(
      @[publisherPeerInfo, meshBuddyPeerInfo, sparePeerInfo]
    )

    let testTopic = ContentTopic("/waku/2/replacement-test/proto")
    let shard = subscriber.waku.node.getRelayShard(testTopic)

    (await subscriber.messagingClient.subscribe(testTopic)).expect(
      "Failed to subscribe"
    )

    # Wait for 2 confirmed peers (HealthyThreshold). The 3rd is available but not dialed.
    check await edgePeersReached(subscriber, shard, 2)
    require subscriber.waku.node.subscriptionManager.edgeFilterPeerCount(shard) == 2

    await subscriber.waku.node.disconnectNode(meshBuddyPeerInfo)

    # Wait for the sub loop to detect the loss and dial a replacement
    check await edgePeersReached(subscriber, shard, 2)

    await waitForMesh(publisher, shard)

    var eventManager = newReceiveEventListenerManager(subscriber.waku.brokerCtx, 1)
    let msg = WakuMessage(
      payload: "After replacement".toBytes(),
      contentTopic: testTopic,
      version: 0,
      timestamp: now(),
    )
    discard (await publisher.publish(Opt.some(shard), msg)).expect("Publish failed")

    require await eventManager.waitForEvents(TestTimeout)
    check eventManager.receivedMessages[0].payload == "After replacement".toBytes()
    await eventManager.teardown()

    (await subscriber.stop()).expect("Failed to stop subscriber")
    await sparePeer.stop()
    await meshBuddy.stop()
    await publisher.stop()

  asyncTest "Subscription API, edge node unsubscribes a topic the service no longer holds without dropping its service peer":
    let net = await setupNetwork(1, modes.LogosDeliveryMode.Edge)
    defer:
      await net.teardown()

    let keptTopic = ContentTopic("/waku/2/kept-topic/proto")
    let staleTopic = ContentTopic("/waku/2/stale-topic/proto")
    let removedTopic = ContentTopic("/waku/2/removed-topic/proto")
    for topic in [keptTopic, staleTopic, removedTopic]:
      (await net.subscriber.messagingClient.subscribe(topic)).expect(
        "failed to subscribe"
      )

    let shard = net.subscriber.waku.node.getRelayShard(keptTopic)
    let edgePeerId = net.subscriber.waku.node.peerInfo.peerId
    let subscriptions = net.publisher.wakuFilter.subscriptions

    checkUntilTimeout:
      edgePeerId in subscriptions.findSubscribedPeers(shard, keptTopic)
      edgePeerId in subscriptions.findSubscribedPeers(shard, staleTopic)
      edgePeerId in subscriptions.findSubscribedPeers(shard, removedTopic)

    (
      await net.subscriber.waku.node.filterUnsubscribe(
        Opt.some(shard), removedTopic, net.publisherPeerInfo
      )
    ).expect("failed to filter-unsubscribe")

    # The service ignores removedTopic, which the edge no longer holds, and removes staleTopic.
    net.subscriber.messagingClient.unsubscribe(staleTopic).expect(
      "failed to unsub stale"
    )
    net.subscriber.messagingClient.unsubscribe(removedTopic).expect(
      "failed to unsub removed"
    )

    checkUntilTimeout:
      edgePeerId notin subscriptions.findSubscribedPeers(shard, staleTopic)
    check:
      edgePeerId in subscriptions.findSubscribedPeers(shard, keptTopic)
      edgePeerId notin subscriptions.findSubscribedPeers(shard, removedTopic)

  asyncTest "Subscription API, edge node subscribes through its filternode":
    await checkEdgeSubscribesThroughFilternode(protocolsKnown = false)

  asyncTest "Subscription API, edge node subscribes through its filternode with known protocols":
    await checkEdgeSubscribesThroughFilternode(protocolsKnown = true)

  asyncTest "Subscription API, edge node counts its filternode as one of the filter peers a shard needs":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Edge)
    conf.kernel.filternode =
      "/ip4/127.0.0.1/tcp/1/p2p/" & $PeerId.random(crypto.newRng()).get()
    let subscriber = await setupSubscriberNode(conf)
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    # Filter peer A serves the shard. The filternode S is down.
    let peerStore = subscriber.waku.node.peerManager.switch.peerStore
    let peerA = RemotePeerInfo.init(
      PeerId.random(crypto.newRng()).get(),
      @[MultiAddress.init("/ip4/127.0.0.1/tcp/2").get()],
      protocols = @[WakuFilterSubscribeCodec],
    )
    peerStore.addPeer(peerA)
    peerStore.setShardInfo(peerA.peerId, @[0'u16])
    let staticPeer = subscriber.waku.node.peerManager.serviceSlots.getOrDefault(
      WakuFilterSubscribeCodec, RemotePeerInfo()
    )

    let manager = subscriber.waku.node.subscriptionManager
    check:
      manager
        .selectFilterCandidates(shard, initHashSet[PeerId](), 1, Opt.some(staticPeer))
        .mapIt(it.peerId) == @[staticPeer.peerId]
      manager
        .selectFilterCandidates(shard, initHashSet[PeerId](), 2, Opt.some(staticPeer))
        .mapIt(it.peerId) == @[staticPeer.peerId, peerA.peerId]

  asyncTest "Subscription API, edge node skips a filternode whose known protocols miss filter":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let staticPeerId = PeerId.random(crypto.newRng()).get()
    var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Edge)
    conf.kernel.filternode = "/ip4/127.0.0.1/tcp/1/p2p/" & $staticPeerId
    let subscriber = await setupSubscriberNode(conf)
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    let peerStore = subscriber.waku.node.peerManager.switch.peerStore
    peerStore[ProtoBook][staticPeerId] = @[WakuLightPushCodec]
    let failuresBefore = nodeErrorCount("static_filter_peer_no_filter")

    let manager = subscriber.waku.node.subscriptionManager
    var state = EdgeFilterSubState()
    check:
      manager.staticFilterPeer(shard, state, initHashSet[PeerId]()).isNone()
      state.staticFilterPeerTries == MaxStaticFilterPeerTries
      nodeErrorCount("static_filter_peer_no_filter") == failuresBefore + 1

    # With its tries done, the edge skips it with no new failure.
    check:
      manager.staticFilterPeer(shard, state, initHashSet[PeerId]()).isNone()
      nodeErrorCount("static_filter_peer_no_filter") == failuresBefore + 1

  asyncTest "Subscription API, edge node skips a filternode whose known shards miss the shard":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let staticPeerId = PeerId.random(crypto.newRng()).get()
    var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Edge)
    conf.kernel.filternode = "/ip4/127.0.0.1/tcp/1/p2p/" & $staticPeerId
    let subscriber = await setupSubscriberNode(conf)
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    let peerStore = subscriber.waku.node.peerManager.switch.peerStore
    peerStore[ProtoBook][staticPeerId] = @[WakuFilterSubscribeCodec]
    peerStore.setShardInfo(staticPeerId, @[1'u16])
    let noShardBefore = nodeErrorCount("static_filter_peer_no_shard")
    let noFilterBefore = nodeErrorCount("static_filter_peer_no_filter")

    let manager = subscriber.waku.node.subscriptionManager
    var state = EdgeFilterSubState()
    check:
      manager.staticFilterPeer(shard, state, initHashSet[PeerId]()).isNone()
      state.staticFilterPeerTries == MaxStaticFilterPeerTries
      nodeErrorCount("static_filter_peer_no_shard") == noShardBefore + 1
      nodeErrorCount("static_filter_peer_no_filter") == noFilterBefore

  asyncTest "Subscription API, edge node fills the shard with other filter peers after the tries of a down filternode":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let filterNodeA = await newFilterServiceNode(shard)
    let filterNodeB = await newFilterServiceNode(shard)
    let filterNodes = @[filterNodeA, filterNodeB]
    defer:
      for filterNode in filterNodes:
        await filterNode.stop()

    # The filternode is down.
    var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Edge)
    conf.kernel.filternode =
      "/ip4/127.0.0.1/tcp/1/p2p/" & $PeerId.random(crypto.newRng()).get()
    let subscriber = await setupSubscriberNode(conf)
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    let peerStore = subscriber.waku.node.peerManager.switch.peerStore
    for filterNode in filterNodes:
      let info = filterNode.peerInfo.toRemotePeerInfo()
      peerStore.addPeer(
        RemotePeerInfo.init(
          info.peerId, info.addrs, protocols = @[WakuFilterSubscribeCodec]
        )
      )
      peerStore.setShardInfo(info.peerId, @[0'u16])
    let failuresBefore = nodeErrorCount("static_filter_peer_failure")

    let testTopic = ContentTopic("/waku/2/filternode/proto")
    (await subscriber.messagingClient.subscribe(testTopic)).expect(
      "Failed to subscribe"
    )
    check subscriber.waku.node.getRelayShard(testTopic) == shard

    let manager = subscriber.waku.node.subscriptionManager
    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    checkUntilTimeout:
      manager.edgeFilterPeerCount(shard) == HealthyThreshold
      filterNodes.allIt(
        edgePeerId in it.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)
      )
    check:
      nodeErrorCount("static_filter_peer_failure") >=
        failuresBefore + MaxStaticFilterPeerTries

  asyncTest "Subscription API, edge node drops a filternode whose metadata misses the shard":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let otherShardNode = await newFilterServiceNode(PubsubTopic("/waku/2/rs/3/1"))
    defer:
      await otherShardNode.stop()
    let otherId = otherShardNode.peerInfo.peerId

    var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Edge)
    conf.kernel.filternode = otherShardNode.multiaddrOf()
    let subscriber = await setupSubscriberNode(conf)
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    let testTopic = ContentTopic("/waku/2/filternode/proto")
    (await subscriber.messagingClient.subscribe(testTopic)).expect(
      "Failed to subscribe"
    )
    check subscriber.waku.node.getRelayShard(testTopic) == shard

    let peerStore = subscriber.waku.node.peerManager.switch.peerStore
    checkUntilTimeout:
      peerStore.getPeer(otherId).shards == @[1'u16]
    # Three intervals of the edge loops give each loop time to act on the metadata.
    await sleepAsync(
      subscriber.waku.node.subscriptionManager.edgeFilterLoopInterval * 3
    )
    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    check:
      subscriber.waku.node.subscriptionManager.edgeFilterPeerCount(shard) == 0
      edgePeerId notin
        otherShardNode.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)

  asyncTest "Subscription API, edge node dials a filternode of another cluster at most its tries each interval":
    let otherCluster = TestClusterId + 1
    let otherClusterNode = await newFilterServiceNode(
      PubsubTopic("/waku/2/rs/" & $otherCluster & "/0"), clusterId = otherCluster
    )
    defer:
      await otherClusterNode.stop()
    let otherId = otherClusterNode.peerInfo.peerId

    var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Edge)
    conf.kernel.filternode = otherClusterNode.multiaddrOf()
    let subscriber = await setupSubscriberNode(conf)
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    let brokerCtx = subscriber.waku.node.brokerCtx
    var connects = 0
    let onPeerEvent = proc(
        evt: WakuPeerEvent
    ): Future[void] {.async: (raises: []), gcsafe.} =
      if evt.peerId == otherId and evt.kind == WakuPeerEventKind.EventConnected:
        inc connects

    let listener = WakuPeerEvent.listen(brokerCtx, onPeerEvent).expect(
        "Failed to listen to peer events"
      )
    defer:
      await WakuPeerEvent.dropListener(brokerCtx, listener)

    (
      await subscriber.messagingClient.subscribe(
        ContentTopic("/waku/2/filternode/proto")
      )
    ).expect("Failed to subscribe")

    # The metadata check drops the peer after each dial. Over three intervals,
    # the edge dials it about `MaxStaticFilterPeerTries` times each interval,
    # not once each wake.
    await sleepAsync(
      subscriber.waku.node.subscriptionManager.edgeFilterLoopInterval * 3
    )
    check connects in 1 .. 4 * MaxStaticFilterPeerTries

  asyncTest "Subscription API, edge node subscribes through a filternode that starts later":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let port = block:
      let probe = createStreamServer(initTAddress("127.0.0.1", Port(0)))
      let p = probe.localAddress().port
      await probe.closeWait()
      p
    let lateNode = await newFilterServiceNode(shard, bindPort = port, start = false)
    defer:
      await lateNode.stop()

    var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Edge)
    conf.kernel.filternode =
      "/ip4/127.0.0.1/tcp/" & $port & "/p2p/" & $lateNode.peerInfo.peerId
    let subscriber = await setupSubscriberNode(conf)
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    let testTopic = ContentTopic("/waku/2/filternode/proto")
    (await subscriber.messagingClient.subscribe(testTopic)).expect(
      "Failed to subscribe"
    )
    check subscriber.waku.node.getRelayShard(testTopic) == shard

    # The first dial fails, because the filter node is not up yet.
    await sleepAsync(NegativeTestTimeout)
    await lateNode.start()
    lateNode.serveShard(shard)

    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    checkUntilTimeout:
      edgePeerId in
        lateNode.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)

  asyncTest "Subscription API, edge node subscribes through a static node that starts later":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let port = block:
      let probe = createStreamServer(initTAddress("127.0.0.1", Port(0)))
      let p = probe.localAddress().port
      await probe.closeWait()
      p
    let lateNode = await newFilterServiceNode(shard, bindPort = port, start = false)
    defer:
      await lateNode.stop()

    var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Edge)
    conf.kernel.entryNodes =
      @["/ip4/127.0.0.1/tcp/" & $port & "/p2p/" & $lateNode.peerInfo.peerId]
    var subscriber: LogosDelivery
    lockNewGlobalBrokerContext:
      subscriber = (await LogosDelivery.new(conf)).expect("Failed to create subscriber")
      subscriber.waku.node.peerManager.initialBackoffInSec = 1
      subscriber.shortenIntervals()
      (await subscriber.start()).expect("Failed to start subscriber")
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    let testTopic = ContentTopic("/waku/2/filternode/proto")
    (await subscriber.messagingClient.subscribe(testTopic)).expect(
      "Failed to subscribe"
    )
    check subscriber.waku.node.getRelayShard(testTopic) == shard

    # The first dial fails, because the static node is not up yet.
    checkUntilTimeout:
      subscriber.waku.node.peerManager.switch.peerStore.connectedness(
        lateNode.peerInfo.peerId
      ) == CannotConnect
    await lateNode.start()
    lateNode.serveShard(shard)

    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    checkUntilTimeout:
      edgePeerId in
        lateNode.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)

  asyncTest "Subscription API, relay node dials a static node that starts later":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let port = block:
      let probe = createStreamServer(initTAddress("127.0.0.1", Port(0)))
      let p = probe.localAddress().port
      await probe.closeWait()
      p
    let lateNode = await newFilterServiceNode(shard, bindPort = port, start = false)
    defer:
      await lateNode.stop()

    var conf = defaultTestNodeConf(modes.LogosDeliveryMode.Core)
    conf.kernel.entryNodes =
      @["/ip4/127.0.0.1/tcp/" & $port & "/p2p/" & $lateNode.peerInfo.peerId]
    var node: LogosDelivery
    lockNewGlobalBrokerContext:
      node = (await LogosDelivery.new(conf)).expect("Failed to create node")
      node.waku.node.peerManager.initialBackoffInSec = 1
      # The relay connectivity loop gives up on the peer after this many failures.
      node.waku.node.peerManager.maxFailedAttempts = 1
      node.shortenIntervals()
      (await node.start()).expect("Failed to start node")
    defer:
      (await node.stop()).expect("Failed to stop node")

    checkUntilTimeout:
      node.waku.node.peerManager.switch.peerStore.connectedness(
        lateNode.peerInfo.peerId
      ) == CannotConnect
    await lateNode.start()

    checkUntilTimeout:
      node.waku.node.peerManager.switch.isConnected(lateNode.peerInfo.peerId)

  asyncTest "Subscription API, stopEdgeFilterLoops cancels in-flight connection-loop pings":
    ## Cancelling `edgeFilterConnectionLoop` must cancel its child `ping` futures
    ## immediately rather than leaving them waiting until `EdgeFilterPingTimeout` (5 s).
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let filterNode = await newFilterServiceNode(shard)
    defer:
      await filterNode.stop()

    let subscriber =
      await setupSubscriberNode(defaultTestNodeConf(modes.LogosDeliveryMode.Edge))
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    await subscriber.waku.node.connectToNodes(@[filterNode.peerInfo.toRemotePeerInfo()])

    let testTopic = ContentTopic("/waku/2/stop-ping-cancel/proto")
    (await subscriber.messagingClient.subscribe(testTopic)).expect(
      "Failed to subscribe"
    )
    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    checkUntilTimeout:
      edgePeerId in
        filterNode.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)

    let pingReceived = newAsyncEvent()
    let pingReset = newAsyncEvent()
    proc silentPingHandler(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      var buf: array[32, byte]
      try:
        let raw = await conn.readLp(int(DefaultMaxSubscribeSize))
        let req = FilterSubscribeRequest.decode(raw).valueOr:
          return
        if req.filterSubscribeType == FilterSubscribeType.SUBSCRIBER_PING:
          pingReceived.fire()
        while (await conn.readOnce(addr buf[0], buf.len)) > 0:
          discard
        discard await conn.readOnce(addr buf[0], buf.len)
      except LPStreamError:
        # QUIC surfaces a stream reset as `LPStreamError` rather than `LPStreamResetError`.
        pingReset.fire()

    filterNode.wakuFilter.handler = silentPingHandler
    check await pingReceived.wait().withTimeout(chronos.seconds(5))

    let sm = subscriber.waku.node.subscriptionManager
    check await sm.stopEdgeFilterLoops().withTimeout(chronos.seconds(2))
    check await pingReset.wait().withTimeout(chronos.seconds(2))

  asyncTest "Subscription API, per-shard filter failure isolates failing shard without breaking healthy shard":
    let shard0 = PubsubTopic("/waku/2/rs/3/0")
    let shard1 = PubsubTopic("/waku/2/rs/3/1")

    proc newTwoShardFilterNode(): Future[WakuNode] {.async.} =
      var node: WakuNode
      lockNewGlobalBrokerContext:
        node = newTestWakuNode(generateSecp256k1Key())
        node.mountMetadata(TestClusterId, @[0'u16, 1'u16]).expect(
          "Failed to mount metadata"
        )
        (await node.mountRelay()).expect("Failed to mount relay")
        await node.mountFilter()
        await node.mountLibp2pPing()
        await node.start()
      node.serveShard(shard0)
      node.serveShard(shard1)
      return node

    let peerA = await newTwoShardFilterNode()
    let peerB = await newTwoShardFilterNode()
    defer:
      await peerA.stop()
      await peerB.stop()

    var pingCount = 0
    var rejectShard1 = true
    proc rejectShard1Handler(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      defer:
        await conn.closeWithEOF()
      try:
        let raw = await conn.readLp(int(DefaultMaxSubscribeSize))
        let req = FilterSubscribeRequest.decode(raw).valueOr:
          return
        if req.filterSubscribeType == FilterSubscribeType.SUBSCRIBER_PING:
          inc pingCount
        let resp =
          if rejectShard1 and req.filterSubscribeType == FilterSubscribeType.SUBSCRIBE and
              req.pubsubTopic == Opt.some(shard1):
            FilterSubscribeResponse(
              requestId: req.requestId,
              statusCode: 503'u32,
              statusDesc: Opt.some("shard1 unavailable"),
            )
          else:
            await peerA.wakuFilter.handleSubscribeRequest(conn.peerId, req)
        await conn.writeLp(resp.encode())
      except CancelledError as exc:
        raise exc
      except CatchableError:
        discard

    peerA.wakuFilter.handler = rejectShard1Handler

    let subscriber = await setupSubscriberNode(
      defaultTestNodeConf(modes.LogosDeliveryMode.Edge, numShards = 2)
    )
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    await subscriber.waku.node.connectToNodes(@[peerA.peerInfo.toRemotePeerInfo()])

    let sm = subscriber.waku.node.subscriptionManager
    let topic0 = ContentTopic("/waku/2/per-shard-0/proto")
    let topic1 = ContentTopic("/waku/2/per-shard-1/proto")
    sm.subscribe(shard0, topic0).expect("Failed to subscribe shard0")

    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    checkUntilTimeout:
      edgePeerId in peerA.wakuFilter.subscriptions.findSubscribedPeers(shard0, topic0)

    # Subscribe shard1 while only peerA is connected: peerA rejects shard1 SUBSCRIBE.
    sm.subscribe(shard1, topic1).expect("Failed to subscribe shard1")
    checkUntilTimeout:
      shard1 in sm.edgeFilterSubStates and
        peerA.peerInfo.peerId in sm.edgeFilterSubStates[shard1].failedPeers

    # Wait for a successful SUBSCRIBER_PING on shard0: must NOT clear shard1.failedPeers.
    let pingsBefore = pingCount
    checkUntilTimeout:
      pingCount > pingsBefore
    check:
      sm.edgeFilterSubStates[shard0].peers.anyIt(it.peerId == peerA.peerInfo.peerId)
      peerA.peerInfo.peerId notin sm.edgeFilterSubStates[shard0].failedPeers
      peerA.peerInfo.peerId in sm.edgeFilterSubStates[shard1].failedPeers

    # Connect healthy peerB: shard1 selects peerB ahead of peerA even though peerA is
    # connected and tracked on shard0, while keeping peerA as fallback if excluded.
    await subscriber.waku.node.connectToNodes(@[peerB.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      edgePeerId in peerB.wakuFilter.subscriptions.findSubscribedPeers(shard1, topic1)

    for _ in 0 ..< 20:
      let top = sm.selectFilterCandidates(
        shard1, initHashSet[PeerId](), 1, Opt.none(RemotePeerInfo)
      )
      check top.mapIt(it.peerId) == @[peerB.peerInfo.peerId]

    let fallback = sm.selectFilterCandidates(
      shard1, toHashSet([peerB.peerInfo.peerId]), 1, Opt.none(RemotePeerInfo)
    )
    check fallback.mapIt(it.peerId) == @[peerA.peerInfo.peerId]

    # Once peerA recovers on shard1, fallback subscribe succeeds and clears failedPeers.
    rejectShard1 = false
    sm.edgeFilterWakeup.fire()
    checkUntilTimeout:
      edgePeerId in peerA.wakuFilter.subscriptions.findSubscribedPeers(shard1, topic1)
      peerA.peerInfo.peerId notin sm.edgeFilterSubStates[shard1].failedPeers

  asyncTest "Subscription API, edge node rotates away from a silent connected filter peer to a healthy peer":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let silentNode = await newFilterServiceNode(shard)
    let healthyA = await newFilterServiceNode(shard)
    let healthyB = await newFilterServiceNode(shard)
    defer:
      await silentNode.stop()
      await healthyA.stop()
      await healthyB.stop()

    let subscriber =
      await setupSubscriberNode(defaultTestNodeConf(modes.LogosDeliveryMode.Edge))
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    await subscriber.waku.node.connectToNodes(
      @[silentNode.peerInfo.toRemotePeerInfo(), healthyA.peerInfo.toRemotePeerInfo()]
    )

    let testTopic = ContentTopic("/waku/2/silent-rotate/proto")
    (await subscriber.messagingClient.subscribe(testTopic)).expect(
      "Failed to subscribe"
    )
    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    checkUntilTimeout:
      edgePeerId in
        silentNode.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)
      edgePeerId in
        healthyA.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)

    let releaseSilent = newAsyncEvent()
    defer:
      releaseSilent.fire()
    proc silentHandler(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      try:
        discard await conn.readLp(int(DefaultMaxSubscribeSize))
        await releaseSilent.wait()
      except LPStreamError:
        discard

    silentNode.wakuFilter.handler = silentHandler
    await subscriber.waku.node.connectToNodes(@[healthyB.peerInfo.toRemotePeerInfo()])

    let sm = subscriber.waku.node.subscriptionManager
    checkUntilTimeoutCustom(chronos.seconds(20), chronos.milliseconds(100)):
      silentNode.peerInfo.peerId in sm.edgeFilterSubStates[shard].failedPeers
      edgePeerId in
        healthyB.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)
      sm.edgeFilterSubStates[shard].peers.anyIt(it.peerId == healthyA.peerInfo.peerId)
      sm.edgeFilterSubStates[shard].peers.anyIt(it.peerId == healthyB.peerInfo.peerId)
      not sm.edgeFilterSubStates[shard].peers.anyIt(
        it.peerId == silentNode.peerInfo.peerId
      )

    # Evicting the failed peer from the peer store prunes it from failedPeers on the next tick.
    subscriber.waku.node.peerManager.switch.peerStore.del(silentNode.peerInfo.peerId)
    checkUntilTimeout:
      silentNode.peerInfo.peerId notin sm.edgeFilterSubStates[shard].failedPeers

    # A failed peer entry expires after edgeFilterFailedPeerTtl and regains connected priority.
    let unconnectedInfo = RemotePeerInfo.init(
      PeerId.init(generateSecp256k1Key()).tryGet(),
      @[MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()],
      protocols = @[WakuFilterSubscribeCodec],
    )
    subscriber.waku.node.peerManager.switch.peerStore.addPeer(unconnectedInfo)
    subscriber.waku.node.peerManager.switch.peerStore.setShardInfo(
      unconnectedInfo.peerId, @[0'u16]
    )
    sm.edgeFilterFailedPeerTtl = chronos.seconds(10)
    sm.edgeFilterSubStates[shard].failedPeers[healthyA.peerInfo.peerId] = Moment.now()
    check sm
      .selectFilterCandidates(
        shard, toHashSet([healthyB.peerInfo.peerId]), 1, Opt.none(RemotePeerInfo)
      )
      .mapIt(it.peerId) == @[unconnectedInfo.peerId]
    sm.edgeFilterSubStates[shard].failedPeers[healthyA.peerInfo.peerId] =
      Moment.now() - chronos.seconds(11)
    check:
      sm
        .selectFilterCandidates(
          shard, toHashSet([healthyB.peerInfo.peerId]), 1, Opt.none(RemotePeerInfo)
        )
        .mapIt(it.peerId) == @[healthyA.peerInfo.peerId]
      healthyA.peerInfo.peerId notin sm.edgeFilterSubStates[shard].failedPeers

    # The connection loop also prunes expired entries on its tick.
    sm.edgeFilterSubStates[shard].failedPeers[healthyB.peerInfo.peerId] =
      Moment.now() - chronos.seconds(11)
    checkUntilTimeout:
      healthyB.peerInfo.peerId notin sm.edgeFilterSubStates[shard].failedPeers

    # Stopping the edge filter loops clears remaining failedPeers state.
    sm.edgeFilterSubStates[shard].failedPeers[healthyA.peerInfo.peerId] = Moment.now()
    await sm.stopEdgeFilterLoops()
    check sm.edgeFilterSubStates[shard].failedPeers.len == 0

  asyncTest "Subscription API, NOT_FOUND on filter ping or unsubscribe does not demote a healthy connected peer":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let filterNode = await newFilterServiceNode(shard)
    defer:
      await filterNode.stop()

    let subscriber =
      await setupSubscriberNode(defaultTestNodeConf(modes.LogosDeliveryMode.Edge))
    defer:
      (await subscriber.stop()).expect("Failed to stop subscriber")

    let peerStore = subscriber.waku.node.peerManager.switch.peerStore
    for _ in 0 ..< 4:
      let unreachable = RemotePeerInfo.init(
        PeerId.init(generateSecp256k1Key()).tryGet(),
        @[MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()],
        protocols = @[WakuFilterSubscribeCodec],
      )
      peerStore.addPeer(unreachable)
      peerStore.setShardInfo(unreachable.peerId, @[0'u16])

    await subscriber.waku.node.connectToNodes(@[filterNode.peerInfo.toRemotePeerInfo()])

    let sm = subscriber.waku.node.subscriptionManager
    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    let topicA = ContentTopic("/waku/2/not-found-a/proto")
    let topicB = ContentTopic("/waku/2/not-found-b/proto")
    sm.subscribe(shard, topicA).expect("subscribe topicA")
    sm.subscribe(shard, topicB).expect("subscribe topicB")
    checkUntilTimeout:
      edgePeerId in
        filterNode.wakuFilter.subscriptions.findSubscribedPeers(shard, topicA)
      edgePeerId in
        filterNode.wakuFilter.subscriptions.findSubscribedPeers(shard, topicB)

    # 1. Server drops our subscription -> next ping returns NOT_FOUND, edge re-subscribes
    #    without ever putting filterNode into failedPeers.
    let origHandler = filterNode.wakuFilter.handler
    var seenInFailedPeers = false
    var handlerCalls = 0
    filterNode.wakuFilter.handler = proc(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      inc handlerCalls
      sm.edgeFilterSubStates.withValue(shard, state):
        if filterNode.peerInfo.peerId in state.failedPeers:
          seenInFailedPeers = true
      await origHandler(conn, proto)

    await filterNode.wakuFilter.subscriptions.removePeer(edgePeerId)
    checkUntilTimeout:
      edgePeerId in
        filterNode.wakuFilter.subscriptions.findSubscribedPeers(shard, topicA)
    check:
      handlerCalls >= 2
      not seenInFailedPeers
      filterNode.peerInfo.peerId notin sm.edgeFilterSubStates[shard].failedPeers

    # 2. Server drops our subscription -> unsubscribe delta hits sendChunkedFilterRpc
    #    returning NOT_FOUND; must not demote filterNode into failedPeers either.
    await sm.stopEdgeFilterLoops()
    await filterNode.wakuFilter.subscriptions.removePeer(edgePeerId)
    let filterInfo = filterNode.peerInfo.toRemotePeerInfo()
    let okUnsub =
      await sm.sendChunkedFilterRpc(filterInfo, shard, @[topicB], FilterUnsubscribe)
    check:
      not okUnsub
      filterNode.peerInfo.peerId notin sm.edgeFilterSubStates[shard].failedPeers

    # 3. A non-compliant server returning NOT_FOUND to FilterSubscribe (not
    #    FilterUnsubscribe) must still demote the peer into failedPeers.
    filterNode.wakuFilter.handler = proc(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      defer:
        await conn.closeWithEOF()
      let buf =
        try:
          await conn.readLp(int(DefaultMaxSubscribeSize))
        except LPStreamError:
          return
      let req = FilterSubscribeRequest.decode(buf).valueOr:
        return
      let resp = FilterSubscribeResponse(
        requestId: req.requestId,
        statusCode: FilterSubscribeErrorKind.NOT_FOUND.uint32,
        statusDesc: Opt.some("unexpected not found"),
      )
      try:
        await conn.writeLp(resp.encode())
      except LPStreamError:
        return

    let okSub =
      await sm.sendChunkedFilterRpc(filterInfo, shard, @[topicB], FilterSubscribe)
    check:
      not okSub
      filterNode.peerInfo.peerId in sm.edgeFilterSubStates[shard].failedPeers

  asyncTest "edge paused with keepReceiving pings on boot time clock migrates to TCP and caps connections":
    privateAccess(NodeHealthMonitor)
    privateAccess(OnlineMonitor)
    let shard = PubsubTopic("/waku/2/rs/3/0")
    var filterNodes: seq[WakuNode]
    for _ in 0 ..< 4:
      filterNodes.add(await newFilterServiceNode(shard))
    var plainNodes: seq[WakuNode]
    for _ in 0 ..< 3:
      var plain: WakuNode
      lockNewGlobalBrokerContext:
        plain = newTestWakuNode(generateSecp256k1Key())
        await plain.start()
      plainNodes.add(plain)
    defer:
      for plain in plainNodes:
        await plain.stop()
      for svc in filterNodes:
        await svc.stop()

    let silentNode = filterNodes[0]
    let healthyA = filterNodes[1]
    let rejectFilterNode = filterNodes[2]
    let healthyB = filterNodes[3]
    let extraInitialNode = plainNodes[0]
    let underCapNode = plainNodes[1]
    let overCapNode = plainNodes[2]

    let subscriber =
      await setupSubscriberNode(defaultTestNodeConf(modes.LogosDeliveryMode.Edge))
    defer:
      let stopRes = await subscriber.stop()
      check stopRes.isOk()
    let client = subscriber.messagingClient
    let sm = subscriber.waku.node.subscriptionManager
    let hm = subscriber.waku.healthMonitor
    let switch = subscriber.waku.node.switch
    sm.edgeFilterLoopInterval = chronos.milliseconds(120)
    sm.edgeFilterSubLoopDebounce = chronos.seconds(2)

    await subscriber.waku.node.connectToNodes(
      @[
        silentNode.peerInfo.toRemotePeerInfo(),
        healthyA.peerInfo.toRemotePeerInfo(),
        extraInitialNode.peerInfo.toRemotePeerInfo(),
      ]
    )
    let testTopic = ContentTopic("/waku/2/paused-ping-rotate/proto")
    let subRes = await client.subscribe(testTopic)
    check subRes.isOk()
    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    checkUntilTimeout:
      sm.edgeFilterPeerCount(shard) == HealthyThreshold
    check switch.isConnected(extraInitialNode.peerInfo.peerId)

    sm.edgeFilterPausedPingInterval = chronos.milliseconds(650)
    let pauseRes =
      await subscriber.pause(disconnectAfter = ZeroDuration, keepReceiving = true)
    let onlineWhileKeepReceiving = await subscriber.isOnline()
    var hasAnyQuicConn = false
    for muxers in switch.connManager.getConnections().values:
      for m in muxers:
        if m.connection of QuicSession:
          hasAnyQuicConn = true
    check:
      pauseRes.isOk()
      sm.edgeFilterConnectionLoopFut.isNil()
      not sm.edgeFilterPausedPingLoopFut.isNil()
      not sm.edgeFilterSubLoopFut.isNil()
      hm.keepAliveFut.isNil()
      hm.eventLoopMonitorFut.isNil()
      hm.onlineMonitor.networkConnLoopHandle.isNil()
      onlineWhileKeepReceiving.valueOr(false)
      not hasAnyQuicConn
      not switch.isConnected(extraInitialNode.peerInfo.peerId)
      sm.edgeFilterPeerCount(shard) == HealthyThreshold

    # One non-filter dial fits under MaxPausedConnections on TCP; the next fails.
    await subscriber.waku.node.connectToNodes(
      @[underCapNode.peerInfo.toRemotePeerInfo()]
    )
    await subscriber.waku.node.connectToNodes(
      @[overCapNode.peerInfo.toRemotePeerInfo()]
    )
    var underCapQuic = false
    for m in switch.connManager.getConnections().getOrDefault(
      underCapNode.peerInfo.peerId
    ):
      if m.connection of QuicSession:
        underCapQuic = true
    check:
      switch.isConnected(underCapNode.peerInfo.peerId)
      not underCapQuic
      not switch.isConnected(overCapNode.peerInfo.peerId)
    await subscriber.waku.node.peerManager.disconnectNode(underCapNode.peerInfo.peerId)
    checkUntilTimeout:
      not underCapNode.switch.isConnected(edgePeerId)

    # Learn shard metadata for healthyB (disconnected) and rejectFilterNode (connected).
    await subscriber.waku.node.connectToNodes(@[healthyB.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      switch.peerStore.hasShard(healthyB.peerInfo.peerId, TestClusterId, 0)
    await subscriber.waku.node.peerManager.disconnectNode(healthyB.peerInfo.peerId)
    checkUntilTimeout:
      not healthyB.switch.isConnected(edgePeerId)

    await subscriber.waku.node.connectToNodes(
      @[rejectFilterNode.peerInfo.toRemotePeerInfo()]
    )
    checkUntilTimeout:
      switch.peerStore.hasShard(rejectFilterNode.peerInfo.peerId, TestClusterId, 0)

    let releaseSilent = newAsyncEvent()
    defer:
      releaseSilent.fire()
    proc silentHandler(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      try:
        discard await conn.readLp(int(DefaultMaxSubscribeSize))
        await releaseSilent.wait()
      except LPStreamError:
        discard

    proc rejectHandler(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      await noCancel conn.reset()

    silentNode.wakuFilter.handler = silentHandler
    rejectFilterNode.wakuFilter.handler = rejectHandler

    # Periodic 120 ms pings stopped, so silentNode stays tracked until paused ping.
    await sleepAsync(sm.edgeFilterLoopInterval * 2)
    check:
      sm.edgeFilterSubStates[shard].peers.anyIt(it.peerId == silentNode.peerInfo.peerId)
      edgePeerId notin
        healthyB.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)

    # Paused ping evicts silentNode, drops rejectFilterNode, and subscribes healthyB.
    checkUntilTimeoutCustom(chronos.seconds(15), chronos.milliseconds(100)):
      edgePeerId in
        healthyB.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)
    check:
      not switch.isConnected(silentNode.peerInfo.peerId)
      not switch.isConnected(rejectFilterNode.peerInfo.peerId)
      sm.edgeFilterSubStates[shard].peers.anyIt(it.peerId == healthyA.peerInfo.peerId)
      sm.edgeFilterSubStates[shard].peers.anyIt(it.peerId == healthyB.peerInfo.peerId)
      sm.edgeFilterConnectionLoopFut.isNil()
      hm.keepAliveFut.isNil()

    # Let the in-flight 650 ms boot-time sleep roll over to 180 s first.
    sm.edgeFilterPausedPingInterval = chronos.seconds(180)
    await sleepAsync(chronos.milliseconds(750))
    sm.edgeFilterSubLoopDebounce = chronos.milliseconds(100)

    # Between 180 s boot-time pings, even a peer drop triggers zero background redials.
    await healthyB.peerManager.disconnectNode(edgePeerId)
    checkUntilTimeout:
      not switch.isConnected(healthyB.peerInfo.peerId)
    var betweenPingConnects = 0
    let quietListener = WakuPeerEvent
      .listen(
        subscriber.waku.node.brokerCtx,
        proc(evt: WakuPeerEvent): Future[void] {.async: (raises: []), gcsafe.} =
          if evt.kind == WakuPeerEventKind.EventConnected:
            inc betweenPingConnects
        ,
      )
      .expect("listen peer events")
    await sleepAsync(chronos.milliseconds(1200))
    await WakuPeerEvent.dropListener(subscriber.waku.node.brokerCtx, quietListener)
    check betweenPingConnects == 0

    let resumeRes = await subscriber.resume()
    rejectFilterNode.wakuFilter.handler = healthyA.wakuFilter.handler
    await subscriber.waku.node.connectToNodes(
      @[
        underCapNode.peerInfo.toRemotePeerInfo(),
        overCapNode.peerInfo.toRemotePeerInfo(),
        rejectFilterNode.peerInfo.toRemotePeerInfo(),
      ]
    )
    check:
      resumeRes.isOk()
      switch.isConnected(underCapNode.peerInfo.peerId)
      switch.isConnected(overCapNode.peerInfo.peerId)
      switch.isConnected(rejectFilterNode.peerInfo.peerId)
      not sm.edgeFilterConnectionLoopFut.isNil()
      sm.edgeFilterPausedPingLoopFut.isNil()
      not hm.keepAliveFut.isNil()
      not hm.eventLoopMonitorFut.isNil()
      not hm.onlineMonitor.networkConnLoopHandle.isNil()

  asyncTest "paused ping loop resubscribes dropped subscriptions and stops promptly on silent pause":
    let shard = PubsubTopic("/waku/2/rs/3/0")
    let nodeA = await newFilterServiceNode(shard)
    defer:
      await nodeA.stop()

    let subscriber =
      await setupSubscriberNode(defaultTestNodeConf(modes.LogosDeliveryMode.Edge))
    defer:
      let stopRes = await subscriber.stop()
      check stopRes.isOk()
    let sm = subscriber.waku.node.subscriptionManager
    sm.edgeFilterSubLoopDebounce = chronos.seconds(2)
    sm.edgeFilterPausedPingInterval = chronos.milliseconds(300)

    await subscriber.waku.node.connectToNodes(@[nodeA.peerInfo.toRemotePeerInfo()])
    let testTopic = ContentTopic("/waku/2/paused-ping-resub/proto")
    let subRes = await subscriber.messagingClient.subscribe(testTopic)
    check subRes.isOk()
    let edgePeerId = subscriber.waku.node.peerInfo.peerId
    checkUntilTimeout:
      edgePeerId in nodeA.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)

    let pauseKeepRes =
      await subscriber.pause(disconnectAfter = ZeroDuration, keepReceiving = true)
    check pauseKeepRes.isOk()

    # Expired server subscription (404 NOT_FOUND) resubscribes on the next paused ping.
    await nodeA.wakuFilter.subscriptions.removePeer(edgePeerId)
    check edgePeerId notin
      nodeA.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)
    checkUntilTimeout:
      edgePeerId in nodeA.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)

    # Broken socket failing ping once is evicted and resubscribed on a fresh socket.
    let realHandler = nodeA.wakuFilter.handler
    var dropNextStream = true
    proc dropOnceHandler(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      if dropNextStream:
        dropNextStream = false
        await noCancel conn.reset()
        return
      await realHandler(conn, proto)

    nodeA.wakuFilter.handler = dropOnceHandler
    await nodeA.wakuFilter.subscriptions.removePeer(edgePeerId)
    checkUntilTimeout:
      not dropNextStream
      edgePeerId in nodeA.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)

    # When all filter peers fail while paused, isOnline stays false across resume.
    proc rejectHandler(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      await noCancel conn.reset()

    nodeA.wakuFilter.handler = rejectHandler
    checkUntilTimeout:
      not subscriber.waku.node.switch.isConnected(nodeA.peerInfo.peerId)
    let onlineWhileOfflinePaused = await subscriber.isOnline()
    let resumeOfflineRes = await subscriber.resume()
    let onlineRightAfterResume = await subscriber.isOnline()
    check:
      not onlineWhileOfflinePaused.valueOr(true)
      resumeOfflineRes.isOk()
      not onlineRightAfterResume.valueOr(true)

    # Re-enter keepReceiving with nodeB, stall ping, and check silent pause preempts it.
    await nodeA.stop()
    let nodeB = await newFilterServiceNode(shard)
    defer:
      await nodeB.stop()
    await subscriber.waku.node.connectToNodes(@[nodeB.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      edgePeerId in nodeB.wakuFilter.subscriptions.findSubscribedPeers(shard, testTopic)
    let rePauseRes =
      await subscriber.pause(disconnectAfter = ZeroDuration, keepReceiving = true)
    check rePauseRes.isOk()

    let pingEntered = newAsyncEvent()
    let releasePing = newAsyncEvent()
    defer:
      releasePing.fire()
    proc stalledHandler(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      try:
        discard await conn.readLp(int(DefaultMaxSubscribeSize))
        pingEntered.fire()
        await releasePing.wait()
      except LPStreamError:
        discard

    nodeB.wakuFilter.handler = stalledHandler
    let entered = await pingEntered.wait().withTimeout(TestTimeout)
    check entered

    let upgradeStart = Moment.now()
    let silentPauseRes =
      await subscriber.pause(disconnectAfter = ZeroDuration, keepReceiving = false)
    let upgradeElapsed = Moment.now() - upgradeStart
    check:
      silentPauseRes.isOk()
      upgradeElapsed < chronos.seconds(2)
      sm.edgeFilterPausedPingLoopFut.isNil()
