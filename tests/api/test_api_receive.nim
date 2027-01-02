{.used.}

import
  results,
  std/[importutils, sequtils, net, sets, os, osproc, tables, tempfiles, strutils]
import chronos, metrics, testutils/unittests, stew/byteutils
import libp2p/[peerid, peerinfo, connmanager, peerstore, switch]
import brokers/broker_context
import ../testlib/[wakucore, wakunode, wakunodeconf, testasync, short_intervals]
import ../testlib/futures
import ../waku_archive/archive_utils
import logos_delivery/messaging/messaging_client
import logos_delivery/messaging/messaging_metrics
import logos_delivery/messaging/messaging_client_lifecycle
import logos_delivery/messaging/delivery_service/recv_service
import logos_delivery/messaging/delivery_service/recv_service/backfill
import logos_delivery/messaging/delivery_service/send_service/send_service
import logos_delivery/waku/persistency/persistency
import logos_delivery/waku/common/databases/db_sqlite
import logos_delivery/waku/requests/health_requests
import
  logos_delivery/waku/node/health_monitor/
    [health_status, node_health_monitor, protocol_health]
import logos_delivery/waku/api/[health, discovery, filter]
import logos_delivery/waku/waku_filter_v2/client as waku_filter_client
import logos_delivery/waku/rln/rln_plugin
import logos_delivery/waku/waku
import logos_delivery/waku/discovery/[discv5_peer_discovery, waku_discv5]
import logos_delivery/api/conf/modes
import logos_delivery/api/conf/logos_delivery_conf
from logos_delivery/waku/waku_store/common import
  WakuStoreCodec, StoreQueryRequest, StoreQueryResponse, StoreQueryResult
from ../waku_store/store_utils import newTestWakuStore
from logos_delivery/waku/waku_store/protocol_metrics import logos_delivery_store_queries
from logos_delivery/waku/waku_filter_v2/subscriptions import
  removePeer, findSubscribedPeers
from logos_delivery/waku/waku_filter_v2/common import WakuFilterSubscribeCodec
from logos_delivery/waku/api/publish import mixReady

import
  logos_delivery,
  logos_delivery/waku/[
    waku_node,
    waku_core,
    node/peer_manager,
    node/subscription_manager,
    api/events/health_events,
    api/events/peer_events,
    waku_relay/protocol,
    waku_archive,
    waku_archive/common as archive_common,
  ]
import apps/logos_delivery_node/node_app_conf

type StubBlockingService = ref object of Service
  startEntered: AsyncEvent
  startRelease: AsyncEvent
  blockStartOnce: bool
  stopEntered: AsyncEvent
  stopRelease: AsyncEvent
  blockStopOnce: bool
  stopCalls: int

method start*(
    s: StubBlockingService, switch: Switch
) {.async: (raises: [CancelledError, LPError]).} =
  if s.blockStartOnce:
    s.blockStartOnce = false
    s.startEntered.fire()
    await s.startRelease.wait()

method stop*(
    s: StubBlockingService, switch: Switch
) {.async: (raises: [CancelledError]).} =
  s.stopCalls.inc()
  if not s.startRelease.isNil():
    s.startRelease.fire()
  if s.blockStopOnce:
    s.blockStopOnce = false
    s.stopEntered.fire()
    await s.stopRelease.wait()

const TestTimeout = FUTURE_TIMEOUT_LONG ## the longest wait for an expected event
const IdleTimeout = FUTURE_TIMEOUT_LONG ## the longest wait for an idle worker
const ChildTimeout = chronos.seconds(60)
  ## the longest wait for the restart child, which starts a full node process
const MissedPayload = "This message was missed"
const LivePayload = "live before the outage"
const OutagePayload = "archived in the outage"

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

proc createApiNodeConf(
    numShards: uint16 = 1, mode = LogosDeliveryMode.Core
): NodeCliConf =
  ## The shared test defaults, plus a resolver that stays on this machine: the
  ## restarted child process must not wait on a real DNS server.
  var conf = defaultTestWakuNodeConf(mode = mode, numShards = numShards)
  conf.dnsAddrsNameServers = @[parseIpAddress("127.0.0.1")]
  return conf

proc backfillOverrides(enabled = true): MessagingConf =
  return MessagingConf(backfill: enabled)

proc nodeConf(kernel: NodeCliConf, messaging: MessagingConf): LogosDeliveryConf =
  var kernelCli = kernel
  if messaging.anonymityLevel != AnonymityLevel.None:
    kernelCli.mix = Opt.some(true)
  return LogosDeliveryConf(
    kernelConf: KernelConf.init(kernelCli).expect("kernel conf"),
    messagingConf: Opt.some(messaging),
  )

type TestNetwork = ref object
  storeNode: WakuNode
  archiveDriver: ArchiveDriver
    ## the store node's archive, for rows the archive would reject
  publisher: WakuNode
  subscriber: LogosDelivery
  storeNodePeerInfo: RemotePeerInfo
  subscribedAt: Timestamp ## just before the subscribe of `testTopic`
  events: ReceiveEventListenerManager
    ## listening from before the subscription, so a message delivered at the
    ## subscribe counts
  ownedRoot: string ## temp storage root created here, removed at teardown

proc setupNetwork(
    testTopic: ContentTopic,
    storageRoot = "",
    knowStorePeer = true,
    messaging = backfillOverrides(),
    mode = LogosDeliveryMode.Core,
    remoteFilter = false,
    numShards: uint16 = 1,
    storeNodeShards: seq[uint16] = @[],
): Future[TestNetwork] {.async.} =
  ## A started subscriber on `testTopic` with one message archived one minute
  ## before its subscription. The first subscribe of a topic gets no history,
  ## so the message must never arrive. It shows a backfill that reaches too
  ## far back. With `knowStorePeer` the store node is a known service peer
  ## that the Store client dials on demand, as a configured store node is.
  ## The root is on disk so a later process reads the records, and an empty
  ## `storageRoot` gets a temporary one. With `remoteFilter` the store node
  ## serves filter. `storeNodeShards` limits the shards the store node
  ## advertises. `testTopic` must autoshard to shard 0.
  let ownedRoot =
    if storageRoot.len == 0:
      createTempDir("recv-api-", "")
    else:
      ""
  let root = if ownedRoot.len > 0: ownedRoot else: storageRoot
  let shard = PubsubTopic("/waku/2/rs/3/0")

  proc dummyHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
    discard

  # store node: archive + store + relay, subscribed to the shard
  var storeNode: WakuNode
  var archiveDriver: ArchiveDriver
  lockNewGlobalBrokerContext:
    storeNode = newTestWakuNode(generateSecp256k1Key())
    let advertised =
      if storeNodeShards.len > 0:
        storeNodeShards
      else:
        toSeq(0'u16 ..< numShards)
    storeNode.mountMetadata(TestClusterId, advertised).expect(
      "Failed to mount metadata on storeNode"
    )
    (await storeNode.mountRelay()).expect("Failed to mount relay on storeNode")
    archiveDriver = newSqliteArchiveDriver()
    storeNode.mountArchive(archiveDriver).expect("Failed to mount archive")
    await storeNode.mountStore()
    if remoteFilter:
      await storeNode.mountFilter()
    await storeNode.mountLibp2pPing()
    await storeNode.start()
  storeNode.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
    "Failed to sub storeNode"
  )

  let storeNodePeerInfo = storeNode.peerInfo.toRemotePeerInfo()

  # publisher: relay, connected to the store so its messages get archived
  var publisher: WakuNode
  lockNewGlobalBrokerContext:
    publisher = newTestWakuNode(generateSecp256k1Key())
    publisher.mountMetadata(TestClusterId, toSeq(0'u16 ..< numShards)).expect(
      "Failed to mount metadata on publisher"
    )
    (await publisher.mountRelay()).expect("Failed to mount relay on publisher")
    await publisher.mountLibp2pPing()
    await publisher.start()
  publisher.subscribe((kind: PubsubSub, topic: shard), dummyHandler).expect(
    "Failed to sub publisher"
  )

  await publisher.connectToNodes(@[storeNodePeerInfo])

  var meshFormed = false
  for _ in 0 ..< 50:
    if publisher.wakuRelay.getNumPeersInMesh(shard).valueOr(0) > 0:
      meshFormed = true
      break
    await sleepAsync(100.milliseconds)
  if not meshFormed:
    raiseAssert "publisher<->store relay mesh did not form in time"

  # Started, without peers.
  var subscriber: LogosDelivery
  lockNewGlobalBrokerContext:
    var conf = createApiNodeConf(numShards, mode)
    conf.localStoragePath = root
    subscriber = (await LogosDelivery.new(nodeConf(conf, messaging))).expect(
      "Failed to create subscriber"
    )
    subscriber.shortenIntervals()
    (await subscriber.start()).expect("Failed to start subscriber")

  # Before the subscription by more than the variance of the timestamps, so it
  # is history from before the interest in the topic.
  let missedMsg = WakuMessage(
    payload: MissedPayload.toBytes(),
    contentTopic: testTopic,
    version: 0,
    timestamp: now() - chronos.minutes(1).nanos,
  )
  discard (
    await archiveDriver.put(computeMessageHash(shard, missedMsg), shard, missedMsg)
  ).expect("archive put")

  let events = newReceiveEventListenerManager(subscriber.waku.brokerCtx, 1)
  if knowStorePeer:
    subscriber.waku.node.peerManager.addServicePeer(storeNodePeerInfo, WakuStoreCodec)
  let subscribedAt = now()
  (await subscriber.messagingClient.subscribe(testTopic)).expect("Failed to subscribe")

  return TestNetwork(
    storeNode: storeNode,
    archiveDriver: archiveDriver,
    publisher: publisher,
    subscriber: subscriber,
    storeNodePeerInfo: storeNodePeerInfo,
    subscribedAt: subscribedAt,
    events: events,
    ownedRoot: ownedRoot,
  )

proc teardown(net: TestNetwork) {.async.} =
  if not isNil(net.events):
    await net.events.teardown()
    net.events = nil
  if not isNil(net.subscriber):
    (await net.subscriber.stop()).expect("Failed to stop subscriber")
    net.subscriber = nil
  if not isNil(net.publisher):
    await net.publisher.stop()
    net.publisher = nil
  if not isNil(net.storeNode):
    await net.storeNode.stop()
    net.storeNode = nil
  if net.ownedRoot.len > 0:
    removeDir(net.ownedRoot)
    net.ownedRoot = ""

const RestartTopic = ContentTopic("/waku/2/recv-process-restart/proto")
const TestShard = PubsubTopic("/waku/2/rs/3/0")
const SecondShard = PubsubTopic("/waku/2/rs/3/1") ## shard 1 of a two-shard network
const OfflineCount = 105 ## archived between two subscriber processes, two Store pages
const Hour = chronos.hours(1).nanos

proc nothingMore(
    events: ReceiveEventListenerManager, count: int, window = 3.seconds
): Future[bool] {.async.} =
  ## True when the app has `count` messages, and no other arrives within
  ## `window`. The count comes first, so a message that arrived before the
  ## call counts too.
  if events.receivedMessages.len != count:
    return false
  events.targetCount = count + 1
  events.receivedEvent.clear()
  return not await events.waitForEvents(window)

proc payloads(events: ReceiveEventListenerManager): seq[string] =
  return events.receivedMessages.mapIt(string.fromBytes(it.payload))

proc runRestartedReceiver(
    storageRoot, storePeer: string, expectedCount: int
) {.async.} =
  ## Child process on the same root with a new identity. It must recover
  ## exactly `expectedCount` messages by the backfill, and every
  ## archived message must be among them.
  var conf = createApiNodeConf()
  conf.localStoragePath = storageRoot
  let subscriber = (await LogosDelivery.new(nodeConf(conf, backfillOverrides()))).expect(
    "new process subscriber"
  )
  subscriber.shortenIntervals()
  let events = newReceiveEventListenerManager(subscriber.waku.brokerCtx, expectedCount)
  (await subscriber.start()).expect("start new process subscriber")
  subscriber.waku.node.peerManager.addServicePeer(
    parsePeerInfo(storePeer).get(), WakuStoreCodec
  )
  (await subscriber.messagingClient.subscribe(RestartTopic)).expect("resubscribe")
  doAssert await events.waitForEvents(TestTimeout)
  doAssert await events.nothingMore(expectedCount),
    "expected " & $expectedCount & " recovered messages, got " &
      $events.receivedMessages.len
  let payloads = events.payloads().toHashSet()
  doAssert payloads.len == expectedCount
  for i in 0 ..< OfflineCount:
    doAssert "process-offline-" & $i in payloads
  # Everything a restarted process recovers comes from Store.
  doAssert events.receivedSources.allIt(it == MessageSource.History),
    "recovered messages must be reported as history, got " & $events.receivedSources
  await events.teardown()
  (await subscriber.stop()).expect("stop new process subscriber")

if paramCount() == 4 and paramStr(1) == "--recv-restart-child":
  waitFor runRestartedReceiver(paramStr(2), paramStr(3), parseInt(paramStr(4)))
  quit(QuitSuccess)

proc runRestartedProcess(
    net: TestNetwork, storageRoot: string, expectedCount: int
) {.async.} =
  ## Runs a new process on `storageRoot` until it recovers `expectedCount`
  ## messages.
  let storePeer =
    $net.storeNodePeerInfo.addrs[0] & "/p2p/" & $net.storeNodePeerInfo.peerId
  let child = startProcess(
    getAppFilename(),
    args = @["--recv-restart-child", storageRoot, storePeer, $expectedCount],
    options = {poParentStreams},
  )
  defer:
    if child.running():
      child.terminate()
    child.close()
  let deadline = Moment.now() + ChildTimeout
  while child.running() and Moment.now() < deadline:
    await sleepAsync(50.milliseconds)
  doAssert not child.running(), "restarted process did not finish in time"
  doAssert child.waitForExit() == 0, "restarted process failed"

proc waitForArchived(net: TestNetwork, topic: ContentTopic, count: int) {.async.} =
  for _ in 0 ..< 100:
    let query = archive_common.ArchiveQuery(
      includeData: false, contentTopics: @[topic], pubsubTopic: Opt.some(TestShard)
    )
    let res = await net.storeNode.wakuArchive.findMessages(query)
    if res.isOk() and res.get().hashes.len >= count:
      return
    await sleepAsync(100.milliseconds)
  raiseAssert "messages were not archived in time"

proc archiveAt(
    net: TestNetwork,
    topic: ContentTopic,
    at: Timestamp,
    text: string,
    shard = TestShard,
): Future[WakuMessage] {.async.} =
  ## Puts a message with the timestamp `at` directly into the archive driver,
  ## because the archive rejects a timestamp outside its tolerance.
  let msg = WakuMessage(payload: text.toBytes(), contentTopic: topic, timestamp: at)
  discard (await net.archiveDriver.put(computeMessageHash(shard, msg), shard, msg)).expect(
    "archive put"
  )
  return msg

proc archiveOffline(net: TestNetwork) {.async.} =
  ## Archives `OfflineCount` messages while no subscriber process runs.
  for i in 0 ..< OfflineCount:
    discard await net.archiveAt(RestartTopic, now(), "process-offline-" & $i)

proc knowStorePeer(net: TestNetwork) =
  ## Registers the store node as a service peer. The Store client dials it on demand.
  net.subscriber.waku.node.peerManager.addServicePeer(
    net.storeNodePeerInfo, WakuStoreCodec
  )

proc joinMesh(node: WakuNode, peer: RemotePeerInfo) {.async.} =
  ## Connects `node` to `peer` and waits until it has a relay mesh, so a
  ## message that one relays reaches the other live. Polls the mesh, because
  ## the Store dial can connect them before this.
  await node.connectToNodes(@[peer])
  for _ in 0 ..< 100:
    if node.wakuRelay.getNumPeersInMesh(TestShard).valueOr(0) > 0:
      return
    await sleepAsync(100.milliseconds)
  raiseAssert "the node did not join the relay mesh in time"

proc joinMesh(net: TestNetwork, peer: RemotePeerInfo) {.async.} =
  ## Joins the subscriber to the relay mesh through `peer`.
  await net.subscriber.waku.node.joinMesh(peer)

proc joinMesh(net: TestNetwork) {.async.} =
  ## Joins the subscriber to the relay mesh through the store node.
  await net.joinMesh(net.storeNodePeerInfo)

proc archiveInOutage(
    net: TestNetwork, topic: ContentTopic, offline: Future[void]
): Future[WakuMessage] {.async.} =
  ## Disconnects the subscriber from the store node, waits for `offline`, then
  ## puts one message straight into the archive. Direct insertion keeps Store
  ## the only path, because the relay cache can give a published message at
  ## reconnection.
  await net.subscriber.waku.node.disconnectNode(net.storeNodePeerInfo)
  await offline
  let msg =
    WakuMessage(payload: OutagePayload.toBytes(), contentTopic: topic, timestamp: now())
  check (await net.storeNode.wakuArchive.handleMessage(TestShard, msg)).isOk()
  await net.waitForArchived(topic, 2)
  return msg

proc publishLive(net: TestNetwork, topic: ContentTopic, text: string) {.async.} =
  ## A message the subscriber receives live, through the relay mesh. The
  ## publish waits for the mesh of the publisher when it has no peer yet.
  if net.publisher.wakuRelay.getNumPeersInMesh(TestShard).valueOr(0) == 0:
    # The mesh with the store node can drop between phases. Form it again.
    await net.publisher.joinMesh(net.storeNodePeerInfo)
  let msg = WakuMessage(payload: text.toBytes(), contentTopic: topic, timestamp: now())
  for _ in 0 ..< 50:
    let published = await net.publisher.publish(Opt.some(TestShard), msg)
    if published.isOk():
      return
    await sleepAsync(100.milliseconds)
  raiseAssert "the publisher could not publish live in time"

proc requiredAnonymity(): MessagingConf =
  ## A `Required` node with an empty mix pool, so `ConnectionStatus` stays
  ## `Disconnected`.
  return MessagingConf(backfill: true, anonymityLevel: AnonymityLevel.Required)

proc waitForProtocolHealth(
    waku: Waku, protocol: WakuProtocol, health: HealthStatus
) {.async.} =
  ## Completes once the kernel reports `protocol` at `health`. Registers the
  ## listener, then reads the stored status.
  let future = newFuture[void]("waitForProtocolHealth")
  let handler: EventProtocolHealthChangeListenerProc = proc(
      e: EventProtocolHealthChange
  ) {.async: (raises: []), gcsafe.} =
    if not future.finished and e.protocolHealth.protocol == $protocol and
        e.protocolHealth.health == health:
      future.complete()
  let handle = EventProtocolHealthChange.listen(waku.brokerCtx, handler).valueOr:
    raiseAssert error
  try:
    if waku.reportedProtocolHealth(protocol).health == health:
      return
    if not await future.withTimeout(TestTimeout):
      raiseAssert "Timeout waiting for " & $protocol & " to be " & $health
  finally:
    await EventProtocolHealthChange.dropListener(waku.brokerCtx, handle)

proc noopRelayHandler(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
  discard

proc newFilterServiceNode(shardId: uint16): Future[WakuNode] {.async.} =
  ## A started relay and filter service node that advertises shard `shardId` only.
  let shard = PubsubTopic("/waku/2/rs/" & $TestClusterId & "/" & $shardId)
  var node: WakuNode
  lockNewGlobalBrokerContext:
    node = newTestWakuNode(generateSecp256k1Key())
    node.mountMetadata(TestClusterId, @[shardId]).expect("mount metadata")
    (await node.mountRelay()).expect("mount relay")
    await node.mountFilter()
    await node.mountLibp2pPing()
    await node.start()
  let subscribed = node.subscribe((kind: PubsubSub, topic: shard), noopRelayHandler)
  if subscribed.isErr():
    await node.stop()
    raiseAssert "filter service node subscribe: " & subscribed.error
  return node

proc filterSubscriptionHealthy(net: TestNetwork, shard = TestShard): bool =
  ## True when the subscription manager reports `shard`'s filter subscription healthy.
  let shardHealth = RequestEdgeShardHealth.request(net.subscriber.waku.brokerCtx, shard).valueOr:
    return false
  return
    shardHealth.health in
    {TopicHealth.MINIMALLY_HEALTHY, TopicHealth.SUFFICIENTLY_HEALTHY}

proc waitForFilterSubscriptionHealth(
    net: TestNetwork, healthy: bool, shard = TestShard
) {.async.} =
  ## Completes once the subscription manager reports `shard`'s filter
  ## subscription at `healthy`. Registers the listener, then reads the stored
  ## health.
  let future = newFuture[void]("waitForFilterSubscriptionHealth")
  let handler: EventShardTopicHealthChangeListenerProc = proc(
      e: EventShardTopicHealthChange
  ) {.async: (raises: []), gcsafe.} =
    if future.finished or e.topic != shard:
      return
    let isHealthy =
      e.health in {TopicHealth.MINIMALLY_HEALTHY, TopicHealth.SUFFICIENTLY_HEALTHY}
    if isHealthy == healthy:
      future.complete()
  let brokerCtx = net.subscriber.waku.brokerCtx
  let handle = EventShardTopicHealthChange.listen(brokerCtx, handler).valueOr:
    raiseAssert error
  try:
    if net.filterSubscriptionHealthy(shard) == healthy:
      return
    if not await future.withTimeout(TestTimeout):
      raiseAssert "Timeout waiting for the shard to be " &
        (if healthy: "healthy" else: "unhealthy")
  finally:
    await EventShardTopicHealthChange.dropListener(brokerCtx, handle)

proc restartSubscriber(
    net: TestNetwork, root: string, messaging = backfillOverrides()
) {.async.} =
  ## Stops the subscriber and starts a new one on the same root, with a new
  ## event manager that listens from before any subscribe.
  if not net.events.isNil():
    await net.events.teardown()
    net.events = nil
  if not net.subscriber.isNil():
    (await net.subscriber.stop()).expect("stop subscriber")
    net.subscriber = nil
  var conf = createApiNodeConf()
  conf.localStoragePath = root
  lockNewGlobalBrokerContext:
    net.subscriber =
      (await LogosDelivery.new(nodeConf(conf, messaging))).expect("create subscriber")
    net.subscriber.shortenIntervals()
    (await net.subscriber.start()).expect("start subscriber")
  net.events = newReceiveEventListenerManager(net.subscriber.waku.brokerCtx, 1)
  net.knowStorePeer()

proc storedRecords(root: string): Future[Table[BackfillTopic, TopicRecord]] {.async.} =
  ## The topic records on disk, by topic.
  let persistency = Persistency.new(root).expect("open root")
  defer:
    persistency.close()
  let job = persistency.openJob(MessagingJobId).expect("open job")
  return (await job.readTopicRecords()).expect("read records").toTable()

proc storedLastReceivedAt(root: string): Future[Opt[Timestamp]] {.async.} =
  let persistency = Persistency.new(root).expect("open root")
  defer:
    persistency.close()
  let job = persistency.openJob(MessagingJobId).expect("open job")
  return (await job.readLastReceivedAt()).expect("read the last received time")

proc waitForRecord(
    root: string,
    topic: ContentTopic,
    present: bool,
    shard = TestShard,
    state = Opt.none(TopicRecordState),
    within = 5.seconds,
): Future[Opt[TopicRecord]] {.async.} =
  ## Waits until the record of `topic` on `shard` exists (or not), and has
  ## the state `state` when given, because the writes are fire-and-forget.
  let key: BackfillTopic = (shard, topic)
  let deadline = Moment.now() + within
  while Moment.now() < deadline:
    let records = await storedRecords(root)
    if (key in records) == present:
      if not present:
        return Opt.none(TopicRecord)
      if state.isNone() or records[key].state == state.get():
        return Opt.some(records[key])
    await sleepAsync(100.milliseconds)
  raiseAssert "the record of " & topic & " did not reach the expected state"

proc waitForStoredLastReceivedAt(root: string): Future[Timestamp] {.async.} =
  ## The last received time on disk, after the write lands.
  for _ in 0 ..< 50:
    let stored = await root.storedLastReceivedAt()
    if stored.isSome():
      return stored.get()
    await sleepAsync(100.milliseconds)
  raiseAssert "no last received time was stored in time"

proc variance(net: TestNetwork): Timestamp =
  ## The timestamp variance of the subscriber, as `shortenIntervals` set it.
  net.subscriber.messagingClient.recvService.backfill.timestampVariance.nanos

proc caughtUp(node: LogosDelivery): Future[bool] {.async.} =
  ## True when the worker goes idle within `IdleTimeout`. A fill takes a few
  ## seconds, so a longer wait is a stall, as a wait for the retry period
  ## would be.
  let idle = node.messagingClient.recvService.backfillWaitForIdle()
  if not await idle.withTimeout(IdleTimeout):
    return false
  return idle.read()

proc caughtUp(net: TestNetwork): Future[bool] =
  net.subscriber.caughtUp()

proc waitOutage(net: TestNetwork): Future[void] =
  ## Completes when the kernel reports relay NOT_READY.
  return waitForProtocolHealth(
    net.subscriber.waku, WakuProtocol.RelayProtocol, HealthStatus.NOT_READY
  )

proc waitLive(net: TestNetwork): Future[void] =
  ## Completes when the kernel reports relay READY.
  return waitForProtocolHealth(
    net.subscriber.waku, WakuProtocol.RelayProtocol, HealthStatus.READY
  )

proc runOutage(net: TestNetwork, topic: ContentTopic): Future[seq[string]] {.async.} =
  ## A live message, then an outage with one archived message, then a
  ## reconnection. Returns the payloads that the app got, in order.
  let events = net.events
  check await net.caughtUp()
  await net.joinMesh()
  await net.waitLive()
  await net.publishLive(topic, LivePayload)
  check await events.waitForEvents(TestTimeout)
  discard await net.archiveInOutage(topic, net.waitOutage())
  events.targetCount = 2
  events.receivedEvent.clear()
  await net.subscriber.waku.node.connectToNodes(@[net.storeNodePeerInfo])
  check await events.waitForEvents(TestTimeout)
  check await net.caughtUp()
  check await events.nothingMore(2)
  return events.payloads()

## Few multi-phase cases. Each `test` block costs three GC-tracked globals, and
## the refc runtime caps the waku test binary at 3500.

suite "Messaging API, Receive Service (backfill)":
  asyncTest "a first subscribe gets no history, and an outage of live delivery is filled from Store":
    let root = createTempDir("recv-api-outage-", "")
    defer:
      removeDir(root)
    let topic = ContentTopic("/waku/2/recv-outage/proto")
    let net = await setupNetwork(topic, root)
    defer:
      await net.teardown()
    let events = net.events
    # Phase 1: the node has no peer yet, so live delivery is in an outage, and
    # the record is a gap from the subscribe. The message archived before the
    # subscribe is outside it, and never arrives.
    check await net.caughtUp()
    check await events.nothingMore(0)
    let record = await root.waitForRecord(topic, present = true)
    check record.get().timestamp >= net.subscribedAt - net.variance
    # Phase 2: a message arrives live, then an outage (relay NOT_READY, one
    # message archived meanwhile, relay READY again). The worker fetches the
    # message of the outage from Store. Nothing from before the subscribe. The
    # metrics count the message of the outage as history.
    let history = $MessageSource.History
    let countBefore = logos_delivery_recv_messages.value([history])
    let bytesBefore = logos_delivery_recv_message_bytes.value([history])
    let got = await net.runOutage(topic)
    check got == @[LivePayload, OutagePayload]
    check events.receivedSources == @[MessageSource.Live, MessageSource.History]
    check logos_delivery_recv_messages.value([history]) == countBefore + 1
    check logos_delivery_recv_message_bytes.value([history]) ==
      bytesBefore + float64(OutagePayload.len)
    discard await root.waitForRecord(
      topic, present = true, state = Opt.some(TopicRecordState.Online)
    )

  asyncTest "a restart fills the gap of the downtime, and off resets the state":
    let root = createTempDir("recv-api-restart-", "")
    defer:
      removeDir(root)
    let topic = ContentTopic("/waku/2/recv-restart-gap/proto")
    let newTopic = ContentTopic("/waku/2/recv-restart-new/proto")
    let net = await setupNetwork(topic, root)
    defer:
      await net.teardown()
    # Phase 1: a live message, then a stop with no unsubscribe. Two messages of
    # the topic and one of a new topic are archived while the process is down.
    check await net.caughtUp()
    await net.joinMesh()
    await net.publishLive(topic, "before the stop")
    check await net.events.waitForEvents(TestTimeout)
    discard await root.waitForStoredLastReceivedAt()
    # The record is live on disk before the stop, so the next start applies
    # the restart outage to a live record.
    discard await root.waitForRecord(
      topic,
      present = true,
      state = Opt.some(TopicRecordState.Online),
      within = TestTimeout,
    )
    (await net.subscriber.stop()).expect("stop")
    net.subscriber = nil
    await net.events.teardown()
    net.events = nil
    discard await net.archiveAt(topic, now(), "while down 1")
    discard await net.archiveAt(topic, now(), "while down 2")
    discard await net.archiveAt(newTopic, now() - Hour, "new topic while down")
    # Phase 2: the next run. The subscribe of the topic that the app had
    # fills the gap. A topic that the app never had gets nothing.
    await net.restartSubscriber(root)
    net.events.targetCount = 2
    (await net.subscriber.messagingClient.subscribe(topic)).expect("subscribe")
    (await net.subscriber.messagingClient.subscribe(newTopic)).expect("subscribe new")
    check await net.events.waitForEvents(TestTimeout)
    check await net.caughtUp()
    check await net.events.nothingMore(2)
    let got = net.events.payloads()
    check "while down 1" in got and "while down 2" in got
    check "new topic while down" notin got
    check MissedPayload notin got
    check net.events.receivedSources.allIt(it == MessageSource.History)
    # Phase 3: a start with the flag off deletes the state. The disk check
    # shows the reset. The downtime is not fetched. A later start with the
    # flag on starts clean. The message is outside the variance of a
    # subscribe, so no record has it in its gap.
    (await net.subscriber.stop()).expect("stop")
    net.subscriber = nil
    discard await net.archiveAt(topic, now() - Hour, "while down 3")
    await net.restartSubscriber(root, backfillOverrides(false))
    (await net.subscriber.messagingClient.subscribe(topic)).expect("subscribe")
    check await net.caughtUp()
    check await net.events.nothingMore(0)
    check (await root.storedRecords()).len == 0
    check (await root.storedLastReceivedAt()).isNone()
    (await net.subscriber.stop()).expect("stop")
    net.subscriber = nil
    await net.restartSubscriber(root)
    let subscribedAt = now()
    (await net.subscriber.messagingClient.subscribe(topic)).expect("subscribe")
    check await net.caughtUp()
    check await net.events.nothingMore(0)
    # The record is new, from the subscribe and not from the downtime.
    let fresh = (await root.waitForRecord(topic, present = true)).get()
    check fresh.timestamp >= subscribedAt - net.variance

  asyncTest "an unsubscribe deletes the record, and a subscribe in an outage is a gap":
    let root = createTempDir("recv-api-unsub-", "")
    defer:
      removeDir(root)
    let topic = ContentTopic("/waku/2/recv-unsub/proto")
    let outageTopic = ContentTopic("/waku/2/recv-in-outage/proto")
    let net = await setupNetwork(topic, root)
    defer:
      await net.teardown()
    let events = net.events
    check await net.caughtUp()
    await net.joinMesh()
    await net.waitLive()
    # Phase 1: the unsubscribe deletes the record, gap included. A message
    # archived in an outage before the unsubscribe never arrives, and the next
    # subscribe makes a new live record.
    discard await root.waitForRecord(
      topic,
      present = true,
      state = Opt.some(TopicRecordState.Online),
      within = IdleTimeout,
    )
    await net.subscriber.waku.node.disconnectNode(net.storeNodePeerInfo)
    await net.waitOutage()
    # Inside the gap, which starts two variances before the fill of the start
    # outage, and outside the variance of the next subscribe.
    discard await net.archiveAt(
      topic, now() - 3 * net.variance div 2, "in an outage before the unsubscribe"
    )
    net.subscriber.messagingClient.unsubscribe(topic).expect("unsubscribe")
    discard await root.waitForRecord(topic, present = false)
    await net.subscriber.waku.node.connectToNodes(@[net.storeNodePeerInfo])
    await net.waitLive()
    let resubscribedAt = now()
    (await net.subscriber.messagingClient.subscribe(topic)).expect("subscribe again")
    let again = await root.waitForRecord(
      topic,
      present = true,
      state = Opt.some(TopicRecordState.Online),
      within = IdleTimeout,
    )
    check again.get().timestamp >= resubscribedAt - net.variance
    check await net.caughtUp()
    check await events.nothingMore(0)
    # Phase 2: an outage. A topic that the app subscribes in the outage is a
    # gap from its subscribe. Its messages of the outage come from Store, and
    # nothing from before its subscribe.
    discard await net.archiveAt(outageTopic, now() - Hour, "before its subscribe")
    await net.subscriber.waku.node.disconnectNode(net.storeNodePeerInfo)
    await net.waitOutage()
    (await net.subscriber.messagingClient.subscribe(outageTopic)).expect(
      "subscribe in outage"
    )
    let inOutage = await root.waitForRecord(outageTopic, present = true)
    check inOutage.get().state == TopicRecordState.Offline
    discard await net.archiveAt(outageTopic, now(), "in the outage")
    discard await net.archiveAt(topic, now(), "the old topic in the outage")
    events.targetCount = 2
    events.receivedEvent.clear()
    await net.subscriber.waku.node.connectToNodes(@[net.storeNodePeerInfo])
    check await events.waitForEvents(TestTimeout)
    check await net.caughtUp()
    check await events.nothingMore(2)
    let got = events.payloads()
    check "in the outage" in got and "the old topic in the outage" in got
    check "before its subscribe" notin got
    check events.receivedSources.allIt(it == MessageSource.History)

  asyncTest "a messaging client restart keeps the subscriptions and fills their downtime":
    ## The subscriptions are in place before the service starts again, so
    ## the service seeds them at start, after it reads the records.
    let root = createTempDir("recv-api-client-restart-", "")
    defer:
      removeDir(root)
    let topic = ContentTopic("/waku/2/recv-client-restart/proto")
    let net = await setupNetwork(topic, root)
    defer:
      await net.teardown()
    check await net.caughtUp()
    await net.joinMesh()
    await net.waitLive()
    discard await root.waitForRecord(
      topic,
      present = true,
      state = Opt.some(TopicRecordState.Online),
      within = IdleTimeout,
    )
    await net.subscriber.messagingClient.stop()
    discard await net.archiveAt(topic, now(), "while the client was stopped")
    check net.subscriber.messagingClient.start().isOk()
    check await net.events.waitForEvents(TestTimeout)
    check await net.caughtUp()
    check await net.events.nothingMore(1)
    check net.events.payloads() == @["while the client was stopped"]
    check net.events.receivedSources == @[MessageSource.History]

  asyncTest "with the flag off, an outage is filled the same way":
    let root = createTempDir("recv-api-flag-off-", "")
    defer:
      removeDir(root)
    let topic = ContentTopic("/waku/2/recv-flag-off/proto")
    let net = await setupNetwork(topic, root, messaging = backfillOverrides(false))
    defer:
      await net.teardown()
    let got = await net.runOutage(topic)
    check got == @[LivePayload, OutagePayload]
    check (await root.storedRecords()).len == 0

  asyncTest "a new process recovers what was archived while it was down":
    ## The first session has the topic. The next process subscribes it again,
    ## and recovers all messages archived while stopped, across two Store
    ## pages. The message from before the first subscribe stays out.
    let root = createTempDir("recv-api-process-", "")
    defer:
      removeDir(root)
    let net = await setupNetwork(RestartTopic, root)
    defer:
      await net.teardown()
    check await net.caughtUp()
    (await net.subscriber.stop()).expect("stop previous session")
    net.subscriber = nil
    await net.archiveOffline()
    await net.runRestartedProcess(root, OfflineCount)

  asyncTest "a Store peer that appears while live delivery is up wakes the worker":
    ## The node is live through a relay peer with no Store. The worker waits
    ## for a Store peer. The peer event of the Store connection ends the wait.
    let root = createTempDir("recv-api-store-peer-", "")
    defer:
      removeDir(root)
    let topic = ContentTopic("/waku/2/recv-store-peer/proto")
    let net = await setupNetwork(topic, root, knowStorePeer = false)
    defer:
      await net.teardown()
    let subscribedAt = now()
    discard await root.waitForRecord(
      topic, present = true, state = Opt.some(TopicRecordState.Offline)
    )
    await net.joinMesh(net.publisher.peerInfo.toRemotePeerInfo())
    await net.waitLive()
    net.knowStorePeer()
    await net.subscriber.waku.node.connectToNodes(@[net.storeNodePeerInfo])
    # The first page of the gap moves the record within seconds, far below
    # `BackfillRetryPeriod`.
    checkUntilTimeoutCustom(IdleTimeout, 100.milliseconds):
      (await root.storedRecords()).getOrDefault((TestShard, topic)).timestamp >
        subscribedAt - net.variance

  asyncTest "a backfill query with no answer ends at its timeout":
    ## A Store node that does not answer must not keep the worker in one query.
    let topic = ContentTopic("/waku/2/recv-query-timeout/proto")
    let net = await setupNetwork(topic, knowStorePeer = false)
    defer:
      await net.teardown()
    let queryStarted = newFuture[void]("query started")
    let allowAnswer = newFuture[void]("allow answer")
    let handler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      if not queryStarted.finished():
        queryStarted.complete()
      await allowAnswer
      return ok(StoreQueryResponse())
    var unresponsiveStore: WakuNode
    lockNewGlobalBrokerContext:
      unresponsiveStore = newTestWakuNode(generateSecp256k1Key())
      unresponsiveStore.mountMetadata(TestClusterId, @[0'u16]).expect("mount metadata")
      unresponsiveStore.wakuStore =
        await newTestWakuStore(unresponsiveStore.switch, handler)
      await unresponsiveStore.start()
    defer:
      allowAnswer.complete()
      await unresponsiveStore.stop()
    # The subscriber knows only this Store node.
    # The connection is open before the query, so the timeout does not end a dial.
    let storePeer = unresponsiveStore.peerInfo.toRemotePeerInfo()
    let node = net.subscriber.waku.node
    node.peerManager.addServicePeer(storePeer, WakuStoreCodec)
    await node.connectToNodes(@[storePeer])
    net.subscriber.messagingClient.recvService.backfill.queryTimeout = 200.milliseconds

    await net.joinMesh(net.publisher.peerInfo.toRemotePeerInfo())
    await net.waitLive()
    check await queryStarted.withTimeout(TestTimeout)
    checkUntilTimeout:
      not node.peerManager.hasActiveStoreRequest(storePeer.peerId)

  asyncTest "a wake in the wait for the archive sends no Store query":
    ## A node that starts gets many peer events while the last part of its
    ## first gap waits for the archive. Each event wakes the worker. The
    ## worker sends one query for the part that the archive has at the
    ## recovery, and one query for the last part.
    let topic = ContentTopic("/waku/2/recv-wake-queries/proto")
    let net = await setupNetwork(topic)
    defer:
      await net.teardown()
    let events = net.events
    let backfill = net.subscriber.messagingClient.recvService.backfill
    discard await net.archiveAt(topic, now(), "in the first gap")
    # The recovery comes later than the subscribe, so the archive has the
    # first part of the gap at the recovery.
    await sleepAsync(backfill.timestampVariance + backfill.archiveTime)
    let queriesBefore = logos_delivery_store_queries.value()
    await net.joinMesh()
    await net.waitLive()
    # The archive has the full gap after this time.
    let archiveWait =
      backfill.delayExtra + backfill.timestampVariance * 2 + backfill.archiveTime
    let deadline = Moment.now() + archiveWait
    while Moment.now() < deadline:
      WakuPeerEvent.emit(
        net.subscriber.waku.brokerCtx, net.storeNodePeerInfo.peerId,
        WakuPeerEventKind.EventIdentified,
      )
      await sleepAsync(100.milliseconds)
    check await events.waitForEvents(TestTimeout)
    check await net.caughtUp()
    check events.payloads() == @["in the first gap"]
    check events.receivedSources == @[MessageSource.History]
    check logos_delivery_store_queries.value() - queriesBefore <= 2

  asyncTest "Edge: a lost filter subscription is an outage, and its gap is filled":
    ## The filter service drops the subscription while the connection stays.
    ## The subscription manager notices on its next ping and subscribes
    ## again. The message archived in between comes from Store.
    let topic = ContentTopic("/waku/2/recv-edge-filter/proto")
    let net = await setupNetwork(
      topic,
      messaging = requiredAnonymity(),
      mode = LogosDeliveryMode.Edge,
      remoteFilter = true,
    )
    defer:
      await net.teardown()
    let events = net.events
    # The subscription manager subscribes through a connected filter peer.
    await net.subscriber.waku.node.connectToNodes(@[net.storeNodePeerInfo])
    await net.waitForFilterSubscriptionHealth(healthy = true)
    check await net.caughtUp()
    check await events.nothingMore(0)
    net.subscriber.waku.node.subscriptionManager.edgeFilterSubLoopDebounce = 1.seconds
    let offline = net.waitForFilterSubscriptionHealth(healthy = false)
    await net.storeNode.wakuFilter.subscriptions.removePeer(
      net.subscriber.waku.node.switch.peerInfo.peerId
    )
    await offline
    let gapMsg = await net.archiveAt(
      topic, now(), "archived while the filter subscription was gone"
    )
    check await events.waitForEvents(TestTimeout)
    check events.receivedMessages.len == 1 and
      events.receivedMessages[0].payload == gapMsg.payload
    check events.receivedSources == @[MessageSource.History]

  asyncTest "Edge: a pause disconnects the node, and a resume fills its gap":
    ## A paused edge closes its transport sockets and stops loops.
    ## After resume it subscribes again and fetches paused messages from Store.
    privateAccess(LogosDelivery)
    privateAccess(SendService)
    privateAccess(RecvService)
    privateAccess(BackfillState)
    privateAccess(NodeHealthMonitor)
    privateAccess(ConnManager)
    privateAccess(PeerStore)
    privateAccess(WakuFilterClient)
    let root = createTempDir("recv-edge-pause-", "")
    defer:
      removeDir(root)
    let topic = ContentTopic("/waku/2/recv-edge-pause/proto")
    let net = await setupNetwork(
      topic,
      root,
      messaging = requiredAnonymity(),
      mode = LogosDeliveryMode.Edge,
      remoteFilter = true,
    )
    defer:
      await net.teardown()
    let events = net.events
    let client = net.subscriber.messagingClient
    let node = net.subscriber.waku.node
    let servicePeerId = net.storeNodePeerInfo.peerId
    await node.connectToNodes(@[net.storeNodePeerInfo])
    await net.waitForFilterSubscriptionHealth(healthy = true)
    check await net.caughtUp()
    let onlineBeforePause = await root.waitForRecord(
      topic,
      present = true,
      state = Opt.some(TopicRecordState.Online),
      within = IdleTimeout,
    )
    check onlineBeforePause.isSome()
    check await events.nothingMore(0)

    let listenAddrsBeforePause = node.switch.peerInfo.listenAddrs
    let offline = net.waitForFilterSubscriptionHealth(healthy = false)
    let firstPause = await net.subscriber.pause(disconnectAfter = ZeroDuration)
    check firstPause.isOk()
    # Outage persistence is flushed to SQLite before pause(0) returns.
    let flushedRecords = await root.storedRecords()
    check flushedRecords.getOrDefault((TestShard, topic)).state ==
      TopicRecordState.Offline
    # A second pause is a no-op.
    let secondPause = await net.subscriber.pause(disconnectAfter = ZeroDuration)
    check secondPause.isOk()
    await offline

    let startWhilePaused = await net.subscriber.start()
    let connStatus = RequestConnectionStatus.request(net.subscriber.waku.brokerCtx)
    let onlineWhilePaused = await net.subscriber.isOnline()
    let storeHealthWhilePaused = await RequestProtocolHealth.request(
      net.subscriber.waku.brokerCtx, StoreClientProtocol
    )
    let pxWhilePaused = await net.subscriber.waku.peerExchangeRequest(1'u64)
    let filterHandlersBefore = node.wakuFilterClient.pushHandlers.len
    let filterSubWhilePaused = await net.subscriber.waku.filterSubscribe(
      TestShard,
      @[topic],
      proc(pubsubTopic: PubsubTopic, message: WakuMessage) {.async, gcsafe.} =
        discard,
    )
    check:
      not node.switch.isConnected(servicePeerId)
      net.subscriber.lifecycleState == LifecycleState.Paused
      startWhilePaused.errorOr("") == "cannot start while node is paused"
      net.subscriber.pauseDelayFut.isNil()
      net.subscriber.waku.isEdgePaused()
      net.subscriber.isRunning()
      not client.sendService.running
      client.recvService.msgPrunerHandler.isNil()
      client.recvService.backfill.task.isNil()
      not node.switch.connManager.running
      node.switch.peerStore.pruneHandle.isNil()
      net.subscriber.waku.healthMonitor.healthLoopFut.isNil()
      net.subscriber.waku.healthMonitor.keepAliveFut.isNil()
      net.subscriber.waku.healthMonitor.eventLoopMonitorFut.isNil()
      net.subscriber.waku.healthMonitor.cachedProtocols.anyIt(
        it.protocol == $WakuProtocol.RlnRelayProtocol
      )
      connStatus.isOk()
      connStatus.get().connectionStatus == ConnectionStatus.Disconnected
      onlineWhilePaused.isOk()
      not onlineWhilePaused.get()
      storeHealthWhilePaused.isOk()
      storeHealthWhilePaused.get().healthStatus.health == HealthStatus.NOT_READY
      pxWhilePaused.errorOr("") == "node is paused"
      filterSubWhilePaused.errorOr("") == "node is paused"
      node.wakuFilterClient.pushHandlers.len == filterHandlersBefore

    # Listening sockets are closed, so inbound dials fail while paused.
    let probe = newStandardSwitch()
    await probe.start()
    defer:
      await probe.stop()
    var inboundAccepted = false
    try:
      await probe.connect(node.switch.peerInfo.peerId, listenAddrsBeforePause)
      inboundAccepted = true
    except CatchableError:
      inboundAccepted = false
    check not inboundAccepted

    # Sending while paused fails fast with NotConnected without enqueuing.
    let pausedSend = await client.send(
      MessageEnvelope.init(topic, "sent while paused".toBytes(), ephemeral = true)
    )
    check:
      pausedSend.isErr()
      pausedSend.error.kind == SendErrorKind.NotConnected

    # A refused dial is no failure of the peer, so the resume finds it as before.
    let dialWhilePaused = await node.peerManager.connectPeer(net.storeNodePeerInfo)
    check:
      not dialWhilePaused
      node.switch.peerStore[NumberFailedConnBook][servicePeerId] == 0

    let gapMsg = await net.archiveAt(topic, now(), "archived while the node was paused")
    # Subscribing while paused defers SQLite writes until resume.
    let pausedTopic = ContentTopic("/waku/2/recv-edge-paused-sub/proto")
    let pausedSubRes = await client.subscribe(pausedTopic)
    await sleepAsync(chronos.milliseconds(50))
    let recordsWhilePaused = await root.storedRecords()
    let nothingWhilePaused = await events.nothingMore(0)
    check:
      pausedSubRes.isOk()
      (TestShard, pausedTopic) notin recordsWhilePaused
      nothingWhilePaused
      not node.switch.isConnected(servicePeerId)

    let resumeRes = await net.subscriber.resume()
    check:
      resumeRes.isOk()
      net.subscriber.lifecycleState == LifecycleState.Running
      not net.subscriber.waku.isEdgePaused()
      client.sendService.running
      not client.recvService.msgPrunerHandler.isNil()
      not client.recvService.backfill.task.isNil()
    let persistedAfterResume =
      await root.waitForRecord(pausedTopic, present = true, within = IdleTimeout)
    check persistedAfterResume.isSome()
    await net.waitForFilterSubscriptionHealth(healthy = true)
    let gotEvents = await events.waitForEvents(TestTimeout)
    check:
      gotEvents
      events.receivedMessages.len == 1
      events.receivedMessages[0].payload == gapMsg.payload
      events.receivedSources == @[MessageSource.History]
    # A resume of a node that is not paused is a no-op.
    let secondResume = await net.subscriber.resume()
    check secondResume.isOk()

    # Wait for topic records to return online so pause writes a fresh WAL frame.
    let onlineAfterResume = await root.waitForRecord(
      topic,
      present = true,
      state = Opt.some(TopicRecordState.Online),
      within = IdleTimeout,
    )
    check onlineAfterResume.isSome()

    # Blocked WAL checkpoint fails pause(0) and retries flush on the next pause(0).
    let readerDb = SqliteDatabase.new(root / "messaging.db").expect("open reader db")
    var readerOpen = true
    defer:
      if readerOpen:
        let rbRes = readerDb.query("ROLLBACK;", NoopRowHandler)
        check rbRes.isOk()
        readerDb.close()
    let beginRes = readerDb.query("BEGIN;", NoopRowHandler)
    let readRes = readerDb.query("SELECT count(*) FROM kv;", NoopRowHandler)
    check:
      beginRes.isOk()
      readRes.isOk()

    let subscriberBrokerCtx = net.subscriber.waku.brokerCtx
    var pauseErrors: seq[EventNodeError]
    var nodeErrorListener = EventNodeError
      .listen(
        subscriberBrokerCtx,
        proc(evt: EventNodeError) {.async: (raises: []).} =
          if evt.kind == NodeErrorKind.PauseFailed:
            pauseErrors.add(evt)
        ,
      )
      .expect("listen EventNodeError")
    defer:
      let listener = nodeErrorListener
      nodeErrorListener.reset()
      await EventNodeError.dropListener(subscriberBrokerCtx, listener)

    let pauseStub = StubBlockingService()
    node.switch.services.add(pauseStub)
    pauseStub.stopEntered = newAsyncEvent()
    pauseStub.stopRelease = newAsyncEvent()
    pauseStub.blockStopOnce = true

    # A delayed pause superseded mid-teardown by resume does not emit PauseFailed.
    let supersededDelayed =
      await net.subscriber.pause(disconnectAfter = chronos.milliseconds(10))
    check supersededDelayed.isOk()
    let supersededReached = await pauseStub.stopEntered.wait().withTimeout(TestTimeout)
    check supersededReached
    let supersedeResumeFut = net.subscriber.resume()
    pauseStub.stopRelease.fire()
    let supersedeResumeRes = await supersedeResumeFut
    check:
      supersedeResumeRes.isOk()
      pauseErrors.len == 0
      net.subscriber.lifecycleState == LifecycleState.Running

    let onlineAfterSupersede = await root.waitForRecord(
      topic,
      present = true,
      state = Opt.some(TopicRecordState.Online),
      within = IdleTimeout,
    )
    check onlineAfterSupersede.isSome()

    let delayedFromRunning =
      await net.subscriber.pause(disconnectAfter = chronos.milliseconds(15))
    check delayedFromRunning.isOk()
    checkUntilTimeout:
      pauseErrors.len == 1
    check:
      pauseErrors.anyIt(
        it.details == @[("disconnectAfterMs", "15")] and
          "could not pause: failed to flush persistency:" in it.message and
          "WAL checkpoint" in it.message
      )
      net.subscriber.lifecycleState == LifecycleState.Paused
      not net.subscriber.pauseFlushed

    let retryBlockedPause = await net.subscriber.pause(disconnectAfter = ZeroDuration)
    check:
      "WAL checkpoint" in retryBlockedPause.errorOr("")
      pauseErrors.len == 1
      not net.subscriber.pauseFlushed

    let delayedRetryPause =
      await net.subscriber.pause(disconnectAfter = chronos.milliseconds(25))
    check delayedRetryPause.isOk()
    checkUntilTimeout:
      pauseErrors.len == 2
    check pauseErrors.anyIt(
      it.details == @[("disconnectAfterMs", "25")] and
        "could not pause: failed to flush persistency:" in it.message and
        "WAL checkpoint" in it.message
    )

    let commitRes = readerDb.query("COMMIT;", NoopRowHandler)
    check commitRes.isOk()
    readerDb.close()
    readerOpen = false

    let retryUnblockedPause = await net.subscriber.pause(disconnectAfter = ZeroDuration)
    check:
      retryUnblockedPause.isOk()
      net.subscriber.pauseFlushed
      pauseErrors.len == 2

    # Unsubscribing while paused persists on clean stop even before backfill start.
    client.recvService.backfill.started = false
    client.unsubscribe(pausedTopic).expect("unsubscribe while paused")
    let stopWhilePaused = await net.subscriber.stop()
    net.subscriber = nil
    let recordsAfterStop = await root.storedRecords()
    check:
      stopWhilePaused.isOk()
      (TestShard, pausedTopic) notin recordsAfterStop

  asyncTest "Edge: a resume before the disconnect delay leaves the node untouched":
    privateAccess(LogosDelivery)
    let topic = ContentTopic("/waku/2/recv-edge-pause-delay/proto")
    let net = await setupNetwork(
      topic,
      messaging = requiredAnonymity(),
      mode = LogosDeliveryMode.Edge,
      remoteFilter = true,
    )
    defer:
      await net.teardown()
    let node = net.subscriber.waku.node
    await node.connectToNodes(@[net.storeNodePeerInfo])
    await net.waitForFilterSubscriptionHealth(healthy = true)

    let pauseDelayed = await net.subscriber.pause(disconnectAfter = 1.hours)
    let resumed = await net.subscriber.resume()
    check:
      pauseDelayed.isOk()
      resumed.isOk()
      net.subscriber.pauseDelayFut.isNil()
      net.subscriber.lifecycleState == LifecycleState.Running
      node.switch.isConnected(net.storeNodePeerInfo.peerId)
      node.subscriptionManager.edgeFilterPeerCount(TestShard) == 1

    # Immediate pause right after cancelling a delayed pause still pauses cleanly.
    let pauseNow = await net.subscriber.pause(disconnectAfter = ZeroDuration)
    check:
      pauseNow.isOk()
      net.subscriber.lifecycleState == LifecycleState.Paused
      net.subscriber.waku.isEdgePaused()

  asyncTest "edge immediate pause coalesces delayed pause cancels resume and serializes races":
    privateAccess(LogosDelivery)
    let topic = ContentTopic("/waku/2/recv-edge-pause-race/proto")
    let net = await setupNetwork(
      topic,
      messaging = requiredAnonymity(),
      mode = LogosDeliveryMode.Edge,
      remoteFilter = true,
    )
    defer:
      await net.teardown()
    let client = net.subscriber.messagingClient
    let node = net.subscriber.waku.node
    await node.connectToNodes(@[net.storeNodePeerInfo])
    await net.waitForFilterSubscriptionHealth(healthy = true)

    # Shortening a pending delayed pause replaces the longer timer.
    let longDelay = await net.subscriber.pause(disconnectAfter = 1.hours)
    let shortDelay =
      await net.subscriber.pause(disconnectAfter = chronos.milliseconds(50))
    check:
      longDelay.isOk()
      shortDelay.isOk()
    checkUntilTimeout:
      net.subscriber.lifecycleState == LifecycleState.Paused
    let resumeAfterShort = await net.subscriber.resume()
    check resumeAfterShort.isOk()
    await net.waitForFilterSubscriptionHealth(healthy = true)

    let delayed = await net.subscriber.pause(disconnectAfter = 1.hours)
    check:
      delayed.isOk()
      not net.subscriber.pauseDelayFut.isNil()
      not net.subscriber.waku.isEdgePaused()

    let immediate = await net.subscriber.pause(disconnectAfter = ZeroDuration)
    check:
      immediate.isOk()
      net.subscriber.pauseDelayFut.isNil()
      net.subscriber.waku.isEdgePaused()
      not node.switch.isConnected(net.storeNodePeerInfo.peerId)

    let stubSvc = StubBlockingService()
    node.switch.services.add(stubSvc)

    # A send during pause teardown fails with NotConnected before reaching SendService.
    let resumeForSendCheck = await net.subscriber.resume()
    check resumeForSendCheck.isOk()
    await net.waitForFilterSubscriptionHealth(healthy = true)
    stubSvc.stopEntered = newAsyncEvent()
    stubSvc.stopRelease = newAsyncEvent()
    stubSvc.blockStopOnce = true
    let teardownPauseFut = net.subscriber.pause(disconnectAfter = ZeroDuration)
    let teardownReached = await stubSvc.stopEntered.wait().withTimeout(TestTimeout)
    check teardownReached
    let sendDuringTeardown = await client.send(
      MessageEnvelope.init(topic, "mid teardown".toBytes(), ephemeral = true)
    )
    stubSvc.stopRelease.fire()
    let teardownPauseRes = await teardownPauseFut
    check:
      teardownPauseRes.isOk()
      sendDuringTeardown.isErr()
      sendDuringTeardown.error.kind == SendErrorKind.NotConnected

    # Positive-delay pause during resume waits instead of cancelling at 0 ms.
    stubSvc.startEntered = newAsyncEvent()
    stubSvc.startRelease = newAsyncEvent()
    stubSvc.blockStartOnce = true
    let resumeDuringDelayFut = net.subscriber.resume()
    let delayResumeReached = await stubSvc.startEntered.wait().withTimeout(TestTimeout)
    check delayResumeReached
    let delayedWhileResuming = await net.subscriber.pause(disconnectAfter = 1.hours)
    stubSvc.startRelease.fire()
    let resumeDuringDelayRes = await resumeDuringDelayFut
    check:
      delayedWhileResuming.isOk()
      resumeDuringDelayRes.isOk()
      not net.subscriber.waku.isEdgePaused()
      not net.subscriber.pauseDelayFut.isNil()
    let cancelDelayPause = await net.subscriber.pause(disconnectAfter = ZeroDuration)
    check cancelDelayPause.isOk()

    # External cancel of resume rolls transport back to paused before releasing lock.
    stubSvc.startEntered = newAsyncEvent()
    stubSvc.startRelease = newAsyncEvent()
    stubSvc.blockStartOnce = true
    let extCancelResume = net.subscriber.resume()
    let extReached = await stubSvc.startEntered.wait().withTimeout(TestTimeout)
    check extReached
    extCancelResume.cancelSoon()
    stubSvc.startRelease.fire()
    let extCancelDone = await allFutures(extCancelResume).withTimeout(TestTimeout)
    check:
      extCancelDone
      extCancelResume.cancelled()
      net.subscriber.lifecycleState == LifecycleState.Paused
      net.subscriber.waku.isEdgePaused()

    # Concurrent R1 -> P1 -> R2 while R1 is suspended in switch.start:
    # P1 cancels R1 and is superseded by R2, so P1 never reports ok while node wakes.
    stubSvc.startEntered = newAsyncEvent()
    stubSvc.startRelease = newAsyncEvent()
    stubSvc.blockStartOnce = true
    let stopCallsBefore = stubSvc.stopCalls
    let r1 = net.subscriber.resume()
    let resumeReached = await stubSvc.startEntered.wait().withTimeout(TestTimeout)
    check resumeReached
    let p1 = net.subscriber.pause(disconnectAfter = ZeroDuration)
    let r2 = net.subscriber.resume()
    stubSvc.startRelease.fire()
    let r1Res = await r1
    let p1Res = await p1
    let r2Res = await r2
    check:
      "cancelled" in r1Res.errorOr("")
      "cancelled" in p1Res.errorOr("")
      r2Res.isOk()
      stubSvc.stopCalls > stopCallsBefore
      net.subscriber.lifecycleState == LifecycleState.Running
      not net.subscriber.waku.isEdgePaused()

    # Concurrent P2 -> R3 -> P3 while P2 is suspended in switch.stop:
    # R3 must return cancelled instead of resuming behind P3.
    stubSvc.stopEntered = newAsyncEvent()
    stubSvc.stopRelease = newAsyncEvent()
    stubSvc.blockStopOnce = true
    let p2 = net.subscriber.pause(disconnectAfter = ZeroDuration)
    let p2Reached = await stubSvc.stopEntered.wait().withTimeout(TestTimeout)
    check p2Reached
    let r3 = net.subscriber.resume()
    let p3 = net.subscriber.pause(disconnectAfter = ZeroDuration)
    stubSvc.stopRelease.fire()
    let p2Res = await p2
    let r3Res = await r3
    let p3Res = await p3
    check:
      p2Res.isOk()
      "cancelled" in r3Res.errorOr("")
      p3Res.isOk()
      net.subscriber.lifecycleState == LifecycleState.Paused
      net.subscriber.waku.isEdgePaused()

    # Positive-delay pause while resume is queued behind pause(0) still arms the timer.
    let resumeBeforeDelayedQueue = await net.subscriber.resume()
    check resumeBeforeDelayedQueue.isOk()
    stubSvc.stopEntered = newAsyncEvent()
    stubSvc.stopRelease = newAsyncEvent()
    stubSvc.blockStopOnce = true
    let pQueued = net.subscriber.pause(disconnectAfter = ZeroDuration)
    let pQueuedReached = await stubSvc.stopEntered.wait().withTimeout(TestTimeout)
    check pQueuedReached
    let rQueued = net.subscriber.resume()
    # Delay must exceed QUIC transport stop (~300 ms) so rQueued finishes before firing.
    let delayedAfterQueued =
      await net.subscriber.pause(disconnectAfter = chronos.milliseconds(800))
    stubSvc.stopRelease.fire()
    let pQueuedRes = await pQueued
    let rQueuedRes = await rQueued
    check:
      delayedAfterQueued.isOk()
      "cancelled" in pQueuedRes.errorOr("")
      rQueuedRes.isOk()
    checkUntilTimeout:
      net.subscriber.lifecycleState == LifecycleState.Paused

    # Cancelling a queued resume while pause(0) runs does not fail pause(0).
    let resumeBeforeCancelQueue = await net.subscriber.resume()
    check resumeBeforeCancelQueue.isOk()
    stubSvc.stopEntered = newAsyncEvent()
    stubSvc.stopRelease = newAsyncEvent()
    stubSvc.blockStopOnce = true
    let pUnpoisoned = net.subscriber.pause(disconnectAfter = ZeroDuration)
    let pUnpoisonedReached = await stubSvc.stopEntered.wait().withTimeout(TestTimeout)
    check pUnpoisonedReached
    let rCancelled = net.subscriber.resume()
    rCancelled.cancelSoon()
    let rCancelledDone = await allFutures(rCancelled).withTimeout(TestTimeout)
    stubSvc.stopRelease.fire()
    let pUnpoisonedRes = await pUnpoisoned
    check:
      rCancelledDone
      rCancelled.cancelled()
      pUnpoisonedRes.isOk()
      net.subscriber.lifecycleState == LifecycleState.Paused

  asyncTest "edge pause stops discv5 and mix loops and reports mix not running":
    privateAccess(Discv5PeerDiscovery)
    privateAccess(WakuDiscoveryV5)
    var kernelConf = defaultTestWakuNodeConf(mode = LogosDeliveryMode.Edge)
    kernelConf.discv5Discovery = Opt.some(true)
    kernelConf.mix = Opt.some(true)
    kernelConf.mixAllowAllAddresses = true
    kernelConf.quicSupport = false
    var edge: LogosDelivery
    lockNewGlobalBrokerContext:
      edge = (
        await LogosDelivery.new(
          nodeConf(kernelConf, backfillOverrides(enabled = false))
        )
      ).expect("create edge")
      edge.shortenIntervals()
      (await edge.start()).expect("start edge")
    defer:
      let stopRes = await edge.stop()
      check stopRes.isOk()

    check:
      not edge.waku.wakuDiscv5.isNil()
      not edge.waku.node.wakuMix.isNil()
      edge.waku.node.wakuMix.started
      edge.waku.discv5Discovery.running

    let discLoopBefore = edge.waku.wakuDiscv5.searchLoopHandle
    let pauseRes = await edge.pause(disconnectAfter = ZeroDuration)
    let mixHealthPaused = edge.waku.reportedProtocolHealth(WakuProtocol.MixProtocol)
    check:
      pauseRes.isOk()
      edge.waku.isEdgePaused()
      edge.waku.wakuDiscv5.isNil()
      not edge.waku.node.wakuMix.started
      not edge.waku.discv5Discovery.running
      discLoopBefore.finished()
      edge.waku.enrReconcileLoopHandle.isNil()
      mixHealthPaused.health == HealthStatus.NOT_READY
      mixHealthPaused.desc == Opt.some("Node is paused")

    let resumeRes = await edge.resume()
    check:
      resumeRes.isOk()
      not edge.waku.isEdgePaused()
      not edge.waku.wakuDiscv5.isNil()
      edge.waku.node.wakuMix.started
      edge.waku.discv5Discovery.running
      not edge.waku.enrReconcileLoopHandle.isNil()

  asyncTest "edge pause stops metrics server and log loop rebinds ephemeral port and guards direct RLN health":
    privateAccess(Waku)
    var kernelConf = defaultTestWakuNodeConf(mode = LogosDeliveryMode.Edge)
    kernelConf.quicSupport = false
    kernelConf.metricsServer = true
    kernelConf.metricsServerPort = 0'u16
    var edge: LogosDelivery
    lockNewGlobalBrokerContext:
      edge = (
        await LogosDelivery.new(
          nodeConf(kernelConf, backfillOverrides(enabled = false))
        )
      ).expect("create edge")
      edge.shortenIntervals()
      (await edge.start()).expect("start edge")
    defer:
      let stopRes = await edge.stop()
      check stopRes.isOk()

    # Attach a stub RLN plugin to check direct RequestProtocolHealth while paused.
    edge.waku.node.rlnPlugin = Opt.some(
      RlnPlugin(
        name: "stub",
        isReady: proc(): Future[bool] {.async: (raises: [CancelledError]).} =
          return true,
      )
    )
    let firstMetricsPort = edge.waku.node.ports.metrics
    check:
      firstMetricsPort != 0'u16
      not edge.waku.metricsServer.isNil()
      not edge.waku.metricsLogHandle.isNil()

    let pauseRes = await edge.pause(disconnectAfter = ZeroDuration)
    let rlnHealthPaused =
      await RequestProtocolHealth.request(edge.waku.brokerCtx, RlnRelayProtocol)
    check:
      pauseRes.isOk()
      edge.waku.metricsServer.isNil()
      edge.waku.metricsLogHandle.isNil()
      rlnHealthPaused.isOk()
      rlnHealthPaused.get().healthStatus.health == HealthStatus.NOT_READY
      rlnHealthPaused.get().healthStatus.desc == Opt.some("Node is paused")

    # Occupy the previous ephemeral metrics port so resume must rebind Port(0).
    let occupier = createStreamServer(initTAddress("127.0.0.1", Port(firstMetricsPort)))
    defer:
      await occupier.closeWait()

    let resumeRes = await edge.resume()
    check:
      resumeRes.isOk()
      not edge.waku.metricsServer.isNil()
      not edge.waku.metricsLogHandle.isNil()
      edge.waku.node.ports.metrics != firstMetricsPort

    # LogosDelivery.stop rejects pause and resume before beforeLayers runs.
    var pauseDuringStopErr = ""
    var resumeDuringStopErr = ""
    let stopRes = await edge.stop(
      beforeLayers = proc(): Future[void] {.async: (raises: []), gcsafe.} =
        try:
          pauseDuringStopErr = (await edge.pause(ZeroDuration)).errorOr("")
          resumeDuringStopErr = (await edge.resume()).errorOr("")
        except CatchableError:
          discard
    )
    check:
      stopRes.isOk()
      pauseDuringStopErr.len > 0
      resumeDuringStopErr.len > 0

  asyncTest "a pause of a Core node is an error":
    privateAccess(LogosDelivery)
    let net = await setupNetwork(ContentTopic("/waku/2/recv-core-pause/proto"))
    defer:
      await net.teardown()

    let paused = await net.subscriber.pause()
    check paused.isErr()
    check paused.error.contains("only an edge node can be paused")
    check net.subscriber.pauseDelayFut.isNil()

    # Non-relay node with server Store mounted is not a pausable edge node.
    var storeConf = defaultTestWakuNodeConf(mode = LogosDeliveryMode.Edge)
    storeConf.quicSupport = false
    storeConf.store = Opt.some(true)
    var storeNode: LogosDelivery
    lockNewGlobalBrokerContext:
      storeNode = (
        await LogosDelivery.new(nodeConf(storeConf, backfillOverrides(enabled = false)))
      ).expect("create non-relay store node")
      (await storeNode.start()).expect("start non-relay store node")
    defer:
      let stopRes = await storeNode.stop()
      check stopRes.isOk()
    let pausedStore = await storeNode.pause(disconnectAfter = ZeroDuration)
    check "only an edge node can be paused" in pausedStore.errorOr("")

  asyncTest "pause with keepReceiving delivers live messages transitions modes and backfills on resume":
    privateAccess(BackfillState)
    let topic = ContentTopic("/waku/2/recv-keep-receiving/proto")
    let root = createTempDir("recv-api-keep-receiving-", "")
    defer:
      removeDir(root)
    let net = await setupNetwork(
      topic,
      root,
      messaging =
        MessagingConf(backfill: true, anonymityLevel: AnonymityLevel.Preferred),
      mode = LogosDeliveryMode.Edge,
      remoteFilter = true,
    )
    defer:
      await net.teardown()
    let subscriber = net.subscriber
    let client = subscriber.messagingClient
    let node = subscriber.waku.node
    let events = net.events
    node.subscriptionManager.edgeFilterSubLoopDebounce = chronos.milliseconds(50)
    node.subscriptionManager.edgeFilterPausedPingInterval = chronos.milliseconds(350)

    await node.connectToNodes(@[net.storeNodePeerInfo])
    await net.waitForFilterSubscriptionHealth(healthy = true)
    let initialCaughtUp = await net.caughtUp()
    check initialCaughtUp

    let keepPause =
      await subscriber.pause(disconnectAfter = ZeroDuration, keepReceiving = true)
    check:
      keepPause.isOk()
      subscriber.lifecycleState == LifecycleState.Paused
      not subscriber.waku.isEdgePaused()
      subscriber.waku.isKeepReceivingPaused()
      not node.wakuMix.isNil() and not node.wakuMix.started
      not subscriber.waku.mixReady()
      node.switch.isConnected(net.storeNodePeerInfo.peerId)
      net.filterSubscriptionHealthy()

    # Outgoing messaging sends are refused while paused with keepReceiving.
    let refusedSend = await client.send(
      MessageEnvelope.init(topic, "refused".toBytes(), ephemeral = true)
    )
    check refusedSend.isErr() and refusedSend.error.kind == SendErrorKind.NotConnected

    # Live message published while paused with keepReceiving arrives live.
    let liveWireMsg = WakuMessage(
      payload: "live-while-paused".toBytes(),
      contentTopic: topic,
      version: 0,
      timestamp: now(),
    )
    let livePub = await net.publisher.publish(Opt.some(TestShard), liveWireMsg)
    check livePub.isOk()
    let gotRawLive = await events.waitForEvents(TestTimeout)
    check:
      gotRawLive
      events.receivedMessages.mapIt(it.payload) == @[liveWireMsg.payload]
      events.receivedSources == @[MessageSource.Live]

    # Live subscribe and unsubscribe apply while paused with keepReceiving.
    let dynTopic = ContentTopic("/waku/2/recv-keep-dyn/proto")
    let dynSub = await client.subscribe(dynTopic)
    check dynSub.isOk()
    let edgePeerId = node.peerInfo.peerId
    checkUntilTimeout:
      edgePeerId in
        net.storeNode.wakuFilter.subscriptions.findSubscribedPeers(TestShard, dynTopic)
    events.targetCount = 2
    events.receivedEvent.clear()
    let dynMsg = WakuMessage(
      payload: "dyn-live".toBytes(),
      contentTopic: dynTopic,
      version: 0,
      timestamp: now(),
    )
    let dynPub = await net.publisher.publish(Opt.some(TestShard), dynMsg)
    check dynPub.isOk()
    let gotDynMsg = await events.waitForEvents(TestTimeout)
    check gotDynMsg
    let dynUnsub = client.unsubscribe(dynTopic)
    check dynUnsub.isOk()
    checkUntilTimeout:
      edgePeerId notin
        net.storeNode.wakuFilter.subscriptions.findSubscribedPeers(TestShard, dynTopic)

    # Filter outage during keepReceiving records a gap without backfilling yet.
    await net.storeNode.peerManager.disconnectNode(edgePeerId)
    await net.waitForFilterSubscriptionHealth(healthy = false)
    let keepOutageGapMsg = await net.archiveAt(topic, now(), "gap-during-keep-outage")
    let noKeepBackfillYet = await events.nothingMore(2, chronos.milliseconds(200))
    check noKeepBackfillYet
    node.peerManager.addPeer(net.storeNodePeerInfo)
    await net.waitForFilterSubscriptionHealth(healthy = true)
    check client.recvService.backfill.task.isNil()

    # Upgrading keepReceiving pause to silent pause disconnects sockets at once.
    let silentPause =
      await subscriber.pause(disconnectAfter = ZeroDuration, keepReceiving = false)
    check:
      silentPause.isOk()
      subscriber.waku.isEdgePaused()
      not subscriber.waku.isKeepReceivingPaused()
      not node.switch.isConnected(net.storeNodePeerInfo.peerId)

    # Silent-pause subscribe followed by live unsubscribe after wake stays ordered.
    let transientTopic = ContentTopic("/waku/2/recv-keep-transient/proto")
    let transientSub = await client.subscribe(transientTopic)
    check transientSub.isOk()

    let gapMsg = await net.archiveAt(topic, now(), "gap-during-silent-pause")
    let noSilentLeak = await events.nothingMore(2, chronos.milliseconds(200))
    check noSilentLeak

    # Switching silent pause to keepReceiving wakes filter delivery before returning.
    node.peerManager.addServicePeer(net.storeNodePeerInfo, WakuFilterSubscribeCodec)
    events.targetCount = 3
    events.receivedEvent.clear()
    let wakeKeepPause =
      await subscriber.pause(disconnectAfter = ZeroDuration, keepReceiving = true)
    check net.filterSubscriptionHealthy()
    let transientUnsub = client.unsubscribe(transientTopic)
    check:
      wakeKeepPause.isOk()
      transientUnsub.isOk()
      not subscriber.waku.isEdgePaused()
      subscriber.waku.isKeepReceivingPaused()
      not node.wakuMix.started
      not subscriber.waku.mixReady()
      client.recvService.backfill.task.isNil()
    checkUntilTimeout:
      edgePeerId notin
        net.storeNode.wakuFilter.subscriptions.findSubscribedPeers(
          TestShard, transientTopic
        )

    let liveAfterWake = WakuMessage(
      payload: "live-after-wake".toBytes(),
      contentTopic: topic,
      version: 0,
      timestamp: now(),
    )
    let pubRes = await net.publisher.publish(Opt.some(TestShard), liveAfterWake)
    check pubRes.isOk()
    let gotLiveAfterWake = await events.waitForEvents(TestTimeout)
    check:
      gotLiveAfterWake
      events.receivedMessages.mapIt(it.payload) ==
        @[liveWireMsg.payload, dynMsg.payload, liveAfterWake.payload]
      events.receivedSources ==
        @[MessageSource.Live, MessageSource.Live, MessageSource.Live]

    # Resume backfills both outage gaps without keeping transientTopic.
    events.targetCount = 5
    events.receivedEvent.clear()
    let resumeRes = await subscriber.resume()
    let gotBackfill = await events.waitForEvents(TestTimeout)
    let finalCaughtUp = await net.caughtUp()
    check:
      resumeRes.isOk()
      subscriber.lifecycleState == LifecycleState.Running
      not subscriber.waku.isKeepReceivingPaused()
      gotBackfill
      finalCaughtUp
      events.receivedMessages.anyIt(it.payload == keepOutageGapMsg.payload)
      events.receivedMessages.anyIt(it.payload == gapMsg.payload)
      (TestShard, transientTopic) notin client.recvService.backfill.records
      events.receivedSources ==
        @[
          MessageSource.Live, MessageSource.Live, MessageSource.Live,
          MessageSource.History, MessageSource.History,
        ]

  asyncTest "Edge: a topic on a shard with no filter service is a gap, filled when the shard gets one":
    ## With two shards, `/recv-a/1` maps to shard 0 and `/recv-b/1` to shard 1.
    ## No service peer advertises shard 1, so its filter subscription stays
    ## down, and the node is in an outage until shard 1 gets a filter service.
    let topicA = ContentTopic("/recv-a/1/edge-two-shards/proto")
    let topicB = ContentTopic("/recv-b/1/edge-two-shards/proto")
    let root = createTempDir("recv-api-two-shards-", "")
    defer:
      removeDir(root)
    let net = await setupNetwork(
      topicA,
      root,
      messaging = requiredAnonymity(),
      mode = LogosDeliveryMode.Edge,
      remoteFilter = true,
      numShards = 2,
      storeNodeShards = @[0'u16],
    )
    defer:
      await net.teardown()
    let events = net.events
    await net.subscriber.waku.node.connectToNodes(@[net.storeNodePeerInfo])
    await net.waitForFilterSubscriptionHealth(healthy = true)
    check await net.caughtUp()
    check await events.nothingMore(0)
    # The subscribe of B puts live delivery in an outage, so B is a gap from its
    # subscribe, and A is a gap too.
    (await net.subscriber.messagingClient.subscribe(topicB)).expect("subscribe B")
    let recordB = await root.waitForRecord(topicB, present = true, SecondShard)
    check recordB.get().state == TopicRecordState.Offline
    check not net.filterSubscriptionHealthy(SecondShard)
    let gapMsg = await net.archiveAt(
      topicB, now(), "archived before a filter service for its shard", SecondShard
    )
    # Shard 1 gets its filter service. The worker fills the gap of B.
    let filterNode = await newFilterServiceNode(1'u16)
    defer:
      await filterNode.stop()
    let healthyB = net.waitForFilterSubscriptionHealth(healthy = true, SecondShard)
    await net.subscriber.waku.node.connectToNodes(
      @[filterNode.peerInfo.toRemotePeerInfo()]
    )
    await healthyB
    check await events.waitForEvents(TestTimeout)
    check events.receivedMessages.len == 1 and
      events.receivedMessages[0].payload == gapMsg.payload
    check events.receivedSources == @[MessageSource.History]
    check await net.caughtUp()
    check await events.nothingMore(1)

  asyncTest "messaging runs without durable storage":
    ## Phase 1: a started node with `:memory:` keeps the records in memory.
    block:
      var node: LogosDelivery
      lockNewGlobalBrokerContext:
        node = (await LogosDelivery.new(testNodeConf(createApiNodeConf()))).expect(
          "create node"
        )
        node.shortenIntervals()
        (await node.start()).expect("start node")
      check GetPersistency.request(node.waku.brokerCtx).isOk()
      let topic = ContentTopic("/waku/2/recv-memory-only/proto")
      (await node.messagingClient.subscribe(topic)).expect("subscribe")
      check await node.caughtUp()
      check node.isRunning()
      (await node.stop()).expect("stop node")
      check not node.isRunning()
    ## Phase 2: no Persistency provider (transport not started). Messaging
    ## starts, and the records stay in memory.
    block:
      var node: LogosDelivery
      lockNewGlobalBrokerContext:
        node = (await LogosDelivery.new(testNodeConf(createApiNodeConf()))).expect(
          "create node"
        )
        node.shortenIntervals()
      check GetPersistency.request(node.waku.brokerCtx).isErr()
      check node.messagingClient.start().isOk()
      (
        await node.messagingClient.subscribe(
          ContentTopic("/waku/2/recv-no-provider/proto")
        )
      ).expect("subscribe")
      check await node.caughtUp()
      check node.isRunning()
      await node.messagingClient.stop()
      check not node.isRunning()
    ## Phase 3: an out-of-range backfill setting fails node creation. The
    ## full range checks are in the unit test.
    let bad = MessagingConf(backfillRequestTimeoutSec: 0)
    lockNewGlobalBrokerContext:
      check (await LogosDelivery.new(nodeConf(createApiNodeConf(), bad))).isErr()
    ## Phase 4: a job whose file path is a directory keeps the records in
    ## memory, with a warning. The node keeps running.
    block:
      let root = createTempDir("recv-api-badjob-", "")
      defer:
        removeDir(root)
      createDir(root / "messaging.db")
      var conf = createApiNodeConf()
      conf.localStoragePath = root
      var node: LogosDelivery
      lockNewGlobalBrokerContext:
        node = (await LogosDelivery.new(nodeConf(conf, backfillOverrides()))).expect(
          "create node"
        )
        node.shortenIntervals()
        (await node.start()).expect("start node")
      (await node.messagingClient.subscribe(ContentTopic("/waku/2/recv-bad-job/proto"))).expect(
        "subscribe"
      )
      check await node.caughtUp()
      check node.isRunning()
      (await node.stop()).expect("stop node")
