{.used.}

import std/[algorithm, sequtils, strutils]
import chronos, results, stew/byteutils, testutils/unittests, brokers/broker_context
import
  logos_delivery,
  logos_delivery/messaging/messaging_client_lifecycle,
  logos_delivery/messaging/api/history_query {.all.},
  logos_delivery/waku/
    [waku_core, waku_node, node/peer_manager, waku_archive/driver, api/publish],
  ../testlib/[testasync, wakucore, wakunode, wakunodeconf],
  ../waku_archive/archive_utils

const
  HistoryTopic = ContentTopic("/test/1/history-query/proto")
  OtherTopic = ContentTopic("/test/1/history-other/proto")
  OneHour = chronos.hours(1).nanos
  OneDay = chronos.days(1).nanos
  BaseTime = Timestamp(1_700_000_000_000_000_000'i64)

type
  TestStore = object
    node: WakuNode
    driver: ArchiveDriver
    peer: RemotePeerInfo

  HistoryTestEnv = ref object
    store: TestStore
    client: LogosDelivery
    pubsubTopic: PubsubTopic

  CorruptFailoverEnv = ref object
    badStore: TestStore
    goodStore: TestStore
    client: LogosDelivery
    goodHash: WakuMessageHash
    badHits: int

proc startTestStore(shard: uint16): Future[TestStore] {.async.} =
  var node: WakuNode
  var driver: ArchiveDriver
  lockNewGlobalBrokerContext:
    node = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    driver = newSqliteArchiveDriver()
    node.mountArchive(driver).expect("mountArchive")
    node.mountMetadata(TestClusterId, @[shard]).expect("mountMetadata")
    await node.mountStore()
    await node.start()
  return TestStore(node: node, driver: driver, peer: node.peerInfo.toRemotePeerInfo())

proc stopTestStore(store: TestStore) {.async.} =
  await store.node.stop()
  let closeDriver = await store.driver.close()
  check closeDriver.isOk()

proc startEdgeClient(
    numShards: uint16 = 2'u16, extraShards: seq[uint16] = @[]
): Future[LogosDelivery] {.async.} =
  var cliConf = defaultTestNodeConf(LogosDeliveryMode.Edge, numShards)
  cliConf.kernel.quicSupport = false
  var conf = resolveCliConf(cliConf).expect("resolveCliConf")
  conf.kernelConf.networkConf.extraListenShards = extraShards
  var client: LogosDelivery
  lockNewGlobalBrokerContext:
    client = (await LogosDelivery.new(conf)).expect("LogosDelivery.new")
  (await client.start()).expect("LogosDelivery.start")
  return client

proc connectStorePeer(
    client: LogosDelivery, store: TestStore, shard: uint16
) {.async.} =
  client.waku.node.peerManager.addPeer(store.peer)
  await client.waku.node.connectToNodes(@[store.peer])
  let peerStore = client.waku.node.peerManager.switch.peerStore
  checkUntilTimeout:
    WakuStoreCodec in peerStore[ProtoBook][store.peer.peerId] and
      peerStore.getPeer(store.peer.peerId).supportsShard(TestClusterId, shard)

proc findTopicForShard(
    client: LogosDelivery, prefix: string, shardId: uint16
): ContentTopic =
  let want = RelayShard(clusterId: TestClusterId, shardId: shardId).toPubsubTopic()
  for i in 0 ..< 64:
    let candidate = ContentTopic("/" & prefix & "-" & $i & "/1/chat/proto")
    if client.waku.resolvePubsubTopic(candidate).valueOr("") == want:
      return candidate
  doAssert false, "no content topic resolved to shard " & $shardId

proc putStoreMsg(
    driver: ArchiveDriver,
    shard: PubsubTopic,
    payload: string,
    ts: Timestamp,
    topic: ContentTopic = HistoryTopic,
): Future[WakuMessageHash] {.async.} =
  let msg = fakeWakuMessage(payload = payload.toBytes(), contentTopic = topic, ts = ts)
  let msgHash = computeMessageHash(shard, msg)
  let inserted = (await driver.put(msgHash, shard, msg)).expect("put archived message")
  check inserted
  return msgHash

proc setupCorruptFailoverEnv(): Future[CorruptFailoverEnv] {.async.} =
  let badStore = await startTestStore(0'u16)
  let goodStore = await startTestStore(0'u16)
  let shard0 = RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
  let goodHash =
    await putStoreMsg(goodStore.driver, shard0, "authentic", BaseTime + 100)
  let spoofedMsg = fakeWakuMessage(
    payload = "spoofed".toBytes(), contentTopic = HistoryTopic, ts = BaseTime + 100
  )
  let env =
    CorruptFailoverEnv(badStore: badStore, goodStore: goodStore, goodHash: goodHash)
  badStore.node.wakuStore.requestHandler = proc(
      req: StoreQueryRequest
  ): Future[StoreQueryResult] {.async, gcsafe.} =
    inc env.badHits
    return ok(
      StoreQueryResponse(
        messages: @[
          WakuMessageKeyValue(
            messageHash: goodHash,
            message: Opt.some(spoofedMsg),
            pubsubTopic: Opt.some(shard0),
          )
        ]
      )
    )
  env.client = await startEdgeClient(2'u16)
  # Connect only badStore first so rankStorePeers tries it before failing over.
  env.client.waku.node.peerManager.addPeer(goodStore.peer)
  await env.client.connectStorePeer(badStore, 0'u16)
  return env

proc teardown(env: CorruptFailoverEnv) {.async.} =
  let closeClient = await env.client.close()
  check closeClient.isOk()
  await env.goodStore.stopTestStore()
  await env.badStore.stopTestStore()

proc setupHistoryEnv(
    mode = LogosDeliveryMode.Core, numShards: uint16 = 1'u16
): Future[HistoryTestEnv] {.async.} =
  let store = await startTestStore(0'u16)
  var conf = defaultTestNodeConf(mode, numShards)
  conf.kernel.quicSupport = false
  conf.kernel.storenode = $store.peer.addrs[0] & "/p2p/" & $store.peer.peerId

  var client: LogosDelivery
  lockNewGlobalBrokerContext:
    client = (await LogosDelivery.new(conf)).expect("LogosDelivery.new")
  (await client.start()).expect("LogosDelivery.start")

  let pubsubTopic = client.waku.resolvePubsubTopic(HistoryTopic).expect("resolve shard")
  return HistoryTestEnv(store: store, client: client, pubsubTopic: pubsubTopic)

proc teardown(env: HistoryTestEnv) {.async.} =
  let closeClient = await env.client.close()
  check closeClient.isOk()
  await env.store.stopTestStore()

proc putArchived(
    env: HistoryTestEnv,
    payload: string,
    ts: Timestamp,
    topic: ContentTopic = HistoryTopic,
): Future[WakuMessageHash] {.async.} =
  return await putStoreMsg(env.store.driver, env.pubsubTopic, payload, ts, topic)

proc makeKv(
    shard: PubsubTopic,
    payload: string,
    ts: Timestamp,
    topic: ContentTopic = HistoryTopic,
): WakuMessageKeyValue =
  let msg = fakeWakuMessage(payload = payload.toBytes(), contentTopic = topic, ts = ts)
  return WakuMessageKeyValue(
    messageHash: computeMessageHash(shard, msg),
    message: Opt.some(msg),
    pubsubTopic: Opt.some(shard),
  )

suite "Messaging API queryHistory":
  test "validateHistoryQuery checks topic UTF-8 bounds and cursor":
    let validRange = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    let noCursor = Opt.none(HistoryCursor)
    var validHash: WakuMessageHash
    validHash[0] = 1'u8

    check:
      validateHistoryQuery(HistoryTopic, validRange, noCursor).isOk()
      validateHistoryQuery(
        HistoryTopic, TimeRange(startTime: 0, endTime: MaxHistoryQueryRange), noCursor
      )
        .isOk()
      validateHistoryQuery(
        HistoryTopic,
        TimeRange(startTime: Timestamp.high - 10, endTime: Timestamp.high),
        noCursor,
      )
        .isOk()
      validateHistoryQuery(
        HistoryTopic,
        validRange,
        Opt.some(HistoryCursor(timestamp: Timestamp(0), messageHash: validHash)),
      )
        .isOk()
      validateHistoryQuery(
        HistoryTopic,
        validRange,
        Opt.some(HistoryCursor(timestamp: BaseTime, messageHash: validHash)),
      )
        .isOk()

    for (topic, tr, cur, want) in [
      (ContentTopic(""), validRange, noCursor, "contentTopic must not be empty"),
      (
        ContentTopic("/app/1/\xFF/proto"),
        validRange,
        noCursor,
        "contentTopic is not valid UTF-8",
      ),
      (
        HistoryTopic,
        TimeRange(startTime: -1, endTime: OneHour),
        noCursor,
        "startTime must not be negative",
      ),
      (
        HistoryTopic,
        TimeRange(startTime: BaseTime, endTime: BaseTime),
        noCursor,
        "endTime must be after startTime",
      ),
      (
        HistoryTopic,
        TimeRange(startTime: BaseTime, endTime: BaseTime - 1),
        noCursor,
        "endTime must be after startTime",
      ),
      (
        HistoryTopic,
        TimeRange(startTime: BaseTime, endTime: BaseTime + MaxHistoryQueryRange + 1),
        noCursor,
        "time range exceeds",
      ),
      (
        HistoryTopic,
        validRange,
        Opt.some(HistoryCursor(timestamp: -1, messageHash: validHash)),
        "cursor timestamp must not be negative",
      ),
      (
        HistoryTopic,
        validRange,
        Opt.some(HistoryCursor(timestamp: BaseTime, messageHash: EmptyWakuMessageHash)),
        "cursor messageHash must not be empty",
      ),
    ]:
      check want in validateHistoryQuery(topic, tr, cur).errorOr("")

  test "validateHistoryWindowRows rejects malformed Store responses":
    let shard = RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
    let otherShard =
      RelayShard(clusterId: TestClusterId, shardId: 1'u16).toPubsubTopic()
    let wStart = BaseTime
    let wEnd = BaseTime + OneHour
    let kv1 = makeKv(shard, "m1", wStart + 10)
    let kv2 = makeKv(shard, "m2", wStart + 20)
    let kv3 = makeKv(shard, "m3", wStart + 30)

    proc vr(
        resp: StoreQueryResponse,
        limit: int = 10,
        stepCursor = Opt.none(HistoryCursor),
        wireCursor = Opt.none(WakuMessageHash),
    ): Result[seq[HistoryMessage], string] =
      validateHistoryWindowRows(
        shard, HistoryTopic, wStart, wEnd, stepCursor, wireCursor, limit, resp
      )

    var forged = kv1
    forged.message = Opt.some(
      fakeWakuMessage(
        payload = "tampered".toBytes(), contentTopic = HistoryTopic, ts = wStart + 10
      )
    )
    var emptyHashKv = kv1
    emptyHashKv.messageHash = EmptyWakuMessageHash
    var noMsgKv = kv1
    noMsgKv.message = Opt.none(WakuMessage)
    var wrongShardKv = kv1
    wrongShardKv.pubsubTopic = Opt.some(otherShard)

    check:
      vr(StoreQueryResponse(messages: @[kv1, kv2])).isOk()
      "more messages" in
        vr(StoreQueryResponse(messages: @[kv1, kv2]), limit = 1).errorOr("")
      "empty message hash" in
        vr(StoreQueryResponse(messages: @[emptyHashKv])).errorOr("")
      "pubsub topic mismatch" in
        vr(StoreQueryResponse(messages: @[wrongShardKv])).errorOr("")
      "without a message" in vr(StoreQueryResponse(messages: @[noMsgKv])).errorOr("")
      "content topic mismatch" in
        vr(StoreQueryResponse(messages: @[makeKv(shard, "o", wStart + 10, OtherTopic)]))
        .errorOr("")
      "outside requested time range" in
        vr(StoreQueryResponse(messages: @[makeKv(shard, "e", wStart - 1)])).errorOr("")
      "outside requested time range" in
        vr(StoreQueryResponse(messages: @[makeKv(shard, "l", wEnd)])).errorOr("")
      "message hash mismatch" in vr(StoreQueryResponse(messages: @[forged])).errorOr("")
      "out of order" in vr(StoreQueryResponse(messages: @[kv2, kv1])).errorOr("")
      "out of order" in vr(StoreQueryResponse(messages: @[kv1, kv1])).errorOr("")
      "not past cursor" in
        vr(
          StoreQueryResponse(messages: @[kv1]),
          stepCursor = Opt.some(
            HistoryCursor(timestamp: wStart + 10, messageHash: kv1.messageHash)
          ),
        )
        .errorOr("")
      "empty but claims more" in
        vr(StoreQueryResponse(paginationCursor: Opt.some(kv1.messageHash))).errorOr("")
      "empty cursor" in
        vr(
          StoreQueryResponse(
            messages: @[kv1], paginationCursor: Opt.some(EmptyWakuMessageHash)
          )
        )
        .errorOr("")
      "cursor did not advance" in
        vr(
          StoreQueryResponse(
            messages: @[kv2], paginationCursor: Opt.some(kv1.messageHash)
          ),
          wireCursor = Opt.some(kv1.messageHash),
        )
        .errorOr("")
      "cursor does not match last row" in
        vr(
          StoreQueryResponse(
            messages: @[kv1, kv2], paginationCursor: Opt.some(kv3.messageHash)
          ),
          limit = 2,
        )
        .errorOr("")
      "cursor points to earlier row" in
        vr(
          StoreQueryResponse(
            messages: @[kv1, kv2], paginationCursor: Opt.some(kv1.messageHash)
          ),
          limit = 3,
        )
        .errorOr("")
      vr(
        StoreQueryResponse(
          messages: @[kv1, kv2], paginationCursor: Opt.some(kv2.messageHash)
        ),
        limit = 2,
      )
        .isOk()

  asyncTest "pages oldest first across 20 messages same timestamp startTime 0 and no live events":
    let env = await setupHistoryEnv()
    defer:
      await env.teardown()

    var liveEvents = 0
    let onLive = proc(event: MessageReceivedEvent) {.async: (raises: []).} =
      inc liveEvents
    let listener = MessageReceivedEvent.listen(env.client.waku.brokerCtx, onLive).expect(
        "listen MessageReceivedEvent"
      )
    defer:
      await MessageReceivedEvent.dropListener(env.client.waku.brokerCtx, listener)

    # Zero-timestamp message verifies startTime = 0 works without skipping.
    let h0 = await env.putArchived("m0", Timestamp(0))
    let pZero = (
      await env.client.messagingClient.queryHistory(
        HistoryTopic, TimeRange(startTime: Timestamp(0), endTime: Timestamp(100))
      )
    ).expect("queryHistory at startTime 0")
    check:
      pZero.messages.mapIt(it.messageHash) == @[h0]
      pZero.cursor.isNone()

    # 22 messages including a same-timestamp pair, plus another topic and endTime.
    var expected: seq[tuple[ts: Timestamp, msgHash: WakuMessageHash]]
    for i in 0 ..< 22:
      let ts =
        if i == 1:
          BaseTime + 100 # ties with i == 0
        else:
          BaseTime + 100 + Timestamp(i * 10)
      let h = await env.putArchived("msg-" & $i, ts)
      expected.add((ts, h))
    expected.sort do(a, b: tuple[ts: Timestamp, msgHash: WakuMessageHash]) -> int:
      cmpRow(a.ts, a.msgHash, b.ts, b.msgHash)

    let _ = await env.putArchived("other", BaseTime + 150, OtherTopic)
    let _ = await env.putArchived("exclusive-end", BaseTime + OneHour)

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    let page1 =
      (await env.client.messagingClient.queryHistory(HistoryTopic, tr)).expect("page1")
    check:
      page1.messages.len == int(HistoryPageSize)
      page1.cursor.isSome()
      page1.messages.mapIt(it.messageHash) ==
        expected[0 ..< int(HistoryPageSize)].mapIt(it.msgHash)

    let page2 = (
      await env.client.messagingClient.queryHistory(HistoryTopic, tr, page1.cursor)
    ).expect("page2")
    check:
      page2.messages.mapIt(it.messageHash) ==
        expected[int(HistoryPageSize) .. ^1].mapIt(it.msgHash)
      page2.cursor.isNone()
      liveEvents == 0

    # Cursor at endTime returns empty; cursor before startTime resumes at startTime.
    let atEnd = (
      await env.client.messagingClient.queryHistory(
        HistoryTopic,
        tr,
        Opt.some(HistoryCursor(timestamp: tr.endTime, messageHash: expected[0].msgHash)),
      )
    ).expect("cursor at end")
    let beforeStart = (
      await env.client.messagingClient.queryHistory(
        HistoryTopic,
        tr,
        Opt.some(
          HistoryCursor(timestamp: BaseTime - 1, messageHash: expected[0].msgHash)
        ),
      )
    ).expect("cursor before start")
    check:
      atEnd.messages.len == 0
      atEnd.cursor.isNone()
      beforeStart.messages.mapIt(it.messageHash) == page1.messages.mapIt(it.messageHash)

    # Multi-day pagination across 24h windows (exact 20-row window + cross-window page).
    const MultiDayTopic = ContentTopic("/test/1/history-query/multiday")
    var mdHashes: seq[WakuMessageHash]
    for i in 0 ..< int(HistoryPageSize):
      mdHashes.add(
        await env.putArchived("d0-" & $i, BaseTime + 100 + Timestamp(i), MultiDayTopic)
      )
    for i in 0 ..< 5:
      mdHashes.add(
        await env.putArchived(
          "d1-" & $i, BaseTime + OneDay + 100 + Timestamp(i), MultiDayTopic
        )
      )
    for i in 0 ..< 18:
      mdHashes.add(
        await env.putArchived(
          "d20-" & $i, BaseTime + 20 * OneDay + 100 + Timestamp(i), MultiDayTopic
        )
      )
    let _ = await env.putArchived("d21", BaseTime + 21 * OneDay, MultiDayTopic)

    let mdRange = TimeRange(startTime: BaseTime, endTime: BaseTime + 21 * OneDay)
    let md1 = (await env.client.messagingClient.queryHistory(MultiDayTopic, mdRange)).expect(
      "md1"
    )
    let md2 = (
      await env.client.messagingClient.queryHistory(MultiDayTopic, mdRange, md1.cursor)
    ).expect("md2")
    let md3 = (
      await env.client.messagingClient.queryHistory(MultiDayTopic, mdRange, md2.cursor)
    ).expect("md3")
    check:
      md1.messages.mapIt(it.messageHash) == mdHashes[0 ..< 20]
      md1.cursor.isSome()
      md2.messages.mapIt(it.messageHash) == mdHashes[20 ..< 40]
      md2.cursor.isSome()
      md3.messages.mapIt(it.messageHash) == mdHashes[40 .. ^1]
      md3.cursor.isNone()

    # >20 messages at one identical timestamp + 19-row tie burst after a cursor.
    const SameTsTopic = ContentTopic("/test/1/history-query/samets")
    var sameTsHashes: seq[WakuMessageHash]
    for i in 0 ..< 23:
      sameTsHashes.add(await env.putArchived("tie-" & $i, BaseTime + 500, SameTsTopic))
    sameTsHashes.sort do(a, b: WakuMessageHash) -> int:
      cmp(a, b)
    let st1 =
      (await env.client.messagingClient.queryHistory(SameTsTopic, tr)).expect("st1")
    let st2 = (
      await env.client.messagingClient.queryHistory(SameTsTopic, tr, st1.cursor)
    ).expect("st2")
    check:
      st1.messages.mapIt(it.messageHash) == sameTsHashes[0 ..< 20]
      st2.messages.mapIt(it.messageHash) == sameTsHashes[20 .. ^1]
      st2.cursor.isNone()

    const BurstTopic = ContentTopic("/test/1/history-query/burst")
    for i in 0 ..< 18:
      let _ =
        await env.putArchived("b-pre-" & $i, BaseTime + 10 + Timestamp(i), BurstTopic)
    for i in 0 ..< 2:
      let _ = await env.putArchived("b-t0-" & $i, BaseTime + 100, BurstTopic)
    var burstT1: seq[WakuMessageHash]
    for i in 0 ..< 19:
      burstT1.add(await env.putArchived("b-t1-" & $i, BaseTime + 101, BurstTopic))
    burstT1.sort do(a, b: WakuMessageHash) -> int:
      cmp(a, b)
    let burstLast = await env.putArchived("b-t2", BaseTime + 102, BurstTopic)
    let bp1 =
      (await env.client.messagingClient.queryHistory(BurstTopic, tr)).expect("bp1")
    let bp2 = (
      await env.client.messagingClient.queryHistory(BurstTopic, tr, bp1.cursor)
    ).expect("bp2")
    check:
      bp1.messages.len == 20
      bp2.messages.mapIt(it.messageHash) == burstT1 & @[burstLast]
      bp2.cursor.isNone()

  asyncTest "resumes statelessly when failover Store peer lacks cursor row":
    let storeA = await startTestStore(0'u16)
    let storeB = await startTestStore(0'u16)
    defer:
      await storeB.stopTestStore()
      await storeA.stopTestStore()

    let shard0 = RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
    var hashes: seq[WakuMessageHash]
    for i in 0 ..< 41:
      let ts = BaseTime + 100 + Timestamp(i * 10)
      let h = await putStoreMsg(storeA.driver, shard0, "a-" & $i, ts)
      hashes.add(h)
      if i >= int(HistoryPageSize):
        # Store B holds 21 rows after page 1's cursor row, omitting the cursor row.
        let _ = await putStoreMsg(storeB.driver, shard0, "a-" & $i, ts)

    let client = await startEdgeClient(1'u16)
    defer:
      let closeClient = await client.close()
      check closeClient.isOk()
    await client.connectStorePeer(storeA, 0'u16)

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    let p1 = (await client.messagingClient.queryHistory(HistoryTopic, tr)).expect("p1")
    check:
      p1.messages.mapIt(it.messageHash) == hashes[0 ..< int(HistoryPageSize)]
      p1.cursor.isSome()

    # Stop storeA and connect storeB (21 rows left, cursor row absent).
    await storeA.node.stop()
    checkUntilTimeout:
      not client.waku.node.switch.isConnected(storeA.peer.peerId)
    await client.connectStorePeer(storeB, 0'u16)

    let p2 = (await client.messagingClient.queryHistory(HistoryTopic, tr, p1.cursor)).expect(
      "p2 failover"
    )
    check:
      p2.messages.mapIt(it.messageHash) ==
        hashes[int(HistoryPageSize) ..< 2 * int(HistoryPageSize)]
      p2.cursor.isSome()

    let p3 = (await client.messagingClient.queryHistory(HistoryTopic, tr, p2.cursor)).expect(
      "p3 tail"
    )
    check:
      p3.messages.mapIt(it.messageHash) == @[hashes[^1]]
      p3.cursor.isNone()

    # Dropping a tail row on decode escalates the follow-up scan limit cleanly.
    var shortCalls = 0
    var followLimit = Opt.none(uint64)
    let row0 = makeKv(shard0, "s0", BaseTime + 10)
    let rowDropped = makeKv(shard0, "s1-dropped", BaseTime + 20)
    let row2 = makeKv(shard0, "s2", BaseTime + 30)
    storeB.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      inc shortCalls
      if shortCalls == 1:
        return ok(
          StoreQueryResponse(
            messages: @[row0], paginationCursor: Opt.some(rowDropped.messageHash)
          )
        )
      followLimit = req.paginationLimit
      return ok(StoreQueryResponse(messages: @[row0, row2]))
    let shortPage =
      (await client.messagingClient.queryHistory(HistoryTopic, tr)).expect("short page")
    check:
      shortPage.messages.mapIt(it.messageHash) == @[row0.messageHash, row2.messageHash]
      shortCalls == 2
      followLimit == Opt.some(MaxPageSize)

  asyncTest "merges extraListenShards and caps stateless scan pages":
    let store0 = await startTestStore(0'u16)
    let store1 = await startTestStore(1'u16)
    defer:
      await store1.stopTestStore()
      await store0.stopTestStore()

    let client = await startEdgeClient(2'u16, extraShards = @[1'u16])
    defer:
      let closeClient = await client.close()
      check closeClient.isOk()

    let topic = client.findTopicForShard("merge", 0'u16)
    let shard0 = RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
    let shard1 = RelayShard(clusterId: TestClusterId, shardId: 1'u16).toPubsubTopic()

    var expected: seq[WakuMessageHash]
    for i in 0 ..< 24:
      let ts = BaseTime + 100 + Timestamp(i * 10)
      let driver = if (i mod 2) == 0: store0.driver else: store1.driver
      let shard = if (i mod 2) == 0: shard0 else: shard1
      expected.add(await putStoreMsg(driver, shard, "m-" & $i, ts, topic))

    await client.connectStorePeer(store0, 0'u16)
    await client.connectStorePeer(store1, 1'u16)

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    let p1 = (await client.messagingClient.queryHistory(topic, tr)).expect("p1")
    check:
      p1.messages.mapIt(it.messageHash) == expected[0 ..< int(HistoryPageSize)]
      p1.cursor.isSome()

    let p2 =
      (await client.messagingClient.queryHistory(topic, tr, p1.cursor)).expect("p2")
    check:
      p2.messages.mapIt(it.messageHash) == expected[int(HistoryPageSize) .. ^1]
      p2.cursor.isNone()

    # Cap stateless scans when a peer returns only rows <= activeCursor at scanStart.
    var capRows: seq[WakuMessageKeyValue]
    for i in 0 ..< MaxStatelessScanPagesPerWindow:
      capRows.add(makeKv(shard0, "tie-" & $i, BaseTime + 50, topic))
    capRows.sort do(a, b: WakuMessageKeyValue) -> int:
      cmp(a.messageHash, b.messageHash)
    var highHash: WakuMessageHash
    for b in highHash.mitems():
      b = 0xFF'u8
    check cmp(capRows[^1].messageHash, highHash) < 0

    var capCalls = 0
    var allFollowupsPaged = true
    store0.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      if capCalls > 0 and req.paginationCursor.isNone():
        allFollowupsPaged = false
      let idx = min(capCalls, capRows.high)
      inc capCalls
      let kv = capRows[idx]
      return ok(
        StoreQueryResponse(messages: @[kv], paginationCursor: Opt.some(kv.messageHash))
      )
    let capErr = (
      await client.messagingClient.queryHistory(
        topic,
        tr,
        Opt.some(HistoryCursor(timestamp: BaseTime + 50, messageHash: highHash)),
      )
    ).errorOr("")
    check:
      "stateless scan page limit" in capErr
      capCalls == MaxStatelessScanPagesPerWindow
      allFollowupsPaged

  asyncTest "fails on a row of a corrupt Store peer":
    let env = await setupCorruptFailoverEnv()
    defer:
      await env.teardown()

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    let res = await env.client.messagingClient.queryHistory(HistoryTopic, tr)
    check:
      env.badHits == 1
      "store row message hash mismatch" in res.errorOr("")

  asyncTest "stop then start cancels blocked query without leaking CancelledError":
    let env = await setupHistoryEnv()
    defer:
      await env.teardown()

    let entered = newAsyncEvent()
    let release = newAsyncEvent()
    env.store.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      entered.fire()
      await release.wait()
      return ok(StoreQueryResponse())
    defer:
      release.fire()

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)

    # External cancel propagates CancelledError while node stays started.
    let extFut = env.client.messagingClient.queryHistory(HistoryTopic, tr)
    let extReached = await entered.wait().withTimeout(chronos.seconds(5))
    check extReached
    if not extReached:
      return
    await extFut.cancelAndWait()
    check extFut.cancelled()

    # Stopping actively cancels the blocked RPC before release fires.
    entered.clear()
    let stopFut = env.client.messagingClient.queryHistory(HistoryTopic, tr)
    let stopReached = await entered.wait().withTimeout(chronos.seconds(5))
    check stopReached
    if not stopReached:
      return
    let staleEpoch = env.client.messagingClient.historyStopEpoch
    await env.client.messagingClient.stop()
    let stopSettled = await stopFut.join().withTimeout(chronos.seconds(2))
    check stopSettled
    if not stopSettled:
      return
    check "node is not started" in stopFut.read().errorOr("")

    # Stale stopEpoch is rejected after restart even with started == true.
    release.fire()
    env.client.messagingClient.start().expect("restart messagingClient")
    var staleHits = 0
    env.store.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      inc staleHits
      return ok(StoreQueryResponse())
    let abaErr = (
      await env.client.messagingClient.runTrackedStoreQuery(
        StoreQueryRequest(includeData: true), staleEpoch, @[env.pubsubTopic]
      )
    ).errorOr("")
    check:
      "node is not started" in abaErr
      staleHits == 0

    # Queries after restart succeed cleanly.
    let afterRestart = (await env.client.messagingClient.queryHistory(HistoryTopic, tr)).expect(
      "after restart"
    )
    check afterRestart.messages.len == 0
