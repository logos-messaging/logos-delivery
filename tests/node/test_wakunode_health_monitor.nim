{.used.}

import
  std/[json, sequtils, strutils, tables], testutils/unittests, chronos, results, metrics
import mix_rln_spam_protection/module_api
import brokers/broker_context
import libp2p_mix/[curve25519, mix_metrics, pool], libp2p/[peerid, multiaddress]

import
  logos_delivery/waku/[
    waku_core,
    common/waku_protocol,
    node/waku_node,
    node/peer_manager,
    node/health_monitor/health_status,
    node/health_monitor/connection_status,
    node/health_monitor/protocol_health,
    node/health_monitor/topic_health,
    node/health_monitor/node_health_monitor,
    node/waku_node/mix_rln,
    node/waku_node/relay,
    node/waku_node/store,
    node/waku_node/lightpush,
    node/waku_node/filter,
    api/events/health_events,
    api/events/peer_events,
    waku_mix,
    waku_relay,
  ]

import
  ../testlib/[mix_peers, wakunode, wakucore, testasync, futures],
  ../waku_archive/archive_utils
import logos_delivery/api/events/kernel_events
import logos_delivery/waku/node/subscription_manager
import logos_delivery/waku/waku
import logos_delivery/waku/factory/waku_state_info
import logos_delivery/messaging/messaging_client
import logos_delivery/conf/messaging_conf
import logos_delivery/messaging/messaging_client_lifecycle
import ../testlib/resolved_conf

const MockDLow = 4 # Mocked GossipSub DLow value

const TestConnectivityTimeLimit = 3.seconds

proc protoHealthMock(kind: WakuProtocol, health: HealthStatus): ProtocolHealth =
  var ph = ProtocolHealth.init(kind)
  if health == HealthStatus.READY:
    return ph.ready()
  else:
    return ph.notReady("mock")

proc startRelayNode(): Future[WakuNode] {.async.} =
  ## Starts a node with Relay in a new broker context.
  var node: WakuNode
  lockNewGlobalBrokerContext:
    node = newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
    (await node.mountRelay()).expect("Failed to mount relay")
    await node.start()
  return node

proc subscribeShard(node: WakuNode, shard: PubsubTopic) =
  proc dummyHandler(topic: PubsubTopic, msg: WakuMessage): Future[void] {.async.} =
    discard

  node.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
    "Failed to subscribe"
  )

proc meshSize(node: WakuNode, shard: PubsubTopic): int =
  return node.wakuRelay.getNumPeersInMesh(shard).get(0)

proc startPeerOutsideMesh(): Future[WakuNode] {.async.} =
  ## A relay node that sends no GRAFT and refuses every GRAFT, so it stays on
  ## its shards outside the mesh of its peers.
  let node = await startRelayNode()
  node.wakuRelay.parameters.d = 0
  node.wakuRelay.parameters.dLow = 0
  node.wakuRelay.parameters.dOut = 0
  node.wakuRelay.parameters.dHigh = 0
  return node

suite "Health Monitor - health state calculation":
  test "Disconnected, zero peers":
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.NOT_READY),
      protoHealthMock(StoreClientProtocol, HealthStatus.NOT_READY),
      protoHealthMock(FilterClientProtocol, HealthStatus.NOT_READY),
      protoHealthMock(LightpushClientProtocol, HealthStatus.NOT_READY),
    ]
    let strength = initTable[WakuProtocol, int]()
    let state = calculateConnectionState(protocols, strength, Opt.some(MockDLow))
    check state == ConnectionStatus.Disconnected

  test "PartiallyConnected, weak relay":
    let weakCount = MockDLow - 1
    let protocols = @[protoHealthMock(RelayProtocol, HealthStatus.READY)]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = weakCount
    let state = calculateConnectionState(protocols, strength, Opt.some(MockDLow))
    # Partially connected since relay connectivity is weak (> 0, but < dLow)
    check state == ConnectionStatus.PartiallyConnected

  test "Connected, robust relay":
    let protocols = @[protoHealthMock(RelayProtocol, HealthStatus.READY)]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = MockDLow
    let state = calculateConnectionState(protocols, strength, Opt.some(MockDLow))
    # Fully connected since relay connectivity is ideal (>= dLow)
    check state == ConnectionStatus.Connected

  test "Disconnected, Core with no mesh peer ignores edge peers":
    ## A Core node receives only through Relay. Its lightpush, filter and
    ## store peers give it no way to receive, so they don't count.
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.READY),
      protoHealthMock(LightpushClientProtocol, HealthStatus.READY),
      protoHealthMock(FilterClientProtocol, HealthStatus.READY),
      protoHealthMock(StoreClientProtocol, HealthStatus.READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = 0
    strength[LightpushClientProtocol] = HealthyThreshold
    strength[FilterClientProtocol] = HealthyThreshold
    strength[StoreClientProtocol] = HealthyThreshold
    let state = calculateConnectionState(protocols, strength, Opt.some(MockDLow))
    check state == ConnectionStatus.Disconnected

  test "PartiallyConnected, Core with no mesh peer but a peer on each shard":
    ## Outside the mesh, a peer on the shard still gossips its messages to the
    ## node and takes its flood published messages.
    let protocols = @[protoHealthMock(RelayProtocol, HealthStatus.READY)]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = 0
    let state = calculateConnectionState(
      protocols, strength, Opt.some(MockDLow), relayPeersOnAllShards = true
    )
    check state == ConnectionStatus.PartiallyConnected

  test "Disconnected, Core with peers on each shard but relay not ready":
    let protocols = @[protoHealthMock(RelayProtocol, HealthStatus.NOT_READY)]
    let strength = initTable[WakuProtocol, int]()
    let state = calculateConnectionState(
      protocols, strength, Opt.some(MockDLow), relayPeersOnAllShards = true
    )
    check state == ConnectionStatus.Disconnected

  test "Connected, robust edge":
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.NOT_MOUNTED),
      protoHealthMock(LightpushClientProtocol, HealthStatus.READY),
      protoHealthMock(FilterClientProtocol, HealthStatus.READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[LightpushClientProtocol] = HealthyThreshold
    strength[FilterClientProtocol] = HealthyThreshold
    let state = calculateConnectionState(protocols, strength, Opt.none(int))
    check state == ConnectionStatus.Connected

  test "Connected, edge without store peers":
    let protocols = @[
      protoHealthMock(LightpushClientProtocol, HealthStatus.READY),
      protoHealthMock(FilterClientProtocol, HealthStatus.READY),
      protoHealthMock(StoreClientProtocol, HealthStatus.NOT_READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[LightpushClientProtocol] = HealthyThreshold
    strength[FilterClientProtocol] = HealthyThreshold
    strength[StoreClientProtocol] = 0
    let state = calculateConnectionState(protocols, strength, Opt.none(int))
    check state == ConnectionStatus.Connected

  test "PartiallyConnected, edge with a single filter peer":
    let protocols = @[
      protoHealthMock(LightpushClientProtocol, HealthStatus.READY),
      protoHealthMock(FilterClientProtocol, HealthStatus.READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[LightpushClientProtocol] = HealthyThreshold
    strength[FilterClientProtocol] = 1
    let state = calculateConnectionState(protocols, strength, Opt.none(int))
    check state == ConnectionStatus.PartiallyConnected

  test "Disconnected, edge without lightpush peers":
    let protocols = @[
      protoHealthMock(LightpushClientProtocol, HealthStatus.NOT_READY),
      protoHealthMock(FilterClientProtocol, HealthStatus.READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[LightpushClientProtocol] = 0
    strength[FilterClientProtocol] = HealthyThreshold
    let state = calculateConnectionState(protocols, strength, Opt.none(int))
    check state == ConnectionStatus.Disconnected

  test "PartiallyConnected, edge meets minimum failover requirement":
    let weakCount = max(1, HealthyThreshold - 1)
    let protocols = @[
      protoHealthMock(LightpushClientProtocol, HealthStatus.READY),
      protoHealthMock(FilterClientProtocol, HealthStatus.READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[LightpushClientProtocol] = weakCount
    strength[FilterClientProtocol] = weakCount
    let state = calculateConnectionState(protocols, strength, Opt.none(int))
    check state == ConnectionStatus.PartiallyConnected

  test "Connected, robust relay ignores store server":
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.READY),
      protoHealthMock(StoreProtocol, HealthStatus.READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = MockDLow
    strength[StoreProtocol] = 0
    let state = calculateConnectionState(protocols, strength, Opt.some(MockDLow))
    check state == ConnectionStatus.Connected

  test "Connected, robust relay ignores store client":
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.READY),
      protoHealthMock(StoreProtocol, HealthStatus.READY),
      protoHealthMock(StoreClientProtocol, HealthStatus.NOT_READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = MockDLow
    strength[StoreProtocol] = 0
    strength[StoreClientProtocol] = 0
    let state = calculateConnectionState(protocols, strength, Opt.some(MockDLow))
    check state == ConnectionStatus.Connected

  test "Disconnected, mix required but pool too small":
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.READY),
      protoHealthMock(MixProtocol, HealthStatus.NOT_READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = MockDLow
    let state = requireMixReady(
      calculateConnectionState(protocols, strength, Opt.some(MockDLow)), protocols
    )
    check state == ConnectionStatus.Disconnected

  test "Disconnected, mix required but not mounted":
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.READY),
      ProtocolHealth.init(MixProtocol), # not mounted
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = MockDLow
    let state = requireMixReady(
      calculateConnectionState(protocols, strength, Opt.some(MockDLow)), protocols
    )
    check state == ConnectionStatus.Disconnected

  test "Connected, mix required and ready":
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.READY),
      protoHealthMock(MixProtocol, HealthStatus.READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = MockDLow
    let state = requireMixReady(
      calculateConnectionState(protocols, strength, Opt.some(MockDLow)), protocols
    )
    check state == ConnectionStatus.Connected

  test "Connected, mix not ready but not required":
    # anonymityLevel None/Preferred: the plain send path still works
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.READY),
      protoHealthMock(MixProtocol, HealthStatus.NOT_READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[RelayProtocol] = MockDLow
    let state = calculateConnectionState(protocols, strength, Opt.some(MockDLow))
    check state == ConnectionStatus.Connected

  test "Disconnected, mix required on an edge node":
    let protocols = @[
      protoHealthMock(RelayProtocol, HealthStatus.NOT_MOUNTED),
      protoHealthMock(LightpushClientProtocol, HealthStatus.READY),
      protoHealthMock(FilterClientProtocol, HealthStatus.READY),
      protoHealthMock(MixProtocol, HealthStatus.NOT_READY),
    ]
    var strength = initTable[WakuProtocol, int]()
    strength[LightpushClientProtocol] = HealthyThreshold
    strength[FilterClientProtocol] = HealthyThreshold
    let state = requireMixReady(
      calculateConnectionState(protocols, strength, Opt.none(int)), protocols
    )
    check state == ConnectionStatus.Disconnected

suite "Health Monitor - events":
  asyncTest "Core (relay) health update":
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      let nodeAKey = generateSecp256k1Key()
      nodeA = newTestWakuNode(nodeAKey, parseIpAddress("127.0.0.1"), Port(0))
      (await nodeA.mountRelay()).expect("Node A failed to mount Relay")
      await nodeA.start()

    let monitorA = NodeHealthMonitor.new(nodeA)

    var
      lastStatus = ConnectionStatus.Disconnected
      callbackCount = 0
      healthChangeSignal = newAsyncEvent()

    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
      callbackCount.inc()
      healthChangeSignal.fire()

    monitorA.startHealthMonitor().expect("Health monitor failed to start")

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      let nodeBKey = generateSecp256k1Key()
      nodeB = newTestWakuNode(nodeBKey, parseIpAddress("127.0.0.1"), Port(0))
      let driver = newSqliteArchiveDriver()
      nodeB.mountArchive(driver).expect("Node B failed to mount archive")
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.mountStore()
      await nodeB.start()

    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])

    proc dummyHandler(topic: PubsubTopic, msg: WakuMessage): Future[void] {.async.} =
      discard

    nodeA.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node A failed to subscribe"
    )
    nodeB.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node B failed to subscribe"
    )

    let connectTimeLimit = Moment.now() + TestConnectivityTimeLimit
    var gotConnected = false

    while Moment.now() < connectTimeLimit:
      if lastStatus == ConnectionStatus.PartiallyConnected:
        gotConnected = true
        break

      if await healthChangeSignal.wait().withTimeout(connectTimeLimit - Moment.now()):
        healthChangeSignal.clear()

    check:
      gotConnected == true
      callbackCount >= 1
      lastStatus == ConnectionStatus.PartiallyConnected

    healthChangeSignal.clear()

    await nodeB.stop()
    await nodeA.disconnectNode(nodeB.switch.peerInfo.toRemotePeerInfo())

    let disconnectTimeLimit = Moment.now() + TestConnectivityTimeLimit
    var gotDisconnected = false

    while Moment.now() < disconnectTimeLimit:
      if lastStatus == ConnectionStatus.Disconnected:
        gotDisconnected = true
        break

      if await healthChangeSignal.wait().withTimeout(disconnectTimeLimit - Moment.now()):
        healthChangeSignal.clear()

    check:
      gotDisconnected == true

    await monitorA.stopHealthMonitor()
    await nodeA.stop()

  asyncTest "Core status follows the mesh of the weakest subscribed shard":
    ## A connected peer outside the mesh of a shard does not forward the
    ## messages of that shard, and they come late. So one shard with too few
    ## mesh peers must keep the node below the `Connected` status, also when
    ## the node has `dLow` connected peers.
    const OtherShard = PubsubTopic("/waku/2/rs/0/1")

    let nodeA = await startRelayNode()
    var peers: seq[WakuNode]
    defer:
      for peer in peers:
        await peer.stop()
      await nodeA.stop()

    let dLow = nodeA.wakuRelay.parameters.dLow
    let monitorA = NodeHealthMonitor.new(nodeA)
    var lastStatus = ConnectionStatus.Disconnected
    var connected = newFuture[void]("connected")
    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
      if status == ConnectionStatus.Connected and not connected.finished():
        connected.complete()
    monitorA.startHealthMonitor().expect("Health monitor failed to start")
    defer:
      await monitorA.stopHealthMonitor()

    ## Given `dLow` peers on the default shard and one peer on the other shard
    nodeA.subscribeShard(DefaultPubsubTopic)
    nodeA.subscribeShard(OtherShard)
    for i in 0 .. dLow:
      peers.add(await startRelayNode())
      peers[i].subscribeShard(if i < dLow: DefaultPubsubTopic else: OtherShard)
    await nodeA.connectToNodes(peers.mapIt(it.switch.peerInfo.toRemotePeerInfo()))

    ## Then the other shard keeps node A below the `Connected` status
    checkUntilTimeout:
      nodeA.meshSize(DefaultPubsubTopic) >= dLow
      nodeA.meshSize(OtherShard) == 1
      lastStatus == ConnectionStatus.PartiallyConnected
    let connectedEarly = await connected.withTimeout(FUTURE_TIMEOUT)
    check not connectedEarly

    # `withTimeout` cancels the future at the timeout.
    connected = newFuture[void]("connected")

    ## When `dLow - 1` peers of the default shard also subscribe to the other shard
    for i in 0 ..< dLow - 1:
      peers[i].subscribeShard(OtherShard)

    ## Then node A has the `Connected` status
    let gotConnected = await connected.withTimeout(FUTURE_TIMEOUT_LONG)
    check:
      gotConnected
      nodeA.meshSize(OtherShard) >= dLow

  asyncTest "Core status follows a mesh peer that this node grafts in a heartbeat":
    ## The status depends on the mesh, and libp2p has no event for a mesh
    ## change. A peer does not reply to a GRAFT that it accepts. So when this
    ## node grafts a peer, its own GRAFT must wake the health monitor.
    let nodeA = await startRelayNode()
    let nodeB = await startRelayNode()
    defer:
      await nodeB.stop()
      await nodeA.stop()

    # Node B never sends a GRAFT, so no GRAFT comes in to wake node A.
    nodeB.wakuRelay.parameters.d = 0
    nodeB.wakuRelay.parameters.dLow = 0
    nodeB.wakuRelay.parameters.dOut = 0
    # Node A grafts a peer at once when a subscription comes in, and that
    # message also wakes the health monitor. So node A grafts no peer until
    # the test lets it.
    let d = nodeA.wakuRelay.parameters.d
    nodeA.wakuRelay.parameters.d = 0
    # Node B outside the mesh already makes node A `PartiallyConnected`, so only
    # a mesh peer can make it `Connected`.
    nodeA.wakuRelay.parameters.dLow = 1

    let monitorA = NodeHealthMonitor.new(nodeA)
    var lastStatus = ConnectionStatus.Disconnected
    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
    monitorA.startHealthMonitor().expect("Health monitor failed to start")
    defer:
      await monitorA.stopHealthMonitor()

    ## Given node B on the shard of node A, but not in its mesh
    nodeA.subscribeShard(DefaultPubsubTopic)
    nodeB.subscribeShard(DefaultPubsubTopic)
    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      lastStatus == ConnectionStatus.PartiallyConnected
    check nodeA.meshSize(DefaultPubsubTopic) == 0

    ## When node A grafts node B in its next heartbeat
    nodeA.wakuRelay.parameters.d = d

    ## Then node A has the `Connected` status
    checkUntilTimeout:
      nodeA.meshSize(DefaultPubsubTopic) == 1
      lastStatus == ConnectionStatus.Connected

  asyncTest "Core and shard status ignore a peer that refuses the GRAFT of this node":
    ## Gossipsub adds a peer to the mesh when it sends the GRAFT, and a peer with
    ## a full mesh refuses it one round trip later. The status must not go up and
    ## down at each of these attempts.
    let nodeA = await startRelayNode()
    let nodeB = await startRelayNode()
    let nodeC = await startPeerOutsideMesh()
    defer:
      await nodeC.stop()
      await nodeB.stop()
      await nodeA.stop()

    # One mesh peer makes node A `Connected`, so a GRAFT counted too early shows.
    nodeA.wakuRelay.parameters.dLow = 1
    # Node B never sends a GRAFT.
    nodeB.wakuRelay.parameters.d = 0
    nodeB.wakuRelay.parameters.dLow = 0
    nodeB.wakuRelay.parameters.dOut = 0

    let monitorA = NodeHealthMonitor.new(nodeA)
    var statuses: seq[ConnectionStatus]
    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      statuses.add(status)
    monitorA.startHealthMonitor().expect("Health monitor failed to start")
    defer:
      await monitorA.stopHealthMonitor()

    var shardHealths: seq[TopicHealth]
    let shardListener = EventShardTopicHealthChange
      .listen(
        nodeA.brokerCtx,
        proc(evt: EventShardTopicHealthChange): Future[void] {.async: (raises: []).} =
          shardHealths.add(evt.health),
      )
      .expect("Failed to listen for shard health")
    defer:
      await EventShardTopicHealthChange.dropListener(nodeA.brokerCtx, shardListener)

    ## Given node B in the mesh of node A, by a GRAFT of node A, and node C on
    ## the shard outside the mesh
    nodeA.subscribeShard(DefaultPubsubTopic)
    nodeB.subscribeShard(DefaultPubsubTopic)
    nodeC.subscribeShard(DefaultPubsubTopic)
    await nodeA.connectToNodes(
      @[
        nodeB.switch.peerInfo.toRemotePeerInfo(),
        nodeC.switch.peerInfo.toRemotePeerInfo(),
      ]
    )
    checkUntilTimeout:
      nodeA.wakuRelay.getNumConnectedPeers(DefaultPubsubTopic).get(0) == 2
      nodeA.wakuRelay.getPeersInMesh(DefaultPubsubTopic).get(@[]) ==
        @[nodeB.switch.peerInfo.peerId]

    ## When node B leaves the mesh as late as the PRUNE of a distant peer
    # On localhost a PRUNE comes before the health loop runs, which hides the case.
    await sleepAsync(500.milliseconds)
    nodeB.unsubscribe((kind: PubsubUnsub, topic: DefaultPubsubTopic)).expect(
      "Failed to unsubscribe"
    )
    checkUntilTimeout:
      nodeA.meshSize(DefaultPubsubTopic) == 0
    await sleepAsync(GraftRefusalWindow)

    ## Then node A never counts node B: its status and shard health stay at the
    ## level node C gives
    check:
      statuses == @[ConnectionStatus.PartiallyConnected]
      shardHealths == @[TopicHealth.MINIMALLY_HEALTHY]

  asyncTest "Core status waits longer for a peer that refused late before":
    ## No wait covers every link, as a peer that accepts a GRAFT sends nothing.
    ## A peer that refused after the wait causes one short false status, and its
    ## next refusal as late must cause none.
    let nodeA = await startRelayNode()
    let nodeB = await startRelayNode()
    let nodeC = await startPeerOutsideMesh()
    defer:
      await nodeC.stop()
      await nodeB.stop()
      await nodeA.stop()

    # One mesh peer makes node A `Connected`, so a GRAFT counted too early shows.
    nodeA.wakuRelay.parameters.dLow = 1
    # Node B never sends a GRAFT.
    nodeB.wakuRelay.parameters.d = 0
    nodeB.wakuRelay.parameters.dLow = 0
    nodeB.wakuRelay.parameters.dOut = 0

    let monitorA = NodeHealthMonitor.new(nodeA)
    var statuses: seq[ConnectionStatus]
    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      statuses.add(status)
    monitorA.startHealthMonitor().expect("Health monitor failed to start")
    defer:
      await monitorA.stopHealthMonitor()

    const LateRefusal = GraftRefusalWindow + 500.milliseconds
    proc refuseLate() {.async.} =
      ## Node B leaves the mesh of node A with a PRUNE after the default wait.
      checkUntilTimeoutCustom(20.seconds, 20.milliseconds):
        nodeA.wakuRelay.getNumConnectedPeers(DefaultPubsubTopic).get(0) == 2
        nodeA.wakuRelay.getPeersInMesh(DefaultPubsubTopic).get(@[]) ==
          @[nodeB.switch.peerInfo.peerId]
      await sleepAsync(LateRefusal)
      nodeB.unsubscribe((kind: PubsubUnsub, topic: DefaultPubsubTopic)).expect(
        "Failed to unsubscribe"
      )
      checkUntilTimeout:
        nodeA.meshSize(DefaultPubsubTopic) == 0

    ## Given node B refused a GRAFT of node A after the default wait, with node C
    ## on the shard outside the mesh
    nodeA.subscribeShard(DefaultPubsubTopic)
    nodeB.subscribeShard(DefaultPubsubTopic)
    nodeC.subscribeShard(DefaultPubsubTopic)
    await nodeA.connectToNodes(
      @[
        nodeB.switch.peerInfo.toRemotePeerInfo(),
        nodeC.switch.peerInfo.toRemotePeerInfo(),
      ]
    )
    await refuseLate()
    checkUntilTimeout:
      statuses ==
        @[
          ConnectionStatus.PartiallyConnected, ConnectionStatus.Connected,
          ConnectionStatus.PartiallyConnected,
        ]
    check nodeA.wakuRelay.graftRefusalWindow(nodeB.switch.peerInfo.peerId) >=
      LateRefusal * 2

    ## When node B refuses as late again
    nodeB.subscribeShard(DefaultPubsubTopic)
    await refuseLate()
    await sleepAsync(LateRefusal * 2)

    ## Then the status of node A does not change again
    check statuses.len == 3

  asyncTest "Core status and shard health count a peer on the shard outside the mesh":
    ## Outside the mesh, a peer on the shard still gossips its messages to the
    ## node and takes its flood published messages.
    const OtherShard = PubsubTopic("/waku/2/rs/0/1")
    let nodeA = await startRelayNode()
    let nodeB = await startPeerOutsideMesh()
    defer:
      await nodeB.stop()
      await nodeA.stop()

    let monitorA = NodeHealthMonitor.new(nodeA)
    var lastStatus = ConnectionStatus.Disconnected
    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
    monitorA.startHealthMonitor().expect("Health monitor failed to start")
    defer:
      await monitorA.stopHealthMonitor()

    ## Given node B on the first of the two shards of node A, outside its mesh
    nodeA.subscribeShard(DefaultPubsubTopic)
    nodeA.subscribeShard(OtherShard)
    nodeB.subscribeShard(DefaultPubsubTopic)
    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      nodeA.wakuRelay.topicsHealth.getOrDefault(DefaultPubsubTopic) ==
        TopicHealth.MINIMALLY_HEALTHY

    ## Then the other shard, with no peer, keeps node A `Disconnected`
    check:
      nodeA.meshSize(DefaultPubsubTopic) == 0
      nodeA.wakuRelay.topicsHealth.getOrDefault(OtherShard) == TopicHealth.UNHEALTHY
      lastStatus == ConnectionStatus.Disconnected

    ## When node B joins the other shard
    nodeB.subscribeShard(OtherShard)

    ## Then node A is `PartiallyConnected` with no mesh peer
    checkUntilTimeout:
      lastStatus == ConnectionStatus.PartiallyConnected
      nodeA.wakuRelay.topicsHealth.getOrDefault(OtherShard) ==
        TopicHealth.MINIMALLY_HEALTHY
    check nodeA.meshSize(OtherShard) == 0

    ## When node B leaves the first shard
    nodeB.unsubscribe((kind: PubsubUnsub, topic: DefaultPubsubTopic)).expect(
      "Failed to unsubscribe"
    )

    ## Then node A is `Disconnected` again
    checkUntilTimeout:
      lastStatus == ConnectionStatus.Disconnected
      nodeA.wakuRelay.topicsHealth.getOrDefault(DefaultPubsubTopic) ==
        TopicHealth.UNHEALTHY

  asyncTest "Core status counts a peer grafted before the health monitor starts":
    ## A node can graft its peers before its health monitor runs. The status must
    ## still count them once they can no longer refuse, with no other event.
    let nodeA = await startRelayNode()
    let nodeB = await startRelayNode()
    defer:
      await nodeB.stop()
      await nodeA.stop()

    # Node B outside the mesh already makes node A `PartiallyConnected`, so only
    # a mesh peer can make it `Connected`.
    nodeA.wakuRelay.parameters.dLow = 1
    # Node B never sends a GRAFT, so node A grafts it and has to wait for it.
    nodeB.wakuRelay.parameters.d = 0
    nodeB.wakuRelay.parameters.dLow = 0
    nodeB.wakuRelay.parameters.dOut = 0

    ## Given node B in the mesh of node A before the health monitor starts
    nodeA.subscribeShard(DefaultPubsubTopic)
    nodeB.subscribeShard(DefaultPubsubTopic)
    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      nodeA.meshSize(DefaultPubsubTopic) == 1

    ## When the health monitor starts
    let monitorA = NodeHealthMonitor.new(nodeA)
    var lastStatus = ConnectionStatus.Disconnected
    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
    monitorA.startHealthMonitor().expect("Health monitor failed to start")
    defer:
      await monitorA.stopHealthMonitor()

    ## Then node A has the `Connected` status
    checkUntilTimeout:
      lastStatus == ConnectionStatus.Connected

  asyncTest "Edge (light client) health update":
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      let nodeAKey = generateSecp256k1Key()
      nodeA = newTestWakuNode(nodeAKey, parseIpAddress("127.0.0.1"), Port(0))
      nodeA.mountLightpushClient()
      await nodeA.mountFilterClient()
      nodeA.mountStoreClient()
      require nodeA.mountAutoSharding(1, 8).isOk
      nodeA.mountMetadata(1, @[0'u16]).expect("Node A failed to mount metadata")
      await nodeA.start()

    # MessagingClient now depends on the Waku kernel, not the raw node. Only
    # `waku.node` is read on the messaging path; `conf`/`stateInfo` are supplied
    # solely to satisfy Waku's {.requiresInit.} fields.
    let waku = Waku(
      node: nodeA,
      conf: defaultTestKernelConf(),
      stateInfo: WakuStateInfo.init(nodeA, defaultTestKernelConf()),
    )
    let ds = MessagingClient.new(MessagingConf(reliability: false), waku).expect(
        "Failed to create MessagingClient"
      )
    ds.start().expect("Failed to start MessagingClient")

    let monitorA = NodeHealthMonitor.new(nodeA)

    var
      lastStatus = ConnectionStatus.Disconnected
      callbackCount = 0
      healthChangeSignal = newAsyncEvent()

    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
      callbackCount.inc()
      healthChangeSignal.fire()

    monitorA.startHealthMonitor().expect("Health monitor failed to start")

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      let nodeBKey = generateSecp256k1Key()
      nodeB = newTestWakuNode(nodeBKey, parseIpAddress("127.0.0.1"), Port(0))
      let driver = newSqliteArchiveDriver()
      nodeB.mountArchive(driver).expect("Node B failed to mount archive")
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      (await nodeB.mountLightpush()).expect("Node B failed to mount lightpush")
      await nodeB.mountFilter()
      await nodeB.mountStore()
      require nodeB.mountAutoSharding(1, 8).isOk
      nodeB.mountMetadata(1, toSeq(0'u16 ..< 8'u16)).expect(
        "Node B failed to mount metadata"
      )
      await nodeB.start()

    var metadataFut = newFuture[void]("waitForMetadata")
    let metadataLis = WakuPeerEvent
      .listen(
        nodeA.brokerCtx,
        proc(evt: WakuPeerEvent): Future[void] {.async: (raises: []), gcsafe.} =
          if not metadataFut.finished and
              evt.kind == WakuPeerEventKind.EventMetadataUpdated:
            metadataFut.complete()
        ,
      )
      .expect("Failed to listen for metadata")

    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])

    let metadataOk = await metadataFut.withTimeout(TestConnectivityTimeLimit)
    await WakuPeerEvent.dropListener(nodeA.brokerCtx, metadataLis)
    require metadataOk

    let connectTimeLimit = Moment.now() + TestConnectivityTimeLimit
    var gotConnected = false

    while Moment.now() < connectTimeLimit:
      if lastStatus == ConnectionStatus.PartiallyConnected:
        gotConnected = true
        break

      if await healthChangeSignal.wait().withTimeout(connectTimeLimit - Moment.now()):
        healthChangeSignal.clear()

    check:
      gotConnected == true
      callbackCount >= 1
      lastStatus == ConnectionStatus.PartiallyConnected

    healthChangeSignal.clear()

    await nodeB.stop()
    await nodeA.disconnectNode(nodeB.switch.peerInfo.toRemotePeerInfo())

    let disconnectTimeLimit = Moment.now() + TestConnectivityTimeLimit
    var gotDisconnected = false

    while Moment.now() < disconnectTimeLimit:
      if lastStatus == ConnectionStatus.Disconnected:
        gotDisconnected = true
        break

      if await healthChangeSignal.wait().withTimeout(disconnectTimeLimit - Moment.now()):
        healthChangeSignal.clear()

    check:
      gotDisconnected == true
      lastStatus == ConnectionStatus.Disconnected

    await monitorA.stopHealthMonitor()
    await ds.stop()
    await nodeA.stop()

  asyncTest "Edge health driven by confirmed filter subscriptions":
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      let nodeAKey = generateSecp256k1Key()
      nodeA = newTestWakuNode(nodeAKey, parseIpAddress("127.0.0.1"), Port(0))
      await nodeA.mountFilterClient()
      nodeA.mountLightpushClient()
      nodeA.mountStoreClient()
      require nodeA.mountAutoSharding(1, 8).isOk
      nodeA.mountMetadata(1, @[0'u16]).expect("Node A failed to mount metadata")
      await nodeA.start()

    # MessagingClient now depends on the Waku kernel, not the raw node. Only
    # `waku.node` is read on the messaging path; `conf`/`stateInfo` are supplied
    # solely to satisfy Waku's {.requiresInit.} fields.
    let waku = Waku(
      node: nodeA,
      conf: defaultTestKernelConf(),
      stateInfo: WakuStateInfo.init(nodeA, defaultTestKernelConf()),
    )
    let ds = MessagingClient.new(MessagingConf(reliability: false), waku).expect(
        "Failed to create MessagingClient"
      )
    ds.start().expect("Failed to start MessagingClient")
    let subMgr = nodeA.subscriptionManager

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      let nodeBKey = generateSecp256k1Key()
      nodeB = newTestWakuNode(nodeBKey, parseIpAddress("127.0.0.1"), Port(0))
      let driver = newSqliteArchiveDriver()
      nodeB.mountArchive(driver).expect("Node B failed to mount archive")
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      (await nodeB.mountLightpush()).expect("Node B failed to mount lightpush")
      await nodeB.mountFilter()
      await nodeB.mountStore()
      require nodeB.mountAutoSharding(1, 8).isOk
      nodeB.mountMetadata(1, toSeq(0'u16 ..< 8'u16)).expect(
        "Node B failed to mount metadata"
      )
      await nodeB.start()

    let monitorA = NodeHealthMonitor.new(nodeA)

    var
      lastStatus = ConnectionStatus.Disconnected
      healthSignal = newAsyncEvent()

    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
      healthSignal.fire()

    monitorA.startHealthMonitor().expect("Health monitor failed to start")

    var metadataFut = newFuture[void]("waitForMetadata")
    let metadataLis = WakuPeerEvent
      .listen(
        nodeA.brokerCtx,
        proc(evt: WakuPeerEvent): Future[void] {.async: (raises: []), gcsafe.} =
          if not metadataFut.finished and
              evt.kind == WakuPeerEventKind.EventMetadataUpdated:
            metadataFut.complete()
        ,
      )
      .expect("Failed to listen for metadata")

    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])

    let metadataOk = await metadataFut.withTimeout(TestConnectivityTimeLimit)
    await WakuPeerEvent.dropListener(nodeA.brokerCtx, metadataLis)
    require metadataOk

    var deadline = Moment.now() + TestConnectivityTimeLimit
    while Moment.now() < deadline:
      if lastStatus == ConnectionStatus.PartiallyConnected:
        break
      if await healthSignal.wait().withTimeout(deadline - Moment.now()):
        healthSignal.clear()

    check lastStatus == ConnectionStatus.PartiallyConnected

    var shardHealthFut = newFuture[EventShardTopicHealthChange]("waitForShardHealth")

    let shardHealthLis = EventShardTopicHealthChange
      .listen(
        nodeA.brokerCtx,
        proc(
            evt: EventShardTopicHealthChange
        ): Future[void] {.async: (raises: []), gcsafe.} =
          if not shardHealthFut.finished and (
            evt.health == TopicHealth.MINIMALLY_HEALTHY or
            evt.health == TopicHealth.SUFFICIENTLY_HEALTHY
          ):
            shardHealthFut.complete(evt)
        ,
      )
      .expect("Failed to listen for shard health")

    let contentTopic = ContentTopic("/waku/2/default-content/proto")
    subMgr.subscribe(contentTopic).expect("Failed to subscribe")

    let shardHealthOk = await shardHealthFut.withTimeout(TestConnectivityTimeLimit)
    await EventShardTopicHealthChange.dropListener(nodeA.brokerCtx, shardHealthLis)

    check shardHealthOk == true
    check nodeA.subscriptionManager.edgeFilterSubStates.len > 0

    healthSignal.clear()
    deadline = Moment.now() + TestConnectivityTimeLimit
    while Moment.now() < deadline:
      if lastStatus == ConnectionStatus.PartiallyConnected:
        break
      if await healthSignal.wait().withTimeout(deadline - Moment.now()):
        healthSignal.clear()

    check lastStatus == ConnectionStatus.PartiallyConnected

    await ds.stop()
    await monitorA.stopHealthMonitor()
    await nodeB.stop()
    await nodeA.stop()

  asyncTest "Edge reports the shard health at each content topic subscribe":
    ## A listener that comes late gets no health event until the health of a
    ## shard changes. So each new content topic reports the health of its shard.
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      let nodeAKey = generateSecp256k1Key()
      nodeA = newTestWakuNode(nodeAKey, parseIpAddress("127.0.0.1"), Port(0))
      await nodeA.mountFilterClient()
      check nodeA.mountAutoSharding(1, 1).isOk
      nodeA.mountMetadata(1, @[0'u16]).expect("Node A failed to mount metadata")
      nodeA.subscriptionManager.edgeFilterSubLoopDebounce = 50.milliseconds
      await nodeA.start()
    defer:
      await nodeA.stop()

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      let nodeBKey = generateSecp256k1Key()
      nodeB = newTestWakuNode(nodeBKey, parseIpAddress("127.0.0.1"), Port(0))
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.mountFilter()
      check nodeB.mountAutoSharding(1, 1).isOk
      nodeB.mountMetadata(1, @[0'u16]).expect("Node B failed to mount metadata")
      await nodeB.start()
    defer:
      await nodeB.stop()

    var healths: seq[TopicHealth]
    let shardHealthLis = EventShardTopicHealthChange
      .listen(
        nodeA.brokerCtx,
        proc(
            evt: EventShardTopicHealthChange
        ): Future[void] {.async: (raises: []), gcsafe.} =
          healths.add(evt.health),
      )
      .expect("Failed to listen for shard health")
    defer:
      await EventShardTopicHealthChange.dropListener(nodeA.brokerCtx, shardHealthLis)

    let peerB = nodeB.switch.peerInfo.toRemotePeerInfo()
    await nodeA.connectToNodes(@[peerB])
    checkUntilTimeout:
      nodeA.switch.peerStore.hasShard(peerB.peerId, 1, 0)

    # The edge has no filter peer for the shard yet, so the subscribe reports
    # UNHEALTHY. Node B then confirms the subscription.
    nodeA.subscriptionManager
      .subscribe(ContentTopic("/waku/2/default-content/proto"))
      .expect("Failed to subscribe")
    checkUntilTimeout:
      healths == @[TopicHealth.UNHEALTHY, TopicHealth.MINIMALLY_HEALTHY]

    # A module that shares the node can subscribe its own content topic on the
    # same shard, and it must also get the health.
    nodeA.subscriptionManager
      .subscribe(ContentTopic("/waku/2/other-content/proto"))
      .expect("Failed to subscribe")
    checkUntilTimeout:
      healths ==
        @[
          TopicHealth.UNHEALTHY, TopicHealth.MINIMALLY_HEALTHY,
          TopicHealth.MINIMALLY_HEALTHY,
        ]
    check nodeA.subscriptionManager.edgeFilterPeerCount(PubsubTopic("/waku/2/rs/1/0")) ==
      1

  asyncTest "Edge reports UNHEALTHY for its shard at stop":
    ## A stopped edge has no filter peer. The relay reports UNHEALTHY for each
    ## shard at its stop, and the edge must do the same.
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      let nodeAKey = generateSecp256k1Key()
      nodeA = newTestWakuNode(nodeAKey, parseIpAddress("127.0.0.1"), Port(0))
      await nodeA.mountFilterClient()
      check nodeA.mountAutoSharding(1, 1).isOk
      nodeA.mountMetadata(1, @[0'u16]).expect("Node A failed to mount metadata")
      nodeA.subscriptionManager.edgeFilterSubLoopDebounce = 50.milliseconds
      await nodeA.start()

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      let nodeBKey = generateSecp256k1Key()
      nodeB = newTestWakuNode(nodeBKey, parseIpAddress("127.0.0.1"), Port(0))
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.mountFilter()
      check nodeB.mountAutoSharding(1, 1).isOk
      nodeB.mountMetadata(1, @[0'u16]).expect("Node B failed to mount metadata")
      await nodeB.start()
    defer:
      await nodeB.stop()

    var healths: seq[TopicHealth]
    let shardHealthLis = EventShardTopicHealthChange
      .listen(
        nodeA.brokerCtx,
        proc(
            evt: EventShardTopicHealthChange
        ): Future[void] {.async: (raises: []), gcsafe.} =
          healths.add(evt.health),
      )
      .expect("Failed to listen for shard health")
    defer:
      await EventShardTopicHealthChange.dropListener(nodeA.brokerCtx, shardHealthLis)

    let shard = PubsubTopic("/waku/2/rs/1/0")
    let peerB = nodeB.switch.peerInfo.toRemotePeerInfo()
    await nodeA.connectToNodes(@[peerB])
    nodeA.subscriptionManager
      .subscribe(ContentTopic("/waku/2/default-content/proto"))
      .expect("Failed to subscribe")
    checkUntilTimeout:
      TopicHealth.MINIMALLY_HEALTHY in healths

    # The edge reads its stored health again after a restart, so the stop
    # must also store UNHEALTHY. A restart must try the configured filter peer
    # again, so the stop must also reset its failed tries.
    nodeA.subscriptionManager.edgeFilterSubStates[shard].staticFilterPeerTries = 1
    let reportedBeforeStop = healths.len
    await nodeA.stop()
    checkUntilTimeout:
      healths.len == reportedBeforeStop + 1
      healths[^1] == TopicHealth.UNHEALTHY
    check:
      nodeA.subscriptionManager.edgeFilterPeerCount(shard) == 0
      nodeA.subscriptionManager.edgeFilterSubStates[shard].currentHealth ==
        TopicHealth.UNHEALTHY
      nodeA.subscriptionManager.edgeFilterSubStates[shard].staticFilterPeerTries == 0

  asyncTest "Edge reports Filter Client READY for a shard no peer serves":
    # TODO: logos-delivery#4590
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      let nodeAKey = generateSecp256k1Key()
      nodeA = newTestWakuNode(nodeAKey, parseIpAddress("127.0.0.1"), Port(0))
      await nodeA.mountFilterClient()
      check nodeA.mountAutoSharding(1, 8).isOk
      nodeA.mountMetadata(1, @[0'u16]).expect("Node A failed to mount metadata")
      await nodeA.start()
    defer:
      await nodeA.stop()

    let monitorA = NodeHealthMonitor.new(nodeA)
    monitorA.startHealthMonitor().expect("Health monitor failed to start")
    defer:
      await monitorA.stopHealthMonitor()

    let contentTopic = ContentTopic("/waku/2/default-content/proto")
    let shard = PubsubTopic("/waku/2/rs/1/1")
    nodeA.subscriptionManager.subscribe(contentTopic).expect("Failed to subscribe")

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      let nodeBKey = generateSecp256k1Key()
      nodeB = newTestWakuNode(nodeBKey, parseIpAddress("127.0.0.1"), Port(0))
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.mountFilter()
      check nodeB.mountAutoSharding(1, 8).isOk
      # Node B serves shard 0 only, and the content topic is on shard 1.
      nodeB.mountMetadata(1, @[0'u16]).expect("Node B failed to mount metadata")
      await nodeB.start()
    defer:
      await nodeB.stop()

    let peerB = nodeB.switch.peerInfo.toRemotePeerInfo()
    await nodeA.connectToNodes(@[peerB])

    checkUntilTimeout:
      nodeA.switch.peerStore.hasShard(peerB.peerId, 1, 0)
      monitorA.reportedProtocolHealth(FilterClientProtocol).health == HealthStatus.READY

    check:
      nodeA.subscriptionManager.isContentSubscribed(shard, contentTopic)
      nodeA.peerManager.selectPeers(WakuFilterSubscribeCodec, Opt.some(shard)).len == 0
      nodeA.subscriptionManager.edgeFilterPeerCount(shard) == 0

  asyncTest "protocol health changes are published, identify included":
    ## The Store client is READY once the peer's identify lists Store. libp2p
    ## completes identify after the connection event.
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      nodeA =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeA.mountRelay()).expect("Node A failed to mount Relay")
      nodeA.mountStoreClient()
      await nodeA.start()
    defer:
      await nodeA.stop()

    let monitorA = NodeHealthMonitor.new(nodeA)
    var seen: seq[ProtocolHealth]
    var identified = 0
    let changed = newAsyncEvent()
    let onHealth = proc(
        evt: EventProtocolHealthChange
    ): Future[void] {.async: (raises: []), gcsafe.} =
      seen.add(evt.protocolHealth)
      changed.fire()
    let healthListener = EventProtocolHealthChange
      .listen(nodeA.brokerCtx, onHealth)
      .expect("listen to protocol health")
    defer:
      await EventProtocolHealthChange.dropListener(nodeA.brokerCtx, healthListener)
    let onPeerEvent = proc(
        evt: WakuPeerEvent
    ): Future[void] {.async: (raises: []), gcsafe.} =
      if evt.kind == WakuPeerEventKind.EventIdentified:
        inc identified
    let peerListener =
      WakuPeerEvent.listen(nodeA.brokerCtx, onPeerEvent).expect("listen to peer events")
    defer:
      await WakuPeerEvent.dropListener(nodeA.brokerCtx, peerListener)
    monitorA.startHealthMonitor().expect("Health monitor failed to start")
    defer:
      await monitorA.stopHealthMonitor()

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      nodeB =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      nodeB.mountArchive(newSqliteArchiveDriver()).expect(
        "Node B failed to mount archive"
      )
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.mountStore()
      await nodeB.start()
    var nodeBStopped = false
    defer:
      if not nodeBStopped:
        await nodeB.stop()

    proc dummyHandler(topic: PubsubTopic, msg: WakuMessage): Future[void] {.async.} =
      discard

    nodeA.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node A failed to subscribe"
    )
    nodeB.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node B failed to subscribe"
    )
    let peerB = nodeB.switch.peerInfo.toRemotePeerInfo()
    await nodeA.connectToNodes(@[peerB])

    proc lastReported(kind: WakuProtocol): Opt[HealthStatus] =
      for i in countdown(seen.high, 0):
        if seen[i].protocol == $kind:
          return Opt.some(seen[i].health)
      return Opt.none(HealthStatus)

    var deadline = Moment.now() + TestConnectivityTimeLimit
    while Moment.now() < deadline and (
      lastReported(RelayProtocol) != Opt.some(HealthStatus.READY) or
      lastReported(StoreClientProtocol) != Opt.some(HealthStatus.READY)
    )
    :
      if await changed.wait().withTimeout(deadline - Moment.now()):
        changed.clear()

    check:
      lastReported(RelayProtocol) == Opt.some(HealthStatus.READY)
      lastReported(StoreClientProtocol) == Opt.some(HealthStatus.READY)
      identified >= 1
      # identify does not touch the connection book
      nodeA.switch.peerStore[ConnectionBook][peerB.peerId] == Connectedness.Connected

    await nodeB.stop()
    nodeBStopped = true
    await nodeA.disconnectNode(peerB)

    deadline = Moment.now() + TestConnectivityTimeLimit
    while Moment.now() < deadline and
        lastReported(RelayProtocol) != Opt.some(HealthStatus.NOT_READY):
      if await changed.wait().withTimeout(deadline - Moment.now()):
        changed.clear()

    check lastReported(RelayProtocol) == Opt.some(HealthStatus.NOT_READY)

  asyncTest "store client strength counts only the exclusive store peers":
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      nodeA =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      nodeA.mountStoreClient()
      await nodeA.start()
    defer:
      await nodeA.stop()

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      nodeB =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      nodeB.mountArchive(newSqliteArchiveDriver()).expect(
        "Node B failed to mount archive"
      )
      await nodeB.mountStore()
      await nodeB.start()
    defer:
      await nodeB.stop()

    let peerB = nodeB.switch.peerInfo.toRemotePeerInfo()
    await nodeA.connectToNodes(@[peerB])
    let pm = nodeA.peerManager
    let deadline = Moment.now() + TestConnectivityTimeLimit
    while Moment.now() < deadline and pm.getCapablePeersCount(WakuStoreCodec) == 0:
      await sleepAsync(50.milliseconds)
    require pm.getCapablePeersCount(WakuStoreCodec) == 1

    pm.setExclusivePeers(WakuStoreCodec, @[])
    check:
      pm.getSelectablePeersCount(WakuStoreCodec) == 0
      pm.getCapablePeersCount(WakuStoreCodec) == 1

    pm.setExclusivePeers(WakuStoreCodec, @[peerB])
    check pm.getSelectablePeersCount(WakuStoreCodec) == 1

proc mixPeerInfo(port: int, lightpush = false): RemotePeerInfo =
  let peerId = PeerId.init(generateSecp256k1Key()).tryGet()
  let keyPair = generateKeyPair().expect("mix key pair")
  return RemotePeerInfo.init(
    peerId,
    @[MultiAddress.init("/ip4/127.0.0.1/tcp/" & $port).tryGet()],
    protocols = (if lightpush: @[WakuLightPushCodec] else: @[]),
    mixPubKey = Opt.some(keyPair.publicKey),
  )

proc addMixPeer(node: WakuNode, port: int, lightpush = false) =
  ## The mix pool counts a peer with a mix key, an address that mix routes and a
  ## known secp256k1 key.
  node.peerManager.addTestMixPeer(mixPeerInfo(port, lightpush))

proc mountTestMix(node: WakuNode) {.async.} =
  let (mixPrivKey, _) = generateKeyPair().expect("mix key pair")
  (await node.mountMix(DefaultClusterId, mixPrivKey, @[], allowAllAddresses = true)).expect(
    "failed to mount mix"
  )

suite "Health Monitor - mix readiness":
  asyncTest "Mix health follows the pool size":
    var node: WakuNode
    lockNewGlobalBrokerContext:
      node =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))

    let monitor = NodeHealthMonitor.new(node)
    check monitor.getSyncProtocolHealthInfo(MixProtocol).health ==
      HealthStatus.NOT_MOUNTED

    await node.mountTestMix()

    let shortPool = monitor.getSyncProtocolHealthInfo(MixProtocol)
    check:
      shortPool.health == HealthStatus.NOT_READY
      shortPool.desc.isSome()

    for i in 0 ..< MinMixPoolSize:
      node.addMixPeer(61000 + i)

    # Large enough, but no member can be the lightpush exit.
    check monitor.getSyncProtocolHealthInfo(MixProtocol).health == HealthStatus.NOT_READY

    node.addMixPeer(61100, lightpush = true)
    check monitor.getSyncProtocolHealthInfo(MixProtocol).health == HealthStatus.READY

  asyncTest "Mix health accepts the slotted lightpush peer as exit":
    var node: WakuNode
    lockNewGlobalBrokerContext:
      node =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
    await node.mountTestMix()
    let monitor = NodeHealthMonitor.new(node)

    for i in 0 ..< MinMixPoolSize - 1:
      node.addMixPeer(63000 + i)
    # Not identified yet, so the codec is not in its ProtoBook.
    let slottedPeer = mixPeerInfo(63100)
    node.peerManager.addTestMixPeer(slottedPeer)
    node.peerManager.addServicePeer(slottedPeer, WakuLightPushCodec)

    check monitor.getSyncProtocolHealthInfo(MixProtocol).health == HealthStatus.READY

  asyncTest "Required mix keeps the status Disconnected while the pool is short":
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      nodeA =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeA.mountRelay()).expect("Node A failed to mount Relay")
      await nodeA.mountTestMix()
      await nodeA.start()

    let monitorA = NodeHealthMonitor.new(nodeA)
    monitorA.adjustConnectionStatus = requireMixReady

    var
      lastStatus = ConnectionStatus.Disconnected
      healthChangeSignal = newAsyncEvent()

    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
      healthChangeSignal.fire()

    monitorA.startHealthMonitor().expect("Health monitor failed to start")

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      nodeB =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.start()

    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])

    proc dummyHandler(topic: PubsubTopic, msg: WakuMessage): Future[void] {.async.} =
      discard

    nodeA.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node A failed to subscribe"
    )
    nodeB.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node B failed to subscribe"
    )

    let deadline = Moment.now() + TestConnectivityTimeLimit
    while Moment.now() < deadline:
      if await healthChangeSignal.wait().withTimeout(deadline - Moment.now()):
        healthChangeSignal.clear()

    check:
      # relay is up, so only the mix gate can be holding the status down
      monitorA.getSyncProtocolHealthInfo(RelayProtocol).health == HealthStatus.READY
      lastStatus == ConnectionStatus.Disconnected

    await monitorA.stopHealthMonitor()
    await nodeB.stop()
    await nodeA.stop()

  asyncTest "Mix health follows the reply address of the node":
    ## A change of the reply address makes no peer event and changes no mix key.
    var node: WakuNode
    lockNewGlobalBrokerContext:
      node = newTestWakuNode(
        generateSecp256k1Key(), parseIpAddress("0.0.0.0"), Port(0), quicEnabled = false
      )
      await node.mountTestMix()
      await node.start()
    for i in 0 ..< MinMixPoolSize:
      node.addMixPeer(62500 + i, lightpush = true)

    let monitor = NodeHealthMonitor.new(node)
    monitor.startHealthMonitor().expect("Health monitor failed to start")
    proc mixHealth(): HealthStatus =
      return monitor.reportedProtocolHealth(WakuProtocol.MixProtocol).health

    checkUntilTimeout:
      mixHealth() == HealthStatus.READY

    # Mix cannot encode a name.
    let peerInfo = node.switch.peerInfo
    let addrs = peerInfo.addrs
    peerInfo.addrs = @[MultiAddress.init("/dns4/node.test/tcp/30303").tryGet()]
    peerInfo.notifyObservers()
    check not node.wakuMix.selfHopUsable()
    checkUntilTimeout:
      mixHealth() == HealthStatus.NOT_READY

    peerInfo.addrs = addrs
    peerInfo.notifyObservers()
    check node.wakuMix.selfHopUsable()
    checkUntilTimeout:
      mixHealth() == HealthStatus.READY

    await monitor.stopHealthMonitor()
    await node.stop()

  asyncTest "startHealthMonitor initializes healthUpdateEvent before listeners":
    var node: WakuNode
    lockNewGlobalBrokerContext:
      node = newTestWakuNode(
        generateSecp256k1Key(),
        parseIpAddress("127.0.0.1"),
        Port(0),
        quicEnabled = false,
      )
      await node.start()
    defer:
      await node.stop()
    let monitor = NodeHealthMonitor.new(node)
    let started = monitor.startHealthMonitor()
    require started.isOk()
    # Emitting right after start must never hit a nil healthUpdateEvent.
    MixSelfHopChangedEvent.emit(node.brokerCtx, MixSelfHopChangedEvent(usable: false))
    await monitor.stopHealthMonitor()

  asyncTest "Required mix status follows the Mix RLN membership":
    ## The send path refuses mix without a usable membership, so a `Required`
    ## node without one cannot send, and no other event tells the health loop.
    var state = "pending"
    let call = proc(
        methodName: string, args: JsonNode
    ): Future[Result[JsonNode, string]] {.async: (raises: [CancelledError]).} =
      return ok(%*{"state": state})

    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      nodeA =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeA.mountRelay()).expect("Node A failed to mount Relay")
      await nodeA.mountTestMix()
      await nodeA.start()
    nodeA.wakuMixRln = ModuleRlnProtection
      .new(
        ModuleRlnConfig(
          registryId: "logos:local:mix",
          rlnIdentifierHex: repeat("ab", 32),
          epochSeconds: 10,
          maxEpochGap: 3,
          metadataTopic: "/test/1/mix-rln-metadata/proto",
        ),
        call,
      )
      .expect("a valid Mix RLN config")
    for i in 0 ..< MinMixPoolSize:
      nodeA.addMixPeer(64000 + i, lightpush = true)

    let monitorA = NodeHealthMonitor.new(nodeA)
    monitorA.adjustConnectionStatus = requireMixReady

    var
      lastStatus = ConnectionStatus.Disconnected
      healthChangeSignal = newAsyncEvent()

    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
      healthChangeSignal.fire()

    monitorA.startHealthMonitor().expect("Health monitor failed to start")

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      nodeB =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.start()

    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])

    proc dummyHandler(topic: PubsubTopic, msg: WakuMessage): Future[void] {.async.} =
      discard

    nodeA.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node A failed to subscribe"
    )
    nodeB.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node B failed to subscribe"
    )

    proc waitForStatus(expected: ConnectionStatus): Future[bool] {.async.} =
      let deadline = Moment.now() + TestConnectivityTimeLimit
      while lastStatus != expected and Moment.now() < deadline:
        if await healthChangeSignal.wait().withTimeout(deadline - Moment.now()):
          healthChangeSignal.clear()
      return lastStatus == expected

    let relayDeadline = Moment.now() + TestConnectivityTimeLimit
    while monitorA.getSyncProtocolHealthInfo(RelayProtocol).health != HealthStatus.READY and
        Moment.now() < relayDeadline:
      await sleepAsync(100.milliseconds)

    # Let the relay mesh go quiet, so that only a membership change can trigger
    # the next health recomputation.
    await sleepAsync(1.seconds)
    check:
      monitorA.getSyncProtocolHealthInfo(RelayProtocol).health == HealthStatus.READY
      monitorA.getSyncProtocolHealthInfo(MixProtocol).health == HealthStatus.NOT_READY
      lastStatus == ConnectionStatus.Disconnected

    state = "active"
    await nodeA.refreshMixMembership()
    check await waitForStatus(ConnectionStatus.PartiallyConnected)

    state = "expired"
    await nodeA.refreshMixMembership()
    check await waitForStatus(ConnectionStatus.Disconnected)

    await monitorA.stopHealthMonitor()
    await nodeB.stop()
    await nodeA.stop()

  asyncTest "Required mix status follows the pool as it fills and drains":
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      nodeA =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeA.mountRelay()).expect("Node A failed to mount Relay")
      await nodeA.mountTestMix()
      await nodeA.start()

    let monitorA = NodeHealthMonitor.new(nodeA)
    monitorA.adjustConnectionStatus = requireMixReady

    var
      lastStatus = ConnectionStatus.Disconnected
      healthChangeSignal = newAsyncEvent()

    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
      healthChangeSignal.fire()

    monitorA.startHealthMonitor().expect("Health monitor failed to start")

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      nodeB =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.start()

    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])

    proc dummyHandler(topic: PubsubTopic, msg: WakuMessage): Future[void] {.async.} =
      discard

    nodeA.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node A failed to subscribe"
    )
    nodeB.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node B failed to subscribe"
    )

    proc waitForStatus(expected: ConnectionStatus): Future[bool] {.async.} =
      let deadline = Moment.now() + TestConnectivityTimeLimit
      while lastStatus != expected and Moment.now() < deadline:
        if await healthChangeSignal.wait().withTimeout(deadline - Moment.now()):
          healthChangeSignal.clear()
      return lastStatus == expected

    let relayDeadline = Moment.now() + TestConnectivityTimeLimit
    while monitorA.getSyncProtocolHealthInfo(RelayProtocol).health != HealthStatus.READY and
        Moment.now() < relayDeadline:
      await sleepAsync(100.milliseconds)

    # Let the relay mesh go quiet, so that only a pool change can trigger the
    # next health recomputation.
    await sleepAsync(1.seconds)
    check:
      monitorA.getSyncProtocolHealthInfo(RelayProtocol).health == HealthStatus.READY
      lastStatus == ConnectionStatus.Disconnected

    # Discovery adds mix peers to the peer store without any peer event.
    for i in 0 ..< MinMixPoolSize:
      nodeA.addMixPeer(62000 + i, lightpush = true)
    check await waitForStatus(ConnectionStatus.PartiallyConnected)

    # Pruning a single mix peer takes the pool below the minimum again.
    nodeA.peerManager.switch.peerStore.delete(nodeA.wakuMix.nodePool.peerIds()[0])
    check await waitForStatus(ConnectionStatus.Disconnected)

    await monitorA.stopHealthMonitor()
    await nodeB.stop()
    await nodeA.stop()

  asyncTest "Required mix stays Disconnected while the pool's fourth member is unroutable":
    ## The health gate reads the routable count: a fourth peer whose address mix
    ## cannot route leaves the status at `Disconnected`.
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      nodeA =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeA.mountRelay()).expect("Node A failed to mount Relay")
      await nodeA.mountTestMix()
      await nodeA.start()

    let monitorA = NodeHealthMonitor.new(nodeA)
    monitorA.adjustConnectionStatus = requireMixReady

    var
      lastStatus = ConnectionStatus.Disconnected
      healthChangeSignal = newAsyncEvent()

    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
      healthChangeSignal.fire()

    monitorA.startHealthMonitor().expect("Health monitor failed to start")

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      nodeB =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.start()

    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])

    proc dummyHandler(topic: PubsubTopic, msg: WakuMessage): Future[void] {.async.} =
      discard

    nodeA.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node A failed to subscribe"
    )
    nodeB.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node B failed to subscribe"
    )

    proc waitForStatus(expected: ConnectionStatus): Future[bool] {.async.} =
      let deadline = Moment.now() + TestConnectivityTimeLimit
      while lastStatus != expected and Moment.now() < deadline:
        if await healthChangeSignal.wait().withTimeout(deadline - Moment.now()):
          healthChangeSignal.clear()
      return lastStatus == expected

    let relayDeadline = Moment.now() + TestConnectivityTimeLimit
    while monitorA.getSyncProtocolHealthInfo(RelayProtocol).health != HealthStatus.READY and
        Moment.now() < relayDeadline:
      await sleepAsync(100.milliseconds)
    await sleepAsync(1.seconds)
    check:
      monitorA.getSyncProtocolHealthInfo(RelayProtocol).health == HealthStatus.READY
      lastStatus == ConnectionStatus.Disconnected

    # Three routable members plus one whose only address is a name.
    for i in 0 ..< MinMixPoolSize - 1:
      nodeA.addMixPeer(62100 + i, lightpush = true)
    let unroutableKeys = generateKeyPair().expect("mix key pair")
    nodeA.peerManager.addTestMixPeer(
      RemotePeerInfo.init(
        PeerId.init(generateSecp256k1Key()).tryGet(),
        @[MultiAddress.init("/dns4/node.test/tcp/62199").tryGet()],
        protocols = @[WakuLightPushCodec],
        mixPubKey = Opt.some(unroutableKeys.publicKey),
      )
    )
    await sleepAsync(1.seconds)
    check:
      nodeA.getMixNodePoolSize() == MinMixPoolSize - 1
      lastStatus == ConnectionStatus.Disconnected

    # The fourth routable member opens the gate.
    nodeA.addMixPeer(62103, lightpush = true)
    check await waitForStatus(ConnectionStatus.PartiallyConnected)

    await monitorA.stopHealthMonitor()
    await nodeB.stop()
    await nodeA.stop()

  asyncTest "Required mix recovers when discovery learns a pool peer serves lightpush":
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      nodeA =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeA.mountRelay()).expect("Node A failed to mount Relay")
      await nodeA.mountTestMix()
      await nodeA.start()

    # A full pool without an exit, like bootnodes, which arrive without protocols.
    let exitCandidate = mixPeerInfo(63000)
    nodeA.peerManager.addTestMixPeer(exitCandidate)
    for i in 1 ..< MinMixPoolSize:
      nodeA.addMixPeer(63000 + i)

    let monitorA = NodeHealthMonitor.new(nodeA)
    monitorA.adjustConnectionStatus = requireMixReady

    var
      lastStatus = ConnectionStatus.Disconnected
      healthChangeSignal = newAsyncEvent()

    monitorA.onConnectionStatusChange = proc(status: ConnectionStatus) {.async.} =
      lastStatus = status
      healthChangeSignal.fire()

    monitorA.startHealthMonitor().expect("Health monitor failed to start")

    var nodeB: WakuNode
    lockNewGlobalBrokerContext:
      nodeB =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      (await nodeB.mountRelay()).expect("Node B failed to mount relay")
      await nodeB.start()

    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])

    proc dummyHandler(topic: PubsubTopic, msg: WakuMessage): Future[void] {.async.} =
      discard

    nodeA.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node A failed to subscribe"
    )
    nodeB.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), dummyHandler).expect(
      "Node B failed to subscribe"
    )

    proc waitForStatus(expected: ConnectionStatus): Future[bool] {.async.} =
      let deadline = Moment.now() + TestConnectivityTimeLimit
      while lastStatus != expected and Moment.now() < deadline:
        if await healthChangeSignal.wait().withTimeout(deadline - Moment.now()):
          healthChangeSignal.clear()
      return lastStatus == expected

    let relayDeadline = Moment.now() + TestConnectivityTimeLimit
    while monitorA.getSyncProtocolHealthInfo(RelayProtocol).health != HealthStatus.READY and
        Moment.now() < relayDeadline:
      await sleepAsync(100.milliseconds)

    # Let the relay mesh go quiet, so that only a pool change can trigger the
    # next health recomputation.
    await sleepAsync(1.seconds)
    check:
      monitorA.getSyncProtocolHealthInfo(RelayProtocol).health == HealthStatus.READY
      monitorA.getSyncProtocolHealthInfo(MixProtocol).health == HealthStatus.NOT_READY
      lastStatus == ConnectionStatus.Disconnected

    # ENR discovery (discv5, peer exchange) reports lightpush for a known pool
    # peer, without a mix key. The pool size does not change, yet the pool gains
    # its exit.
    let poolSize = nodeA.getMixNodePoolSize()
    nodeA.peerManager.addPeer(
      RemotePeerInfo.init(
        exitCandidate.peerId, exitCandidate.addrs, protocols = @[WakuLightPushCodec]
      )
    )
    check:
      nodeA.getMixNodePoolSize() == poolSize
      await waitForStatus(ConnectionStatus.PartiallyConnected)

    await monitorA.stopHealthMonitor()
    await nodeB.stop()
    await nodeA.stop()

  asyncTest "the health pass publishes the pool size":
    ## After the mount, the health loop is the gauge's only writer; the other
    ## gauge cases publish the count themselves. `mix_pool_size` is global to the
    ## process, so the test sets a sentinel and waits for the pass to replace it.
    var nodeA: WakuNode
    lockNewGlobalBrokerContext:
      nodeA =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      await nodeA.mountTestMix()
      await nodeA.start()

    let monitorA = NodeHealthMonitor.new(nodeA)
    monitorA.startHealthMonitor().expect("Health monitor failed to start")

    const Sentinel = -1
    nodeA.wakuMix.updatePoolSize(Sentinel)

    # Each new mix key wakes the loop, which is the path under test.
    for i in 0 ..< MinMixPoolSize:
      nodeA.addMixPeer(62400 + i, lightpush = true)

    let deadline = Moment.now() + TestConnectivityTimeLimit
    while mix_pool_size.value() == Sentinel.float64 and Moment.now() < deadline:
      await sleepAsync(50.milliseconds)

    check:
      nodeA.getMixNodePoolSize() == MinMixPoolSize
      mix_pool_size.value() == MinMixPoolSize.float64

    await monitorA.stopHealthMonitor()
    await nodeA.stop()
