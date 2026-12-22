{.used.}

import results, std/[json, options, sequtils, tables]
import chronos, testutils/unittests, libp2p/[switch, peerinfo]
import brokers/broker_context
import ../testlib/[wakucore, wakunode, wakunodeconf, testasync]

import
  logos_delivery,
  logos_delivery/waku/[waku_node, waku_core, waku_relay/protocol],
  logos_delivery/waku/node/health_monitor/
    [topic_health, health_status, protocol_health, health_report],
  logos_delivery/waku/requests/health_requests,
  logos_delivery/waku/requests/node_requests,
  logos_delivery/waku/api/events/health_events,
  logos_delivery/waku/common/waku_protocol,
  logos_delivery/waku/rln/rln_plugin,
  logos_delivery/messaging/rate_limit_manager/rate_limit_manager
import library/events/json_connection_state
import tools/confutils/cli_args

const TestTimeout = chronos.seconds(10)
const DefaultShard = PubsubTopic("/waku/2/rs/3/0")
const TestContentTopic = ContentTopic("/waku/2/default-content/proto")

proc dummyHandler(
    topic: PubsubTopic, msg: WakuMessage
): Future[void] {.async, gcsafe.} =
  discard

proc waitForConnectionStatus(
    brokerCtx: BrokerContext, expected: ConnectionStatus
) {.async.} =
  var future = newFuture[void]("waitForConnectionStatus")

  let handler: EventConnectionStatusChangeListenerProc = proc(
      e: EventConnectionStatusChange
  ) {.async: (raises: []), gcsafe.} =
    if not future.finished:
      if e.connectionStatus == expected:
        future.complete()

  let handle = EventConnectionStatusChange.listen(brokerCtx, handler).valueOr:
    raiseAssert error

  try:
    if not await future.withTimeout(TestTimeout):
      raiseAssert "Timeout waiting for status: " & $expected
  finally:
    await EventConnectionStatusChange.dropListener(brokerCtx, handle)

proc waitForShardHealthy(
    brokerCtx: BrokerContext
): Future[EventShardTopicHealthChange] {.async.} =
  var future = newFuture[EventShardTopicHealthChange]("waitForShardHealthy")

  let handler: EventShardTopicHealthChangeListenerProc = proc(
      e: EventShardTopicHealthChange
  ) {.async: (raises: []), gcsafe.} =
    if not future.finished:
      if e.health == TopicHealth.MINIMALLY_HEALTHY or
          e.health == TopicHealth.SUFFICIENTLY_HEALTHY:
        future.complete(e)

  let handle = EventShardTopicHealthChange.listen(brokerCtx, handler).valueOr:
    raiseAssert error

  try:
    if await future.withTimeout(TestTimeout):
      return future.read()
    else:
      raiseAssert "Timeout waiting for shard health event"
  finally:
    await EventShardTopicHealthChange.dropListener(brokerCtx, handle)

proc listenShardHealth(
    brokerCtx: BrokerContext, healths: ref seq[TopicHealth]
): EventShardTopicHealthChangeListener =
  let handler: EventShardTopicHealthChangeListenerProc = proc(
      e: EventShardTopicHealthChange
  ) {.async: (raises: []), gcsafe.} =
    healths[].add(e.health)

  return EventShardTopicHealthChange.listen(brokerCtx, handler).valueOr:
    raiseAssert error

suite "LM API health checking":
  var
    serviceNode {.threadvar.}: WakuNode
    client {.threadvar.}: LogosDelivery
    servicePeerInfo {.threadvar.}: RemotePeerInfo

  asyncSetup:
    lockNewGlobalBrokerContext:
      serviceNode = newTestWakuNode(generateSecp256k1Key())
      (await serviceNode.mountRelay()).isOkOr:
        raiseAssert error
      serviceNode.mountMetadata(TestClusterId, @[0'u16]).isOkOr:
        raiseAssert error
      await serviceNode.mountLibp2pPing()
      await serviceNode.start()

    servicePeerInfo = serviceNode.peerInfo.toRemotePeerInfo()
    serviceNode.wakuRelay.subscribe(DefaultShard, dummyHandler)

    lockNewGlobalBrokerContext:
      client = (await LogosDelivery.new(defaultTestNodeConf())).valueOr:
        raiseAssert error
      (await client.start()).isOkOr:
        raiseAssert error

  asyncTeardown:
    discard await client.stop()
    await serviceNode.stop()

  asyncTest "RequestShardTopicsHealth, check PubsubTopic health":
    client.waku.node.wakuRelay.subscribe(DefaultShard, dummyHandler)
    await client.waku.node.connectToNodes(@[servicePeerInfo])

    var isHealthy = false
    let start = Moment.now()
    while Moment.now() - start < TestTimeout:
      let req = RequestShardTopicsHealth.request(client.waku.brokerCtx, @[DefaultShard]).valueOr:
        raiseAssert "RequestShardTopicsHealth failed"

      if req.topicHealth.len > 0:
        let h = req.topicHealth[0].health
        if h == TopicHealth.MINIMALLY_HEALTHY or h == TopicHealth.SUFFICIENTLY_HEALTHY:
          isHealthy = true
          break
      await sleepAsync(chronos.milliseconds(100))

    check isHealthy == true

  asyncTest "RequestShardTopicsHealth, check disconnected PubsubTopic":
    const GhostShard = PubsubTopic("/waku/2/rs/1/666")
    client.waku.node.wakuRelay.subscribe(GhostShard, dummyHandler)

    let req = RequestShardTopicsHealth.request(client.waku.brokerCtx, @[GhostShard]).valueOr:
      raiseAssert "Request failed"

    check req.topicHealth.len > 0
    check req.topicHealth[0].health == TopicHealth.UNHEALTHY

  asyncTest "RequestProtocolHealth, check relay status":
    await client.waku.node.connectToNodes(@[servicePeerInfo])

    var isReady = false
    let start = Moment.now()
    while Moment.now() - start < TestTimeout:
      let relayReq = await RequestProtocolHealth.request(
        client.waku.brokerCtx, WakuProtocol.RelayProtocol
      )
      if relayReq.isOk() and relayReq.get().healthStatus.health == HealthStatus.READY:
        isReady = true
        break
      await sleepAsync(chronos.milliseconds(100))

    check isReady == true

    let storeReq = await RequestProtocolHealth.request(
      client.waku.brokerCtx, WakuProtocol.StoreProtocol
    )
    if storeReq.isOk():
      check storeReq.get().healthStatus.health != HealthStatus.READY

  asyncTest "RequestProtocolHealth, check unmounted protocol":
    let req = await RequestProtocolHealth.request(
      client.waku.brokerCtx, WakuProtocol.StoreProtocol
    )
    check req.isOk()

    let status = req.get().healthStatus
    check status.health == HealthStatus.NOT_MOUNTED
    check status.desc.isNone()

  asyncTest "RequestConnectionStatus, check connectivity state":
    let initialReq = RequestConnectionStatus.request(client.waku.brokerCtx).valueOr:
      raiseAssert "RequestConnectionStatus failed"
    check initialReq.connectionStatus == ConnectionStatus.Disconnected

    await client.waku.node.connectToNodes(@[servicePeerInfo])

    var isConnected = false
    let start = Moment.now()
    while Moment.now() - start < TestTimeout:
      let req = RequestConnectionStatus.request(client.waku.brokerCtx).valueOr:
        raiseAssert "RequestConnectionStatus failed"

      if req.connectionStatus == ConnectionStatus.PartiallyConnected or
          req.connectionStatus == ConnectionStatus.Connected:
        isConnected = true
        break
      await sleepAsync(chronos.milliseconds(100))

    check isConnected == true

  asyncTest "getConnectionStatus, reads the last reported status":
    check (await client.getConnectionStatus()).get() == ConnectionStatus.Disconnected

    let connectFuture = waitForConnectionStatus(
      client.waku.brokerCtx, ConnectionStatus.PartiallyConnected
    )
    await client.waku.node.connectToNodes(@[servicePeerInfo])
    await connectFuture

    check (await client.getConnectionStatus()).get() ==
      ConnectionStatus.PartiallyConnected

  asyncTest "getConnectionState, says why the node cannot send or receive":
    let status = new RateLimitStatus
    status[] = RateLimitStatus.init(RateLimitState.Pending, "starting")
    client.waku.node.rlnPlugin = Opt.some(
      RlnPlugin(
        name: "stub",
        status: proc(): RateLimitStatus =
          status[],
      )
    )

    proc state(): Future[ConnectionState] {.async.} =
      return (await client.getConnectionState()).expect("getConnectionState")

    proc become(newStatus: RateLimitStatus) =
      status[] = newStatus
      RateLimitStatusChangedEvent.emit(client.waku.brokerCtx, newStatus)

    let events = new seq[ConnectionState]
    let listener = EventConnectionStatusChange
      .listen(
        client.waku.brokerCtx,
        proc(e: EventConnectionStatusChange) {.async: (raises: []).} =
          events[].add(
            ConnectionState(
              status: e.connectionStatus, send: e.send, receive: e.receive
            )
          ),
      )
      .expect("listen")
    defer:
      await EventConnectionStatusChange.dropListener(client.waku.brokerCtx, listener)

    # A missing peer hides the status of the backend.
    check:
      (await state()).send.reason == Opt.some(UnavailableReason.NoPeers)
      (await state()).receive.reason == Opt.some(UnavailableReason.NoPeers)

    await client.waku.node.connectToNodes(@[servicePeerInfo])
    checkUntilTimeout:
      (await state()).send.reason == Opt.some(UnavailableReason.RateLimitPending)
    check:
      (await state()).status == ConnectionStatus.PartiallyConnected
      (await state()).send.detail == "starting"
      (await state()).receive.available()

    become(RateLimitStatus.init(RateLimitState.ActionRequired, "fund it"))
    checkUntilTimeout:
      (await state()).send.reason == Opt.some(UnavailableReason.RateLimitActionRequired)
    check (await state()).receive.available()

    become(RateLimitStatus.init(RateLimitState.Failed, "broken"))
    checkUntilTimeout:
      (await state()).receive.reason == Opt.some(UnavailableReason.RateLimitFailed)
    check:
      (await state()).send.reason == Opt.some(UnavailableReason.RateLimitFailed)
      (await state()).receive.detail == "broken"

    become(RateLimitStatus.init(RateLimitState.Ready))
    checkUntilTimeout:
      (await state()).send.available()
    checkUntilTimeout:
      events[].len > 0 and events[][^1].send.available()
    check:
      events[].mapIt(it.send.reason) ==
        @[
          Opt.some(UnavailableReason.RateLimitPending),
          Opt.some(UnavailableReason.RateLimitActionRequired),
          Opt.some(UnavailableReason.RateLimitFailed),
          Opt.none(UnavailableReason),
        ]
      events[].allIt(it.status == ConnectionStatus.PartiallyConnected)

  asyncTest "getConnectionState, a spent budget makes sends unavailable until it resets":
    let resetsAt = wallClock() + 2
    let quota = EpochQuota(
      epochIndex: 1, rateLimit: 5, remaining: 0, resetsAt: options.some(resetsAt)
    )
    client.waku.node.rlnPlugin = Opt.some(
      RlnPlugin(
        name: "stub",
        getEpochQuota: proc(
            timestamp: uint64
        ): Future[Result[EpochQuota, RlnError]] {.async.} =
          if timestamp < resetsAt:
            return ok(quota)
          return ok(EpochQuota(epochIndex: 2, rateLimit: 5, remaining: 5)),
      )
    )
    await client.waku.node.connectToNodes(@[servicePeerInfo])
    await client.messagingClient.rateLimitManager.refresh()

    proc send(): Future[SendAvailability] {.async.} =
      return (await client.getConnectionState()).expect("getConnectionState").send

    checkUntilTimeout:
      (await send()).reason == Opt.some(UnavailableReason.RateLimitExhausted)
    check (await send()).budget ==
      Opt.some(RateLimitBudget(limit: 5, remaining: 0, resetsAt: Opt.some(resetsAt)))
    checkUntilTimeout:
      (await send()).available()
    checkUntilTimeout:
      (await send()).budget.get().remaining == 5

  test "the JSON of a connection state leaves out what it does not know":
    let limited = SendAvailability(
      reason: Opt.some(UnavailableReason.RateLimitExhausted),
      budget: Opt.some(
        RateLimitBudget(limit: 100, remaining: 0, resetsAt: Opt.some(1_798_036_200'u64))
      ),
    )
    check:
      $connectionStateJson(ConnectionStatus.Connected, limited, ReceiveAvailability()) ==
        """{"connectionStatus":"Connected","send":{"available":false,"reason":"rate_limit_exhausted","budget":{"limit":100,"remaining":0,"resetsAt":1798036200}},"receive":{"available":true}}"""
      $connectionStateJson(
        ConnectionStatus.Connected, SendAvailability(), ReceiveAvailability()
      ) ==
        """{"connectionStatus":"Connected","send":{"available":true},"receive":{"available":true}}"""

  asyncTest "EventConnectionStatusChange, detect connect and disconnect":
    let connectFuture = waitForConnectionStatus(
      client.waku.brokerCtx, ConnectionStatus.PartiallyConnected
    )

    await client.waku.node.connectToNodes(@[servicePeerInfo])
    await connectFuture

    let disconnectFuture =
      waitForConnectionStatus(client.waku.brokerCtx, ConnectionStatus.Disconnected)
    await client.waku.node.disconnectNode(servicePeerInfo)
    await disconnectFuture

  asyncTest "EventShardTopicHealthChange, detect health improvement":
    client.waku.node.wakuRelay.subscribe(DefaultShard, dummyHandler)

    let healthEventFuture = waitForShardHealthy(client.waku.brokerCtx)

    await client.waku.node.connectToNodes(@[servicePeerInfo])

    let event = await healthEventFuture
    check event.topic == DefaultShard

  asyncTest "EventShardTopicHealthChange, no health degradation after a restart":
    (await client.stop()).isOkOr:
      raiseAssert error
    (await client.start()).isOkOr:
      raiseAssert error
    client.waku.node.wakuRelay.subscribe(DefaultShard, dummyHandler)

    let healths = new seq[TopicHealth]
    let handle = listenShardHealth(client.waku.brokerCtx, healths)
    defer:
      await EventShardTopicHealthChange.dropListener(client.waku.brokerCtx, handle)

    let connectFuture = waitForConnectionStatus(
      client.waku.brokerCtx, ConnectionStatus.PartiallyConnected
    )
    await client.waku.node.connectToNodes(@[servicePeerInfo])
    await connectFuture
    checkUntilTimeout:
      healths[] == @[TopicHealth.MINIMALLY_HEALTHY]

    let disconnectFuture =
      waitForConnectionStatus(client.waku.brokerCtx, ConnectionStatus.Disconnected)
    await client.waku.node.disconnectNode(servicePeerInfo)
    await disconnectFuture

    # The restarted node reports UNHEALTHY once its mesh is empty.
    checkUntilTimeout:
      healths[] == @[TopicHealth.MINIMALLY_HEALTHY, TopicHealth.UNHEALTHY]
    check:
      client.waku.node.wakuRelay.getNumPeersInMesh(DefaultShard) ==
        Result[int, string].ok(0)

  asyncTest "EventShardTopicHealthChange, a subscribe reports the shard health":
    ## A listener that comes late gets no health event until the health of a
    ## shard changes. So each new content topic reports the health of its shard.
    let healths = new seq[TopicHealth]
    let handle = listenShardHealth(client.waku.brokerCtx, healths)
    defer:
      await EventShardTopicHealthChange.dropListener(client.waku.brokerCtx, handle)

    # The shard has no mesh peer, so the subscribe reports UNHEALTHY.
    client.waku.subscribe(TestContentTopic).isOkOr:
      raiseAssert error
    checkUntilTimeout:
      healths[] == @[TopicHealth.UNHEALTHY]

    await client.waku.node.connectToNodes(@[servicePeerInfo])
    checkUntilTimeout:
      healths[] == @[TopicHealth.UNHEALTHY, TopicHealth.MINIMALLY_HEALTHY]

    # A module that shares the node can subscribe its own content topic on the
    # same shard, and it must also get the health.
    let otherContentTopic = ContentTopic("/waku/2/other-content/proto")
    client.waku.subscribe(otherContentTopic).isOkOr:
      raiseAssert error
    checkUntilTimeout:
      healths[] ==
        @[
          TopicHealth.UNHEALTHY, TopicHealth.MINIMALLY_HEALTHY,
          TopicHealth.MINIMALLY_HEALTHY,
        ]
    check client.waku.isContentSubscribed(DefaultShard, otherContentTopic)

  asyncTest "EventShardTopicHealthChange, a subscribe reports the stored health and its correction":
    ## The stored relay health can be stale until the relay checks the shard
    ## again. No peer event gives that state reliably, so the test sets it.
    ## The subscribe must report the stored value that the relay compares with,
    ## and the relay must then report the correction.
    let healths = new seq[TopicHealth]
    let handle = listenShardHealth(client.waku.brokerCtx, healths)
    defer:
      await EventShardTopicHealthChange.dropListener(client.waku.brokerCtx, handle)

    # The start marks the configured shard dirty. The health event of the mesh
    # shows that the relay checked the shard, so after it only the subscribe
    # can make the relay correct the stored health.
    await client.waku.node.connectToNodes(@[servicePeerInfo])
    checkUntilTimeout:
      healths[] == @[TopicHealth.MINIMALLY_HEALTHY]

    # The stored health of the shard is stale, as the mesh has one peer.
    client.waku.node.wakuRelay.topicsHealth[DefaultShard] =
      TopicHealth.SUFFICIENTLY_HEALTHY

    client.waku.subscribe(TestContentTopic).isOkOr:
      raiseAssert error
    checkUntilTimeout:
      healths[] ==
        @[
          TopicHealth.MINIMALLY_HEALTHY, TopicHealth.SUFFICIENTLY_HEALTHY,
          TopicHealth.MINIMALLY_HEALTHY,
        ]

  asyncTest "RequestHealthReport, check aggregate report":
    let req = await RequestHealthReport.request(client.waku.brokerCtx)

    check req.isOk()

    let report = req.get().healthReport
    check report.nodeHealth == HealthStatus.READY
    check report.protocolsHealth.len > 0
    check report.protocolsHealth.anyIt(it.protocol == $WakuProtocol.RelayProtocol)

  asyncTest "RequestContentTopicsHealth, smoke test":
    let fictionalTopic = ContentTopic("/waku/2/this-does-not-exist/proto")

    let req =
      RequestContentTopicsHealth.request(client.waku.brokerCtx, @[fictionalTopic])

    check req.isOk()

    let res = req.get()
    check res.contentTopicHealth.len == 1
    check res.contentTopicHealth[0].topic == fictionalTopic
    check res.contentTopicHealth[0].health == TopicHealth.NOT_SUBSCRIBED

  asyncTest "RequestContentTopicsHealth, core mode trivial 1-shard autosharding":
    let cTopic = ContentTopic("/waku/2/my-content-topic/proto")

    let shardReq =
      RequestRelayShard.request(client.waku.brokerCtx, Opt.none(PubsubTopic), cTopic)

    check shardReq.isOk()
    let targetShard = $shardReq.get().relayShard

    client.waku.node.wakuRelay.subscribe(targetShard, dummyHandler)
    serviceNode.wakuRelay.subscribe(targetShard, dummyHandler)

    await client.waku.node.connectToNodes(@[servicePeerInfo])

    var isHealthy = false
    let start = Moment.now()
    while Moment.now() - start < TestTimeout:
      let req = RequestContentTopicsHealth.request(client.waku.brokerCtx, @[cTopic]).valueOr:
        raiseAssert "Request failed"

      if req.contentTopicHealth.len > 0:
        let h = req.contentTopicHealth[0].health
        if h == TopicHealth.MINIMALLY_HEALTHY or h == TopicHealth.SUFFICIENTLY_HEALTHY:
          isHealthy = true
          break

      await sleepAsync(chronos.milliseconds(100))

    check isHealthy == true

  asyncTest "RequestProtocolHealth, edge mode smoke test":
    var edgeWaku: LogosDelivery

    lockNewGlobalBrokerContext:
      var edgeConf = defaultTestWakuNodeConf(mode = Edge)
      edgeConf.maxMessageSize = "150 KiB"

      edgeWaku = (await LogosDelivery.new(testNodeConf(edgeConf))).valueOr:
        raiseAssert "Failed to create edge node: " & error

      (await edgeWaku.start()).isOkOr:
        raiseAssert "Failed to start edge waku: " & error

      let relayReq = await RequestProtocolHealth.request(
        edgeWaku.waku.brokerCtx, WakuProtocol.RelayProtocol
      )
      check relayReq.isOk()
      check relayReq.get().healthStatus.health == HealthStatus.NOT_MOUNTED

      check not edgeWaku.waku.node.wakuFilterClient.isNil()

      discard await edgeWaku.stop()

suite "LM API health checking at stop":
  asyncTest "EventShardTopicHealthChange, no health degradation at stop":
    var serviceNode: WakuNode
    lockNewGlobalBrokerContext:
      serviceNode = newTestWakuNode(generateSecp256k1Key())
      (await serviceNode.mountRelay()).isOkOr:
        raiseAssert error
      serviceNode.mountMetadata(TestClusterId, @[0'u16]).isOkOr:
        raiseAssert error
      await serviceNode.mountLibp2pPing()
      await serviceNode.start()
    defer:
      await serviceNode.stop()
    serviceNode.wakuRelay.subscribe(DefaultShard, dummyHandler)

    let serviceHealths = new seq[TopicHealth]
    let serviceHandle = listenShardHealth(serviceNode.brokerCtx, serviceHealths)
    defer:
      await EventShardTopicHealthChange.dropListener(
        serviceNode.brokerCtx, serviceHandle
      )

    var client: LogosDelivery
    lockNewGlobalBrokerContext:
      client = (await LogosDelivery.new(defaultTestNodeConf())).valueOr:
        raiseAssert error
      (await client.start()).isOkOr:
        raiseAssert error
    client.waku.node.wakuRelay.subscribe(DefaultShard, dummyHandler)

    let healths = new seq[TopicHealth]
    let handle = listenShardHealth(client.waku.brokerCtx, healths)
    defer:
      await EventShardTopicHealthChange.dropListener(client.waku.brokerCtx, handle)

    await client.waku.node.connectToNodes(@[serviceNode.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      healths[] == @[TopicHealth.MINIMALLY_HEALTHY]
      serviceHealths[] == @[TopicHealth.MINIMALLY_HEALTHY]

    (await client.stop()).isOkOr:
      raiseAssert error

    # The stopped node reports UNHEALTHY, like its peer does for the same mesh.
    checkUntilTimeout:
      serviceHealths[] == @[TopicHealth.MINIMALLY_HEALTHY, TopicHealth.UNHEALTHY]
      healths[] == @[TopicHealth.MINIMALLY_HEALTHY, TopicHealth.UNHEALTHY]
    check:
      client.waku.node.wakuRelay.getNumPeersInMesh(DefaultShard) ==
        Result[int, string].ok(0)
