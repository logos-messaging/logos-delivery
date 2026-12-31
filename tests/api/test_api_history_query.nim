{.used.}

import std/[algorithm, importutils, sequtils, sets, strutils]
import chronos, results, stew/byteutils, testutils/unittests, brokers/broker_context
import
  logos_delivery,
  logos_delivery/messaging/messaging_client_lifecycle,
  logos_delivery/messaging/api/history_query {.all.},
  logos_delivery/messaging/delivery_service/history_service {.all.},
  logos_delivery/messaging/delivery_service/recv_service/backfill,
  logos_delivery/waku/[
    waku_core,
    waku_node,
    node/peer_manager,
    waku_archive/driver,
    api/publish,
    api/store,
    api/subscriptions,
  ],
  ../testlib/[testasync, wakucore, wakunode, wakunodeconf],
  ../waku_archive/archive_utils

privateAccess(HistoryService)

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

func cursorOf(timestamp: Timestamp, messageHash: WakuMessageHash): HistoryCursor =
  return HistoryCursor(
    positions: @[HistoryPosition(timestamp: timestamp, messageHash: messageHash)]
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
        HistoryTopic, TimeRange(startTime: 0, endTime: MaxQueryTimeRange), noCursor
      )
        .isOk()
      validateHistoryQuery(
        HistoryTopic,
        TimeRange(startTime: Timestamp.high - 10, endTime: Timestamp.high),
        noCursor,
      )
        .isOk()
      validateHistoryQuery(
        HistoryTopic, validRange, Opt.some(cursorOf(Timestamp(0), validHash))
      )
        .isOk()
      validateHistoryQuery(
        HistoryTopic, validRange, Opt.some(cursorOf(BaseTime, validHash))
      )
        .isOk()
      # A shard from which no message came yet has an empty position.
      validateHistoryQuery(
        HistoryTopic,
        validRange,
        Opt.some(
          HistoryCursor(
            positions: @[
              HistoryPosition(timestamp: BaseTime, messageHash: validHash),
              HistoryPosition(),
            ]
          )
        ),
      )
        .isOk()
      # One finished shard and one pending shard is valid, even without a hash yet.
      validateHistoryQuery(
        HistoryTopic,
        validRange,
        Opt.some(
          HistoryCursor(
            positions: @[
              HistoryPosition(done: true),
              HistoryPosition(timestamp: BaseTime, messageHash: validHash),
            ]
          )
        ),
      )
        .isOk()
      validateHistoryQuery(
        HistoryTopic,
        validRange,
        Opt.some(
          HistoryCursor(positions: @[HistoryPosition(done: true), HistoryPosition()])
        ),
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
        TimeRange(startTime: BaseTime, endTime: BaseTime + MaxQueryTimeRange + 1),
        noCursor,
        "time range exceeds the maximum hours: 24",
      ),
      (
        HistoryTopic,
        validRange,
        Opt.some(cursorOf(Timestamp(-1), validHash)),
        "cursor timestamp must not be negative",
      ),
      (HistoryTopic, validRange, Opt.some(HistoryCursor()), "cursor must not be empty"),
      (
        HistoryTopic,
        validRange,
        Opt.some(HistoryCursor(positions: @[HistoryPosition(), HistoryPosition()])),
        "cursor must not be empty",
      ),
      (
        HistoryTopic,
        validRange,
        Opt.some(cursorOf(BaseTime, EmptyWakuMessageHash)),
        "cursor position has a time and no message hash",
      ),
      (
        HistoryTopic,
        validRange,
        Opt.some(
          HistoryCursor(
            positions: @[
              HistoryPosition(timestamp: BaseTime, messageHash: validHash, done: true),
              HistoryPosition(done: true),
            ]
          )
        ),
        "cursor has no remaining shards",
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
    var sameTsPair =
      @[makeKv(shard, "tie-a", wStart + 15), makeKv(shard, "tie-b", wStart + 15)]
    sameTsPair.sort do(a, b: WakuMessageKeyValue) -> int:
      cmp(a.messageHash, b.messageHash)
    let kvTieLow = sameTsPair[0]
    let kvTieHigh = sameTsPair[1]

    proc vr(
        resp: StoreQueryResponse,
        limit: int = 10,
        stepCursor = Opt.none(HistoryPosition),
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
      vr(StoreQueryResponse(messages: @[forged])).errorOr("") ==
        "store row message hash mismatch at timestamp: " & $(wStart + 10)
      "out of order" in vr(StoreQueryResponse(messages: @[kv2, kv1])).errorOr("")
      "out of order" in vr(StoreQueryResponse(messages: @[kv1, kv1])).errorOr("")
      "out of order" in
        vr(StoreQueryResponse(messages: @[kvTieHigh, kvTieLow])).errorOr("")
      "not past cursor" in
        vr(
          StoreQueryResponse(messages: @[kv1]),
          stepCursor = Opt.some(
            HistoryPosition(timestamp: wStart + 10, messageHash: kv1.messageHash)
          ),
        )
        .errorOr("")
      "not past cursor" in
        vr(
          StoreQueryResponse(messages: @[kv1]),
          stepCursor = Opt.some(
            HistoryPosition(timestamp: wStart + 20, messageHash: kv2.messageHash)
          ),
        )
        .errorOr("")
      "not past cursor" in
        vr(
          StoreQueryResponse(messages: @[kvTieLow]),
          stepCursor = Opt.some(
            HistoryPosition(timestamp: wStart + 15, messageHash: kvTieHigh.messageHash)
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
      vr(StoreQueryResponse(messages: @[kv1, makeKv(shard, "end-minus-1", wEnd - 1)]))
        .isOk()
      vr(
        StoreQueryResponse(
          messages: @[kv1, kv2], paginationCursor: Opt.some(kv3.messageHash)
        ),
        limit = 3,
      )
        .isOk()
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

    # One call for each day: a day with one exact page, then a day with a short page.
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

    let day0 = TimeRange(startTime: BaseTime, endTime: BaseTime + OneDay)
    let day1 = TimeRange(startTime: BaseTime + OneDay, endTime: BaseTime + 2 * OneDay)
    let md0 =
      (await env.client.messagingClient.queryHistory(MultiDayTopic, day0)).expect("md0")
    let md1 =
      (await env.client.messagingClient.queryHistory(MultiDayTopic, day1)).expect("md1")
    let twoDays = await env.client.messagingClient.queryHistory(
      MultiDayTopic, TimeRange(startTime: BaseTime, endTime: BaseTime + 2 * OneDay)
    )
    check:
      md0.messages.mapIt(it.messageHash) == mdHashes[0 ..< 20]
      md0.cursor.isNone()
      md1.messages.mapIt(it.messageHash) == mdHashes[20 .. ^1]
      md1.cursor.isNone()
      "time range exceeds the maximum hours: 24" in twoDays.errorOr("")

  asyncTest "pages through more messages of one time than a Store query can return":
    let env = await setupHistoryEnv()
    defer:
      await env.teardown()

    var hashes: seq[WakuMessageHash]
    for i in 0 ..< int(MaxPageSize) + 5:
      hashes.add(await env.putArchived("tie-" & $i, BaseTime + 500))
    hashes.sort do(a, b: WakuMessageHash) -> int:
      cmp(a, b)

    var storeQueries = 0
    let archiveHandler = env.store.node.wakuStore.requestHandler
    env.store.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      inc storeQueries
      return await archiveHandler(req)

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    var got: seq[WakuMessageHash]
    var cursor = Opt.none(HistoryCursor)
    var calls = 0
    while calls < hashes.len:
      inc calls
      let page = await env.client.messagingClient.queryHistory(HistoryTopic, tr, cursor)
      check page.isOk()
      if page.isErr():
        break
      got.add(page.get().messages.mapIt(it.messageHash))
      cursor = page.get().cursor
      if cursor.isNone():
        break
    check:
      got == hashes
      calls == (hashes.len + int(HistoryPageSize) - 1) div int(HistoryPageSize)
      # One call makes one Store query.
      storeQueries == calls

  asyncTest "continues on another Store peer and fails when no Store peer has the cursor message":
    let storeA = await startTestStore(0'u16)
    let storeB = await startTestStore(0'u16)
    let storeC = await startTestStore(0'u16)
    var storeANodeStopped = false
    defer:
      await storeC.stopTestStore()
      await storeB.stopTestStore()
      if storeANodeStopped:
        let closeDriverA = await storeA.driver.close()
        check closeDriverA.isOk()
      else:
        await storeA.stopTestStore()

    let shard0 = RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
    var hashes: seq[WakuMessageHash]
    for i in 0 ..< 45:
      let ts = BaseTime + 100 + Timestamp(i * 10)
      hashes.add(await putStoreMsg(storeA.driver, shard0, "a-" & $i, ts))
      let _ = await putStoreMsg(storeB.driver, shard0, "a-" & $i, ts)
      if i >= 2 * int(HistoryPageSize):
        # Store C has the rows after the second page, and not its last row.
        let _ = await putStoreMsg(storeC.driver, shard0, "a-" & $i, ts)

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

    await storeA.node.stop()
    storeANodeStopped = true
    checkUntilTimeout:
      not client.waku.node.switch.isConnected(storeA.peer.peerId)
    await client.connectStorePeer(storeB, 0'u16)

    let p2 = (await client.messagingClient.queryHistory(HistoryTopic, tr, p1.cursor)).expect(
      "p2 from store B"
    )
    check:
      p2.messages.mapIt(it.messageHash) ==
        hashes[int(HistoryPageSize) ..< 2 * int(HistoryPageSize)]
      p2.cursor.isSome()

    # A node whose only Store peer does not have the last message of the second page.
    let clientC = await startEdgeClient(1'u16)
    defer:
      let closeClientC = await clientC.close()
      check closeClientC.isOk()
    await clientC.connectStorePeer(storeC, 0'u16)

    let p3 = await clientC.messagingClient.queryHistory(HistoryTopic, tr, p2.cursor)
    check "cursor not found" in p3.errorOr("")

  asyncTest "merges the pages of two shards and asks both at the same time":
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
    if p1.cursor.isSome():
      # The cursor has the last returned message of each shard.
      check p1.cursor.get().positions.mapIt(it.messageHash) ==
        @[expected[int(HistoryPageSize) - 2], expected[int(HistoryPageSize) - 1]]

    let p2 =
      (await client.messagingClient.queryHistory(topic, tr, p1.cursor)).expect("p2")
    check:
      p2.messages.mapIt(it.messageHash) == expected[int(HistoryPageSize) .. ^1]
      p2.cursor.isNone()

    # Each Store node answers only after the other one got its query.
    let entered0 = newAsyncEvent()
    let entered1 = newAsyncEvent()
    defer:
      entered0.fire()
      entered1.fire()
    store0.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      entered0.fire()
      await entered1.wait()
      return ok(StoreQueryResponse())
    store1.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      entered1.fire()
      await entered0.wait()
      return ok(StoreQueryResponse())
    let together = await client.messagingClient.queryHistory(topic, tr)
    check together.isOk()

    let ofOneShard = await client.messagingClient.queryHistory(
      topic, tr, Opt.some(cursorOf(BaseTime, expected[0]))
    )
    let badTopic =
      await client.messagingClient.queryHistory(ContentTopic("not-a-topic"), tr)
    check:
      "cursor is not for the shards" in ofOneShard.errorOr("")
      "could not resolve the shards" in badTopic.errorOr("")

  asyncTest "pages two shards with equal times and a shard that has no more rows":
    let store0 = await startTestStore(0'u16)
    let store1 = await startTestStore(1'u16)
    defer:
      await store1.stopTestStore()
      await store0.stopTestStore()
    let client = await startEdgeClient(2'u16, extraShards = @[1'u16])
    defer:
      let closeClient = await client.close()
      check closeClient.isOk()
    let topic = client.findTopicForShard("pages", 0'u16)
    let shard0 = RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
    let shard1 = RelayShard(clusterId: TestClusterId, shardId: 1'u16).toPubsubTopic()

    # The shard 1 has its rows between two groups of the shard 0.
    # The times 10 and 50 are on both shards.
    var expected: seq[tuple[ts: Timestamp, msgHash: WakuMessageHash]]
    for i in toSeq(1 .. 10) & toSeq(50 .. 75):
      let ts = BaseTime + Timestamp(i)
      expected.add((ts, await putStoreMsg(store0.driver, shard0, "a-" & $i, ts, topic)))
    for i in @[10] & toSeq(20 .. 45) & @[50]:
      let ts = BaseTime + Timestamp(i)
      expected.add((ts, await putStoreMsg(store1.driver, shard1, "b-" & $i, ts, topic)))
    expected.sort do(a, b: tuple[ts: Timestamp, msgHash: WakuMessageHash]) -> int:
      cmpRow(a.ts, a.msgHash, b.ts, b.msgHash)

    await client.connectStorePeer(store0, 0'u16)
    await client.connectStorePeer(store1, 1'u16)

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    var got: seq[WakuMessageHash]
    var cursor = Opt.none(HistoryCursor)
    var calls = 0
    while calls < expected.len:
      inc calls
      let page = await client.messagingClient.queryHistory(topic, tr, cursor)
      check page.isOk()
      if page.isErr():
        break
      got.add(page.get().messages.mapIt(it.messageHash))
      cursor = page.get().cursor
      if cursor.isNone():
        break
    check:
      got == expected.mapIt(it.msgHash)
      calls < expected.len

  asyncTest "holds the rows of a shard back while another shard has more rows":
    let store0 = await startTestStore(0'u16)
    let store1 = await startTestStore(1'u16)
    defer:
      await store1.stopTestStore()
      await store0.stopTestStore()
    let client = await startEdgeClient(2'u16, extraShards = @[1'u16])
    defer:
      let closeClient = await client.close()
      check closeClient.isOk()
    let topic = client.findTopicForShard("short", 0'u16)
    let shard0 = RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
    let shard1 = RelayShard(clusterId: TestClusterId, shardId: 1'u16).toPubsubTopic()

    # The shard 0 gives a page that is not full and says that it has more rows.
    # A Store client does that when it cannot decode one row of the page.
    var early: seq[WakuMessageKeyValue]
    for i in 1 ..< int(HistoryPageSize):
      early.add(makeKv(shard0, "a-" & $i, BaseTime + Timestamp(i), topic))
    let later = makeKv(shard0, "a-later", BaseTime + 50, topic)
    let other = makeKv(shard1, "b", BaseTime + 100, topic)
    store0.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      if req.paginationCursor.isNone():
        return ok(
          StoreQueryResponse(
            messages: early, paginationCursor: Opt.some(early[^1].messageHash)
          )
        )
      return ok(StoreQueryResponse(messages: @[later]))
    store1.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      return ok(StoreQueryResponse(messages: @[other]))

    await client.connectStorePeer(store0, 0'u16)
    await client.connectStorePeer(store1, 1'u16)

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    let p1 = await client.messagingClient.queryHistory(topic, tr)
    check p1.isOk()
    if p1.isErr():
      return
    let p2 = await client.messagingClient.queryHistory(topic, tr, p1.get().cursor)
    check:
      p1.get().messages.mapIt(it.messageHash) == early.mapIt(it.messageHash)
      p1.get().cursor.isSome()
      p2.isOk()
    if p2.isOk():
      check:
        p2.get().messages.mapIt(it.messageHash) ==
          @[later.messageHash, other.messageHash]
        p2.get().cursor.isNone()

    # When both shards have more rows, the earlier last row sets the page cutoff.
    let s0Rows = @[
      makeKv(shard0, "s0-1", BaseTime + 10, topic),
      makeKv(shard0, "s0-2", BaseTime + 40, topic),
      makeKv(shard0, "s0-3", BaseTime + 50, topic),
    ]
    let s0Next = makeKv(shard0, "s0-4", BaseTime + 60, topic)
    let s1Rows = @[
      makeKv(shard1, "s1-1", BaseTime + 20, topic),
      makeKv(shard1, "s1-2", BaseTime + 30, topic),
    ]
    let s1Next = makeKv(shard1, "s1-3", BaseTime + 35, topic)
    store0.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      if req.paginationCursor.isNone():
        return ok(
          StoreQueryResponse(
            messages: s0Rows, paginationCursor: Opt.some(s0Rows[^1].messageHash)
          )
        )
      return ok(StoreQueryResponse(messages: @[s0Rows[1], s0Rows[2], s0Next]))
    store1.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      if req.paginationCursor.isNone():
        return ok(
          StoreQueryResponse(
            messages: s1Rows, paginationCursor: Opt.some(s1Rows[^1].messageHash)
          )
        )
      return ok(StoreQueryResponse(messages: @[s1Next]))

    let b1 = (await client.messagingClient.queryHistory(topic, tr)).expect("b1")
    check:
      b1.messages.mapIt(it.messageHash) ==
        @[s0Rows[0].messageHash, s1Rows[0].messageHash, s1Rows[1].messageHash]
      b1.cursor.isSome()
    let b2 =
      (await client.messagingClient.queryHistory(topic, tr, b1.cursor)).expect("b2")
    check:
      b2.messages.mapIt(it.messageHash) ==
        @[
          s1Next.messageHash,
          s0Rows[1].messageHash,
          s0Rows[2].messageHash,
          s0Next.messageHash,
        ]
      b2.cursor.isNone()

  asyncTest "refuses a row at the end time":
    let env = await setupHistoryEnv()
    defer:
      await env.teardown()

    let endTime = BaseTime + OneHour
    let inRange = makeKv(env.pubsubTopic, "in", endTime - 1)
    let atEnd = makeKv(env.pubsubTopic, "end", endTime)
    env.store.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      return ok(StoreQueryResponse(messages: @[inRange, atEnd]))

    let tr = TimeRange(startTime: BaseTime, endTime: endTime)
    let res = await env.client.messagingClient.queryHistory(HistoryTopic, tr)
    check "store row outside requested time range" in res.errorOr("")

  asyncTest "a cancelled call waits for the Store queries of its shards":
    let store0 = await startTestStore(0'u16)
    let store1 = await startTestStore(1'u16)
    defer:
      await store1.stopTestStore()
      await store0.stopTestStore()
    let client = await startEdgeClient(2'u16, extraShards = @[1'u16])
    defer:
      let closeClient = await client.close()
      check closeClient.isOk()
    let topic = client.findTopicForShard("cancel", 0'u16)

    let entered0 = newAsyncEvent()
    let entered1 = newAsyncEvent()
    let release = newAsyncEvent()
    defer:
      release.fire()
    store0.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      entered0.fire()
      await release.wait()
      return ok(StoreQueryResponse())
    store1.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      entered1.fire()
      await release.wait()
      return ok(StoreQueryResponse())

    await client.connectStorePeer(store0, 0'u16)
    await client.connectStorePeer(store1, 1'u16)

    let call = client.messagingClient.queryHistory(
      topic, TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    )
    let got0 = await entered0.wait().withTimeout(chronos.seconds(5))
    let got1 = await entered1.wait().withTimeout(chronos.seconds(5))
    let tracked = client.messagingClient.historyService.activeQueries
    check:
      got0
      got1
      tracked.len == 2
    await call.cancelAndWait()
    check:
      call.cancelled()
      tracked.allIt(it.cancelled())
      client.messagingClient.historyService.activeQueries.len == 0

  test "the text form of a cursor gives the cursor back":
    var hash: WakuMessageHash
    hash[0] = 7'u8
    hash[31] = 9'u8
    let cursor = HistoryCursor(
      positions: @[
        HistoryPosition(timestamp: BaseTime + 1, messageHash: hash, done: true),
        HistoryPosition(),
      ]
    )
    let text = cursor.to0xHex()
    var badDone = text
    badDone[^1] = '2'
    check:
      text.hexToHistoryCursor() == Result[HistoryCursor, string].ok(cursor)
      "not hex" in "zz".hexToHistoryCursor().errorOr("")
      "wrong length" in "0x00".hexToHistoryCursor().errorOr("")
      "wrong length" in "".hexToHistoryCursor().errorOr("")
      "invalid done flag" in badDone.hexToHistoryCursor().errorOr("")

  asyncTest "skips an exhausted shard on later pages":
    let store0 = await startTestStore(0'u16)
    let store1 = await startTestStore(1'u16)
    defer:
      await store1.stopTestStore()
      await store0.stopTestStore()
    let client = await startEdgeClient(2'u16, extraShards = @[1'u16])
    defer:
      let closeClient = await client.close()
      check closeClient.isOk()
    let topic = client.findTopicForShard("done-shard", 0'u16)
    let shard0 = RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
    let shard1 = RelayShard(clusterId: TestClusterId, shardId: 1'u16).toPubsubTopic()

    var expected: seq[WakuMessageHash]
    expected.add(
      await putStoreMsg(store1.driver, shard1, "s1-early", BaseTime + 1, topic)
    )
    for i in 0 ..< 25:
      expected.add(
        await putStoreMsg(
          store0.driver, shard0, "s0-" & $i, BaseTime + 10 + Timestamp(i), topic
        )
      )

    var shard1Queries = 0
    let orig1 = store1.node.wakuStore.requestHandler
    store1.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      inc shard1Queries
      if shard1Queries > 1:
        return err(
          StoreError(
            kind: ErrorCode.BAD_RESPONSE,
            cause: "archive error: DRIVER_ERROR: cursor not found",
          )
        )
      return await orig1(req)

    await client.connectStorePeer(store0, 0'u16)
    await client.connectStorePeer(store1, 1'u16)

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    let p1 = (await client.messagingClient.queryHistory(topic, tr)).expect("p1")
    check:
      p1.messages.mapIt(it.messageHash) == expected[0 ..< int(HistoryPageSize)]
      p1.cursor.isSome()
      shard1Queries == 1
    if p1.cursor.isSome():
      check p1.cursor.get().positions.mapIt(it.done) == @[false, true]

    let p2 =
      (await client.messagingClient.queryHistory(topic, tr, p1.cursor)).expect("p2")
    check:
      p2.messages.mapIt(it.messageHash) == expected[int(HistoryPageSize) .. ^1]
      p2.cursor.isNone()
      shard1Queries == 1

  asyncTest "fails on a row of a corrupt Store peer":
    let env = await setupHistoryEnv()
    defer:
      await env.teardown()

    let goodHash = await env.putArchived("authentic", BaseTime + 100)
    let spoofedMsg = fakeWakuMessage(
      payload = "spoofed".toBytes(), contentTopic = HistoryTopic, ts = BaseTime + 100
    )
    var badHits = 0
    env.store.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      inc badHits
      return ok(
        StoreQueryResponse(
          messages: @[
            WakuMessageKeyValue(
              messageHash: goodHash,
              message: Opt.some(spoofedMsg),
              pubsubTopic: Opt.some(env.pubsubTopic),
            )
          ]
        )
      )

    let tr = TimeRange(startTime: BaseTime, endTime: BaseTime + OneHour)
    let res = await env.client.messagingClient.queryHistory(HistoryTopic, tr)
    check:
      badHits == 1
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
    let staleEpoch = env.client.messagingClient.historyService.stopEpoch
    await env.client.messagingClient.stop()
    let stopSettled = await stopFut.join().withTimeout(chronos.seconds(2))
    check stopSettled
    if not stopSettled:
      return
    check stopFut.completed()
    if stopFut.completed():
      check "node is not started" in stopFut.read().errorOr("")

    let whileStopped =
      await env.client.messagingClient.queryHistory(ContentTopic(""), tr)
    check "node is not started" in whileStopped.errorOr("")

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
      await env.client.messagingClient.historyService.query(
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

    # An epoch change while the Store RPC succeeds still fences the response.
    let postEntered = newAsyncEvent()
    let postRelease = newAsyncEvent()
    defer:
      postRelease.fire()
    env.store.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      postEntered.fire()
      await postRelease.wait()
      return ok(StoreQueryResponse())
    let postEpoch = env.client.messagingClient.historyService.stopEpoch
    let postFut = env.client.messagingClient.historyService.query(
      StoreQueryRequest(includeData: true), postEpoch, @[env.pubsubTopic]
    )
    let postReached = await postEntered.wait().withTimeout(chronos.seconds(5))
    check postReached
    if postReached:
      env.client.messagingClient.historyService.stopEpoch.inc()
      postRelease.fire()
      let postSettled = await postFut.join().withTimeout(chronos.seconds(2))
      check postSettled
      if postSettled and postFut.completed():
        check "node is not started" in postFut.read().errorOr("")
      else:
        check postFut.completed()

    # A slow Store peer fails after `queryTimeout`.
    let hang = newAsyncEvent()
    defer:
      hang.fire()
    env.store.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      await hang.wait()
      return ok(StoreQueryResponse())
    let origTimeout = env.client.messagingClient.historyService.queryTimeout
    env.client.messagingClient.historyService.queryTimeout = chronos.milliseconds(150)
    defer:
      env.client.messagingClient.historyService.queryTimeout = origTimeout
    let timeoutRes = await env.client.messagingClient.historyService.query(
      StoreQueryRequest(includeData: true),
      env.client.messagingClient.historyService.stopEpoch,
      @[env.pubsubTopic],
    )
    check "store query timed out" in timeoutRes.errorOr("")

suite "Messaging API queryMessage":
  test "validateQueryMessageHashes checks bounds UTF-8 empty hashes and dedup":
    var h1, h2: WakuMessageHash
    h1[0] = 1'u8
    h2[0] = 2'u8

    var tooMany = newSeq[WakuMessageHash](MaxQueryMessageHashes + 1)
    for i in 0 ..< tooMany.len:
      tooMany[i][0] = uint8((i mod 255) + 1)
      tooMany[i][1] = uint8(i div 255)

    let dedupRes =
      validateQueryMessageHashes(@[h1, h2, h1], Opt.none(ContentTopic)).expect("dedup")
    check:
      dedupRes.unique == @[h1, h2]
      dedupRes.requested == [h1, h2].toHashSet()
      validateQueryMessageHashes(
        tooMany[0 ..< MaxQueryMessageHashes], Opt.none(ContentTopic)
      )
        .isOk()
      "empty" in
        validateQueryMessageHashes(newSeq[WakuMessageHash](), Opt.none(ContentTopic))
        .errorOr("")
      "messageHashes exceeds the maximum: 100" in
        validateQueryMessageHashes(tooMany, Opt.none(ContentTopic)).errorOr("")
      "empty" in
        validateQueryMessageHashes(@[h1, EmptyWakuMessageHash], Opt.none(ContentTopic))
        .errorOr("")
      "contentTopic" in
        validateQueryMessageHashes(@[h1], Opt.some(ContentTopic(""))).errorOr("")
      "UTF-8" in
        validateQueryMessageHashes(@[h1], Opt.some(ContentTopic("\xFF\xFE"))).errorOr(
          ""
        )

  test "validateQueriedMessages verifies hashes and rejects malformed or extra rows":
    let shard = RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
    let kv1 = makeKv(shard, "one", BaseTime + 1_000)
    let kv2 = makeKv(shard, "two", BaseTime + 2_000)
    let kv3 = makeKv(shard, "unsolicited", BaseTime + 3_000, OtherTopic)
    let requested = [kv1.messageHash, kv2.messageHash].toHashSet()

    proc vm(resp: StoreQueryResponse): Result[seq[HistoryMessage], string] =
      validateQueriedMessages(requested, resp)

    var noTopic = kv1
    noTopic.pubsubTopic = Opt.none(PubsubTopic)
    var noMsg = kv1
    noMsg.message = Opt.none(WakuMessage)
    var tampered = kv1
    tampered.message = Opt.some(
      fakeWakuMessage(
        payload = "tampered".toBytes(),
        contentTopic = HistoryTopic,
        ts = BaseTime + 1_000,
      )
    )

    let validRes = vm(StoreQueryResponse(messages: @[kv1, kv2]))
    check:
      validRes.isOk()
      validRes.valueOr(@[]).mapIt(it.messageHash) == @[kv1.messageHash, kv2.messageHash]
      vm(
        StoreQueryResponse(
          messages: @[kv1, kv2], paginationCursor: Opt.some(kv2.messageHash)
        )
      )
        .isOk()
      "more messages" in vm(StoreQueryResponse(messages: @[kv1, kv2, kv3])).errorOr("")
      "not requested" in vm(StoreQueryResponse(messages: @[kv3])).errorOr("")
      "duplicate" in vm(StoreQueryResponse(messages: @[kv1, kv1])).errorOr("")
      "truncated" in
        vm(
          StoreQueryResponse(
            messages: @[kv1], paginationCursor: Opt.some(kv1.messageHash)
          )
        )
        .errorOr("")
      "without a pubsub topic" in
        vm(StoreQueryResponse(messages: @[noTopic])).errorOr("")
      "without a message" in vm(StoreQueryResponse(messages: @[noMsg])).errorOr("")
      "message hash mismatch" in
        vm(StoreQueryResponse(messages: @[tampered])).errorOr("")

  asyncTest "fetches single and batch messages by hash without live events":
    let env = await setupHistoryEnv()
    defer:
      await env.teardown()

    var emitted = 0
    let onLive = proc(event: MessageReceivedEvent) {.async: (raises: []).} =
      inc emitted
    let listener = MessageReceivedEvent.listen(env.client.waku.brokerCtx, onLive).expect(
        "listen MessageReceivedEvent"
      )
    defer:
      await MessageReceivedEvent.dropListener(env.client.waku.brokerCtx, listener)

    let h0 = await env.putArchived("hash-msg-0", BaseTime + 1_000)
    let h1 = await env.putArchived("hash-msg-1", BaseTime + 2_000)
    var missingHash: WakuMessageHash
    missingHash[0] = 0xAB'u8

    let foundNoTopic = (await env.client.messagingClient.queryMessage(h0)).expect(
      "queryMessage no topic"
    )
    let foundWithTopic = (
      await env.client.messagingClient.queryMessage(h0, Opt.some(HistoryTopic))
    ).expect("queryMessage with topic")
    let missingRes = (
      await env.client.messagingClient.queryMessage(missingHash, Opt.some(HistoryTopic))
    ).expect("queryMessage missing")
    let batchRes = (
      await env.client.messagingClient.queryMessages(
        @[h0, missingHash, h1, h0], Opt.some(HistoryTopic)
      )
    ).expect("queryMessages batch")
    let emptyHashErr =
      (await env.client.messagingClient.queryMessage(EmptyWakuMessageHash)).errorOr("")
    let badTopic = await env.client.messagingClient.queryMessage(
      h0, Opt.some(ContentTopic("not-a-topic"))
    )

    check:
      foundNoTopic.isSome()
      foundWithTopic.isSome()
      missingRes.isNone()
      batchRes.mapIt((it.messageHash, string.fromBytes(it.message.payload))).toHashSet() ==
        [(h0, "hash-msg-0"), (h1, "hash-msg-1")].toHashSet()
      "must not be empty" in emptyHashErr
      badTopic.isErr()
      emitted == 0
    if foundNoTopic.isSome():
      check string.fromBytes(foundNoTopic.get().payload) == "hash-msg-0"
    if foundWithTopic.isSome():
      check string.fromBytes(foundWithTopic.get().payload) == "hash-msg-0"

    (await env.client.stop()).expect("stop")
    let stoppedInvalidErr =
      (await env.client.messagingClient.queryMessage(EmptyWakuMessageHash)).errorOr("")
    check "node is not started" in stoppedInvalidErr

  asyncTest "routes queryMessage by shard and searches extraListenShards":
    let store0 = await startTestStore(0'u16)
    defer:
      await store0.stopTestStore()
    let store1 = await startTestStore(1'u16)
    defer:
      await store1.stopTestStore()

    var shard0Queries = 0
    var shard1Queries = 0
    var lastShard0Limit = Opt.none(uint64)
    var lastShard1Limit = Opt.none(uint64)
    var lastShard1Hashes: seq[WakuMessageHash]
    let orig0 = store0.node.wakuStore.requestHandler
    store0.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      inc shard0Queries
      lastShard0Limit = req.paginationLimit
      return await orig0(req)
    let orig1 = store1.node.wakuStore.requestHandler
    store1.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      inc shard1Queries
      lastShard1Limit = req.paginationLimit
      lastShard1Hashes = req.messageHashes
      return await orig1(req)

    let client = await startEdgeClient(2'u16, @[0'u16, 1'u16])
    defer:
      let closeClient = await client.close()
      check closeClient.isOk()
    await client.connectStorePeer(store0, 0'u16)
    await client.connectStorePeer(store1, 1'u16)

    let shard0Pubsub =
      RelayShard(clusterId: TestClusterId, shardId: 0'u16).toPubsubTopic()
    let shard1Pubsub =
      RelayShard(clusterId: TestClusterId, shardId: 1'u16).toPubsubTopic()
    let shard0Topic = client.findTopicForShard("msg0", 0'u16)
    let shard1Topic = client.findTopicForShard("msg1", 1'u16)

    let hOn0 = await putStoreMsg(
      store0.driver, shard0Pubsub, "on-shard-0", BaseTime + 6_000, shard0Topic
    )
    let hOn1 = await putStoreMsg(
      store1.driver, shard1Pubsub, "on-shard-1", BaseTime + 5_000, shard1Topic
    )

    # Primary shard resolves hOn1 and exits early without querying extra shard 0.
    let res = (await client.messagingClient.queryMessage(hOn1, Opt.some(shard1Topic))).expect(
      "queryMessage shard 1"
    )
    check:
      res.isSome()
      shard0Queries == 0
      shard1Queries == 1
    if res.isSome():
      check string.fromBytes(res.get().payload) == "on-shard-1"

    # Batch on shard0Topic deduplicates shard 0 and narrows pending on shard 1.
    let extraBatch = (
      await client.messagingClient.queryMessages(@[hOn0, hOn1], Opt.some(shard0Topic))
    ).expect("queryMessages extraListenShards")
    check:
      extraBatch.mapIt(it.messageHash).toHashSet() == [hOn0, hOn1].toHashSet()
      shard0Queries == 1
      lastShard0Limit == Opt.some(2'u64)
      lastShard1Limit == Opt.some(1'u64)
      lastShard1Hashes == @[hOn1]

  asyncTest "queryMessage fails on a row of a corrupt Store peer":
    let env = await setupHistoryEnv()
    defer:
      await env.teardown()

    let goodHash = await env.putArchived("authentic", BaseTime + 100)
    let spoofedMsg = fakeWakuMessage(
      payload = "spoofed".toBytes(), contentTopic = HistoryTopic, ts = BaseTime + 100
    )
    var badHits = 0
    env.store.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      inc badHits
      return ok(
        StoreQueryResponse(
          messages: @[
            WakuMessageKeyValue(
              messageHash: goodHash,
              message: Opt.some(spoofedMsg),
              pubsubTopic: Opt.some(env.pubsubTopic),
            )
          ]
        )
      )

    let res =
      await env.client.messagingClient.queryMessage(goodHash, Opt.some(HistoryTopic))
    check:
      badHits == 1
      "store row message hash mismatch" in res.errorOr("")

  asyncTest "queryMessage fails on a row that a Store peer moved to another pubsub topic":
    let env = await setupHistoryEnv()
    defer:
      await env.teardown()

    let sent = makeKv(env.pubsubTopic, "NOT approved", BaseTime + 10)
    # The hash has no mark between the pubsub topic and the payload.
    let moved = makeKv(PubsubTopic(env.pubsubTopic & "NOT "), "approved", BaseTime + 10)
    check moved.messageHash == sent.messageHash
    env.store.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      return ok(StoreQueryResponse(messages: @[moved]))

    let res = await env.client.messagingClient.queryMessage(sent.messageHash)
    check "not a shard of the network" in res.errorOr("")

  asyncTest "queryMessage with contentTopic fails on a row from another network shard":
    let store0 = await startTestStore(0'u16)
    defer:
      await store0.stopTestStore()
    let client = await startEdgeClient(2'u16)
    defer:
      let closeClient = await client.close()
      check closeClient.isOk()
    await client.connectStorePeer(store0, 0'u16)

    let topic0 = client.findTopicForShard("wrong-shard", 0'u16)
    let shard1 = RelayShard(clusterId: TestClusterId, shardId: 1'u16).toPubsubTopic()
    let onOtherShard = makeKv(shard1, "other-shard", BaseTime + 10, topic0)
    store0.node.wakuStore.requestHandler = proc(
        req: StoreQueryRequest
    ): Future[StoreQueryResult] {.async, gcsafe.} =
      return ok(StoreQueryResponse(messages: @[onOtherShard]))

    let res = await client.messagingClient.queryMessage(
      onOtherShard.messageHash, Opt.some(topic0)
    )
    check "not a shard of the content topic" in res.errorOr("")

  asyncTest "isNetworkShard takes the shards of the network and the extra listen shards":
    let client = await startEdgeClient(1'u16, @[32'u16])
    defer:
      let closeClient = await client.close()
      check closeClient.isOk()

    proc shardTopic(clusterId, shardId: uint16): PubsubTopic =
      RelayShard(clusterId: clusterId, shardId: shardId).toPubsubTopic()

    let prefix = "/waku/2/rs/" & $TestClusterId
    check:
      client.waku.isNetworkShard(shardTopic(TestClusterId, 0))
      client.waku.isNetworkShard(shardTopic(TestClusterId, 32))
      not client.waku.isNetworkShard(shardTopic(TestClusterId, 3))
      not client.waku.isNetworkShard(shardTopic(TestClusterId + 1, 0))
      not client.waku.isNetworkShard(PubsubTopic(prefix & "/00"))
      not client.waku.isNetworkShard(PubsubTopic(prefix & "/0/"))
      not client.waku.isNetworkShard(PubsubTopic(prefix))
      not client.waku.isNetworkShard(PubsubTopic("/waku/2/rs/"))
      not client.waku.isNetworkShard(PubsubTopic("/waku/2/rs"))
      not client.waku.isNetworkShard(PubsubTopic("/waku/2/default-waku/proto"))

    # Without auto-sharding, any well-formed shard topic is accepted.
    reset(client.waku.node.wakuAutoSharding)
    check:
      client.waku.isNetworkShard(shardTopic(TestClusterId + 1, 9))
      not client.waku.isNetworkShard(PubsubTopic(prefix & "/00"))
      not client.waku.isNetworkShard(PubsubTopic("/waku/2/default-waku/proto"))

suite "Backfill page fetch from a Store node":
  asyncTest "backfill fetches more messages of one timestamp than a Store page":
    let env = await setupHistoryEnv()
    defer:
      await env.teardown()

    # One timestamp has five more messages than one Store page.
    # One more message is later.
    let t0 = BaseTime + 500
    let stop = BaseTime + OneHour
    for i in 0 ..< int(MaxPageSize) + 5:
      discard await env.putArchived("tie-" & $i, t0)
    discard await env.putArchived("later", t0 + 1000)

    var requests: seq[(Timestamp, Timestamp, bool)]
    let query: BackfillQuery = proc(
        request: StoreQueryRequest
    ): Future[Result[StoreQueryResponse, string]] {.async.} =
      requests.add(
        (
          request.startTime.get(),
          request.endTime.get(),
          request.paginationCursor.isSome(),
        )
      )
      return await env.client.waku.storeQueryToAny(request, chronos.seconds(5))
    var got: seq[string]
    let collect: BackfillDeliver = proc(
        pubsubTopic: PubsubTopic, message: WakuMessage
    ): bool =
      got.add(string.fromBytes(message.payload))
      return true

    let topic: BackfillTopic = (env.pubsubTopic, HistoryTopic)
    var next = PageStart(timestamp: t0)
    while next.timestamp < stop and requests.len < 10:
      let fetched = await fetchPage(topic, next, stop, query, collect)
      check fetched.isOk()
      if fetched.isErr():
        break
      next = fetched.get()
    check:
      got.len == int(MaxPageSize) + 6
      got.deduplicate().len == got.len
      "later" in got
      # The second query has the Store cursor and asks for the one timestamp only.
      requests == @[(t0, stop, false), (t0, t0 + 1, true), (t0 + 1, stop, false)]
