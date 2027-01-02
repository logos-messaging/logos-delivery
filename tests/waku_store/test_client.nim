{.used.}

import
  results,
  std/[sets, sequtils, strutils],
  testutils/unittests,
  chronos,
  metrics,
  libp2p/crypto/crypto

import
  logos_delivery/waku/[
    node/peer_manager,
    waku_core,
    waku_store,
    waku_store/client {.all.},
    waku_store/protocol_metrics,
    waku_store/rpc_codec,
    common/paging,
  ],
  ../testlib/[wakucore, testasync, futures, fake_tcp_server],
  ./store_utils

type
  FailedWriteConnectionRef = ref object of Connection

  FailedReadConnectionRef = ref object of Connection

  FakeStore = ref object ## A store node that counts its queries.
    switch: Switch
    queries: int
    failing: bool ## answers with an error
    failError: Opt[StoreError] ## custom error when `failing` is true
    response: Opt[StoreQueryResponse] ## custom ok response when set
    allowAnswer: Future[void] ## answers after it completes, nil for no wait

method write(
    conn: FailedWriteConnectionRef, data: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  raise newException(LPStreamError, "test write failure")

method write(
    conn: FailedReadConnectionRef, data: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  discard

method readOnce(
    conn: FailedReadConnectionRef, pbytes: pointer, nbytes: int
): Future[int] {.async: (raises: [CancelledError, LPStreamError]).} =
  raise newException(LPStreamError, "test read failure")

proc newFakeStore(): Future[FakeStore] {.async.} =
  let store = FakeStore(switch: newTestSwitch())
  let handler = proc(
      req: StoreQueryRequest
  ): Future[StoreQueryResult] {.async, gcsafe.} =
    inc store.queries
    if not store.allowAnswer.isNil():
      await store.allowAnswer
    if store.failing:
      let errVal = store.failError.valueOr:
        StoreError(kind: ErrorCode.BAD_REQUEST, cause: "test")
      return err(errVal)
    let respVal = store.response.valueOr:
      StoreQueryResponse()
    return ok(respVal)
  discard await newTestWakuStore(store.switch, handler = handler)
  await store.switch.start()
  return store

proc otherContentTopicRow(): WakuMessageKeyValue =
  ## A row with a correct hash and a content topic that no test asks for.
  let message = fakeWakuMessage(contentTopic = "/other/1/topic/proto")
  return WakuMessageKeyValue(
    messageHash: computeMessageHash(DefaultPubsubTopic, message),
    message: Opt.some(message),
    pubsubTopic: Opt.some(DefaultPubsubTopic),
  )

proc addStorePeer(client: Switch, store: FakeStore, shards: seq[uint16] = @[]) =
  ## Makes `store` a known store peer of `client`. With `shards`, the peer
  ## announced them.
  let peerInfo = store.switch.peerInfo.toRemotePeerInfo()
  peerInfo.protocols = @[WakuStoreCodec]
  client.peerStore.addPeer(peerInfo)
  if shards.len > 0:
    client.peerStore.setShardInfo(peerInfo.peerId, shards)

proc connectTo(client: Switch, store: FakeStore) {.async.} =
  await client.connect(store.switch.peerInfo.peerId, store.switch.peerInfo.addrs)

proc addStorePeer(
    client: Switch,
    fake: FakeTcpServer,
    peerId = PeerId.init(generateSecp256k1Key()).tryGet(),
) =
  ## Makes a peer at the address of `fake` a known store peer of `client`.
  let peerInfo = RemotePeerInfo.init(
    peerId,
    @[
      MultiAddress.init("/ip4/127.0.0.1/tcp/" & $fake.server.localAddress().port).tryGet()
    ],
  )
  peerInfo.protocols = @[WakuStoreCodec]
  client.peerStore.addPeer(peerInfo)

suite "Store Client":
  var message1 {.threadvar.}: WakuMessage
  var message2 {.threadvar.}: WakuMessage
  var message3 {.threadvar.}: WakuMessage
  var hash1 {.threadvar.}: WakuMessageHash
  var hash2 {.threadvar.}: WakuMessageHash
  var hash3 {.threadvar.}: WakuMessageHash
  var messageSeq {.threadvar.}: seq[WakuMessageKeyValue]
  var handlerFuture {.threadvar.}: Future[StoreQueryRequest]
  var handler {.threadvar.}: StoreQueryRequestHandler
  var storeQuery {.threadvar.}: StoreQueryRequest

  var serverSwitch {.threadvar.}: Switch
  var clientSwitch {.threadvar.}: Switch

  var server {.threadvar.}: WakuStore
  var client {.threadvar.}: WakuStoreClient

  var serverPeerInfo {.threadvar.}: RemotePeerInfo
  var clientPeerInfo {.threadvar.}: RemotePeerInfo

  asyncSetup:
    message1 = fakeWakuMessage(contentTopic = DefaultContentTopic)
    message2 = fakeWakuMessage(contentTopic = DefaultContentTopic)
    message3 = fakeWakuMessage(contentTopic = DefaultContentTopic)
    hash1 = computeMessageHash(DefaultPubsubTopic, message1)
    hash2 = computeMessageHash(DefaultPubsubTopic, message2)
    hash3 = computeMessageHash(DefaultPubsubTopic, message3)
    messageSeq = @[
      WakuMessageKeyValue(
        messageHash: hash1,
        message: Opt.some(message1),
        pubsubTopic: Opt.some(DefaultPubsubTopic),
      ),
      WakuMessageKeyValue(
        messageHash: hash2,
        message: Opt.some(message2),
        pubsubTopic: Opt.some(DefaultPubsubTopic),
      ),
      WakuMessageKeyValue(
        messageHash: hash3,
        message: Opt.some(message3),
        pubsubTopic: Opt.some(DefaultPubsubTopic),
      ),
    ]
    handlerFuture = newHistoryFuture()
    handler = proc(req: StoreQueryRequest): Future[StoreQueryResult] {.async, gcsafe.} =
      var request = req
      request.requestId = ""
      handlerFuture.complete(request)
      return ok(StoreQueryResponse(messages: messageSeq))
    storeQuery = StoreQueryRequest(
      pubsubTopic: Opt.some(DefaultPubsubTopic),
      contentTopics: @[DefaultContentTopic],
      paginationForward: PagingDirection.FORWARD,
    )

    serverSwitch = newTestSwitch()
    clientSwitch = newTestSwitch()

    server = await newTestWakuStore(serverSwitch, handler = handler)
    client = newTestWakuStoreClient(clientSwitch)

    await allFutures(serverSwitch.start(), clientSwitch.start())

    serverPeerInfo = serverSwitch.peerInfo.toRemotePeerInfo()
    clientPeerInfo = clientSwitch.peerInfo.toRemotePeerInfo()

  asyncTeardown:
    await allFutures(serverSwitch.stop(), clientSwitch.stop())

  suite "StoreQueryRequest Creation and Execution":
    asyncTest "Valid Queries":
      # When a valid query is sent to the server
      let queryResponse = await client.query(storeQuery, peer = serverPeerInfo)

      # Then the query is processed successfully
      assert await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      check:
        handlerFuture.read() == storeQuery
        queryResponse.get().messages == messageSeq

    asyncTest "Invalid Queries":
      # TODO: IMPROVE: We can't test "actual" invalid queries because 
      # it directly depends on the handler implementation, to achieve
      # proper coverage we'd need an example implementation.

      # Given some invalid queries
      let
        invalidQuery1 = StoreQueryRequest(
          pubsubTopic: Opt.some(DefaultPubsubTopic),
          contentTopics: @[],
          paginationForward: PagingDirection.FORWARD,
        )
        invalidQuery2 = StoreQueryRequest(
          pubsubTopic: Opt.none(PubsubTopic),
          contentTopics: @[DefaultContentTopic],
          paginationForward: PagingDirection.FORWARD,
        )
        invalidQuery3 = StoreQueryRequest(
          pubsubTopic: Opt.some(DefaultPubsubTopic),
          contentTopics: @[DefaultContentTopic],
          paginationLimit: Opt.some(uint64(0)),
        )
        invalidQuery4 = StoreQueryRequest(
          pubsubTopic: Opt.some(DefaultPubsubTopic),
          contentTopics: @[DefaultContentTopic],
          paginationLimit: Opt.some(uint64(0)),
        )
        invalidQuery5 = StoreQueryRequest(
          pubsubTopic: Opt.some(DefaultPubsubTopic),
          contentTopics: @[DefaultContentTopic],
          startTime: Opt.some(0.Timestamp),
          endTime: Opt.some(0.Timestamp),
        )
        invalidQuery6 = StoreQueryRequest(
          pubsubTopic: Opt.some(DefaultPubsubTopic),
          contentTopics: @[DefaultContentTopic],
          startTime: Opt.some(0.Timestamp),
          endTime: Opt.some(-1.Timestamp),
        )

      # When the query is sent to the server
      let queryResponse1 = await client.query(invalidQuery1, peer = serverPeerInfo)

      # Then the query is not processed
      assert await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      check:
        handlerFuture.read() == invalidQuery1
        queryResponse1.get().messages == messageSeq

      # When the query is sent to the server
      handlerFuture = newHistoryFuture()
      let queryResponse2 = await client.query(invalidQuery2, peer = serverPeerInfo)

      # Then the query is not processed
      assert await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      check:
        handlerFuture.read() == invalidQuery2
        queryResponse2.get().messages == messageSeq

      # When the query is sent to the server
      handlerFuture = newHistoryFuture()
      let queryResponse3 = await client.query(invalidQuery3, peer = serverPeerInfo)

      # Then the query is not processed
      assert await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      check:
        handlerFuture.read() == invalidQuery3
        queryResponse3.get().messages == messageSeq

      # When the query is sent to the server
      handlerFuture = newHistoryFuture()
      let queryResponse4 = await client.query(invalidQuery4, peer = serverPeerInfo)

      # Then the query is not processed
      assert await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      check:
        handlerFuture.read() == invalidQuery4
        queryResponse4.get().messages == messageSeq

      # When the query is sent to the server
      handlerFuture = newHistoryFuture()
      let queryResponse5 = await client.query(invalidQuery5, peer = serverPeerInfo)

      # Then the query is not processed
      assert await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      check:
        handlerFuture.read() == invalidQuery5
        queryResponse5.get().messages == messageSeq

      # When the query is sent to the server
      handlerFuture = newHistoryFuture()
      let queryResponse6 = await client.query(invalidQuery6, peer = serverPeerInfo)

      # Then the query is not processed
      assert await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      check:
        handlerFuture.read() == invalidQuery6
        queryResponse6.get().messages == messageSeq

  suite "Verification of StoreQueryResponse Payload":
    asyncTest "Positive Responses":
      # When a valid query is sent to the server
      let queryResponse = await client.query(storeQuery, peer = serverPeerInfo)

      # Then the query is processed successfully, and is of the expected type
      check:
        await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        type(queryResponse.get()) is StoreQueryResponse

    asyncTest "Negative Responses - PeerDialFailure":
      # Given a stopped peer
      let
        otherServerSwitch = newTestSwitch()
        otherServerPeerInfo = otherServerSwitch.peerInfo.toRemotePeerInfo()

      # When a query is sent to the stopped peer
      let queryResponse = await client.query(storeQuery, peer = otherServerPeerInfo)

      # Then the query is not processed
      check:
        not await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        queryResponse.isErr()
        queryResponse.error.kind == ErrorCode.PEER_DIAL_FAILURE

    asyncTest "queryToAny shuffles peers across calls":
      # Register several fake store peers (no servers running) so every dial
      # fails. PEER_DIAL_FAILURE carries the peerId of the last peer tried in
      # the shuffled order, so observing different "last" peerIds across calls
      # confirms shuffle is active inside queryToAny.
      for _ in 0 ..< 3:
        let fakeSwitch = newTestSwitch()
        let peerInfo = fakeSwitch.peerInfo.toRemotePeerInfo()
        peerInfo.protocols = @[WakuStoreCodec]
        clientSwitch.peerStore.addPeer(peerInfo)

      var observedLastPeers: HashSet[string]
      for _ in 0 ..< 20:
        let res = await client.queryToAny(storeQuery)
        check:
          res.isErr()
          res.error.kind == ErrorCode.PEER_DIAL_FAILURE
        observedLastPeers.incl(res.error.address)

      check observedLastPeers.len >= 2

    asyncTest "queryToAny asks a connected store peer of the shard first":
      # Five store peers announced the shard of the query, and one announced
      # another shard. The client has a connection to one peer of the shard
      # and to the peer of the other shard.
      client.failedPeerInitialBackoff = ZeroDuration # the test checks the order
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let connectedStore = await newFakeStore()
      let otherShardStore = await newFakeStore()
      var notConnectedStores: seq[FakeStore]
      for _ in 0 ..< 4:
        notConnectedStores.add(await newFakeStore())
      defer:
        await allFutures(
          @[connectedStore.switch.stop(), otherShardStore.switch.stop()] &
            notConnectedStores.mapIt(it.switch.stop())
        )
      clientSwitch.addStorePeer(connectedStore, @[shard])
      clientSwitch.addStorePeer(otherShardStore, @[shard + 1])
      for store in notConnectedStores:
        clientSwitch.addStorePeer(store, @[shard])
      await clientSwitch.connectTo(connectedStore)
      await clientSwitch.connectTo(otherShardStore)
      proc notConnectedQueries(): int =
        notConnectedStores.mapIt(it.queries).foldl(a + b, 0)

      # Queries at the same time use the same connection.
      connectedStore.allowAnswer = newFuture[void]("allow answer")
      var atTheSameTime: seq[Future[StoreQueryResult]]
      for _ in 0 ..< 8:
        atTheSameTime.add(client.queryToAny(storeQuery))
      connectedStore.allowAnswer.complete()
      for query in atTheSameTime:
        check (await query).isOk()
      check:
        connectedStore.queries == 8
        notConnectedQueries() == 0

      # A query with only hashes has its shard in the `shards` argument.
      # Without the argument, the choice is random among the six peers.
      let hashQuery = StoreQueryRequest(messageHashes: @[hash1])
      for i in 0 ..< 10:
        let response =
          if i mod 2 == 0:
            await client.queryToAny(storeQuery)
          else:
            await client.queryToAny(hashQuery, shards = @[DefaultPubsubTopic])
        check response.isOk()
      check:
        connectedStore.queries == 18
        notConnectedQueries() == 0
        otherShardStore.queries == 0

      # A query fails on the connected peer, and another peer of the shard
      # answers it. The peer that failed is last in the next queries, so it
      # gets no query.
      connectedStore.failing = true
      check (await client.queryToAny(storeQuery)).isOk()
      connectedStore.failing = false
      check connectedStore.queries == 19
      for _ in 0 ..< 20:
        check (await client.queryToAny(storeQuery)).isOk()
      check:
        connectedStore.queries == 19
        otherShardStore.queries == 0

      # The four other peers of the shard fail, so the query gets to the last peer.
      # That success deletes its failure record.
      # It is then the only peer of the shard that did not fail recently.
      for store in notConnectedStores:
        store.failing = true
      check (await client.queryToAny(storeQuery)).isOk()
      for store in notConnectedStores:
        store.failing = false
      check connectedStore.queries == 20
      let otherQueries = notConnectedQueries()
      for _ in 0 ..< 10:
        check (await client.queryToAny(storeQuery)).isOk()
      check:
        connectedStore.queries == 30
        notConnectedQueries() == otherQueries

      # A failed peer leaves the last rank after `failedPeerRankLastPeriod`.
      # The four peers then have the same rank as the connected peer again.
      client.failedPeerRankLastPeriod = chronos.milliseconds(100)
      await sleepAsync(chronos.milliseconds(200))
      for _ in 0 ..< 30:
        check (await client.queryToAny(storeQuery)).isOk()
      check:
        notConnectedQueries() > otherQueries
        otherShardStore.queries == 0

    asyncTest "queryToAny asks a store peer with no known shards, and asks last a peer that did not answer":
      client.failedPeerInitialBackoff = ZeroDuration # the test checks the order
      let clusterId = RelayShard.parse(DefaultPubsubTopic).get().clusterId
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let noShardsStore = await newFakeStore()
      let otherShardStore = await newFakeStore()
      let ofShardStore = await newFakeStore()
      defer:
        await allFutures(
          noShardsStore.switch.stop(),
          otherShardStore.switch.stop(),
          ofShardStore.switch.stop(),
        )

      # A peer with no known shards can have the shard. A peer that announced
      # another shard cannot.
      clientSwitch.addStorePeer(noShardsStore)
      clientSwitch.addStorePeer(otherShardStore, @[shard + 1])
      await clientSwitch.connectTo(noShardsStore)
      await clientSwitch.connectTo(otherShardStore)
      for _ in 0 ..< 4:
        check (await client.queryToAny(storeQuery)).isOk()
      # It can have each shard, so one query can ask it about two shards. The
      # other peer announced only one of the two, so it gets no such query.
      let otherTopic =
        PubsubTopic($RelayShard(clusterId: clusterId, shardId: shard + 1))
      let topics = @[DefaultPubsubTopic, otherTopic]
      for _ in 0 ..< 5:
        check (
          await client.queryToAny(
            StoreQueryRequest(messageHashes: @[hash1]), shards = topics
          )
        ).isOk()
      check:
        noShardsStore.queries == 9
        otherShardStore.queries == 0

      # The connected peer does not answer in the timeout of the query.
      # The next queries go to the other connected peer of the shard.
      clientSwitch.addStorePeer(ofShardStore, @[shard])
      noShardsStore.allowAnswer = newFuture[void]("allow answer")
      let noAnswer = await client.queryToAny(storeQuery, timeout = 300.milliseconds)
      check noAnswer.isErr()
      noShardsStore.allowAnswer.complete()
      await clientSwitch.connectTo(ofShardStore)
      for _ in 0 ..< 5:
        check (await client.queryToAny(storeQuery)).isOk()
      check:
        noShardsStore.queries == 10
        ofShardStore.queries == 5
        otherShardStore.queries == 0

    asyncTest "queryToAny counts no failure of a store peer when the caller cancels the query":
      ## A service that stops cancels its Store query.
      ## The store peer did not fail, so the next queries must still use its connection.
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let connectedStore = await newFakeStore()
      let notConnectedStore = await newFakeStore()
      defer:
        await allFutures(connectedStore.switch.stop(), notConnectedStore.switch.stop())
      clientSwitch.addStorePeer(connectedStore, @[shard])
      clientSwitch.addStorePeer(notConnectedStore, @[shard])
      await clientSwitch.connectTo(connectedStore)

      connectedStore.allowAnswer = newFuture[void]("allow answer")
      let query = client.queryToAny(storeQuery)
      checkUntilTimeout:
        connectedStore.queries == 1
      await query.cancelAndWait()
      connectedStore.allowAnswer.complete()

      for _ in 0 ..< 5:
        check (await client.queryToAny(storeQuery)).isOk()
      check:
        connectedStore.queries == 6
        notConnectedStore.queries == 0

    asyncTest "queryToAny counts no failure of a store peer that did not have the full timeout":
      ## The first store peer fails after most of the timeout, and the time ends on the
      ## second store peer. The second store peer did not fail, so the next queries
      ## must still use its connection.
      client.failedPeerInitialBackoff = ZeroDuration # the test checks the order
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let slowToFailStore = await newFakeStore()
      let secondStore = await newFakeStore()
      let notConnectedStore = await newFakeStore()
      defer:
        await allFutures(
          slowToFailStore.switch.stop(),
          secondStore.switch.stop(),
          notConnectedStore.switch.stop(),
        )
      clientSwitch.addStorePeer(slowToFailStore, @[shard])
      clientSwitch.addStorePeer(secondStore, @[shard])
      # Only this store peer is connected, so the query asks it first.
      await clientSwitch.connectTo(slowToFailStore)
      slowToFailStore.failing = true
      slowToFailStore.allowAnswer = sleepAsync(200.milliseconds)
      secondStore.allowAnswer = newFuture[void]("allow answer")
      check (await client.queryToAny(storeQuery, timeout = 400.milliseconds)).isErr()
      secondStore.allowAnswer.complete()

      clientSwitch.addStorePeer(notConnectedStore, @[shard])
      await clientSwitch.connectTo(secondStore)
      for _ in 0 ..< 5:
        check (await client.queryToAny(storeQuery)).isOk()
      check:
        slowToFailStore.queries == 1
        notConnectedStore.queries == 0

    asyncTest "a store peer that failed gets no query until its backoff ends":
      ## The backfill tries a failed query again at each peer event.
      ## A dial at each of those events adds load to a Store node that fails.
      let store = await newFakeStore()
      defer:
        await store.switch.stop()
      clientSwitch.addStorePeer(store)
      client.failedPeerInitialBackoff = FailedPeerMaxBackoff # longer than a slow run
      store.failing = true
      let first = await client.queryToAny(storeQuery)
      check first.isErr()

      # In its backoff, a query asks nobody, and it fails with the error of the failure.
      for _ in 0 ..< 5:
        let skipped = await client.queryToAny(storeQuery)
        check:
          skipped.isErr()
          $skipped.error == $first.error
      check store.queries == 1

      # With no backoff left, the next query asks the peer.
      client.failedPeerInitialBackoff = ZeroDuration
      let afterBackoff = await client.queryToAny(storeQuery)
      check afterBackoff.isErr()
      check store.queries == 2

    asyncTest "the backoff of a store peer doubles with each failure up to its maximum":
      ## A Store node that fails for a long time must get few dials.
      ## `SendService` checks a message for a short time, so the backoff has a maximum.
      let store = await newFakeStore()
      defer:
        await store.switch.stop()
      clientSwitch.addStorePeer(store)
      let initialBackoff = client.failedPeerInitialBackoff
      store.failing = true
      var backoffs: seq[Duration]
      for _ in 0 ..< 4:
        # With no backoff, the next query asks the peer, and its failure counts.
        client.failedPeerInitialBackoff = ZeroDuration
        let failed = await client.queryToAny(storeQuery)
        check failed.isErr()
        client.failedPeerInitialBackoff = initialBackoff
        backoffs.add(client.backoffOf(store.switch.peerInfo.peerId))
      check:
        store.queries == 4
        backoffs ==
          @[
            initialBackoff,
            initialBackoff * 2,
            FailedPeerMaxBackoff,
            FailedPeerMaxBackoff,
          ]

    asyncTest "failed queries at the same time count as one failure of a store peer":
      ## `SendService` asks a Store node about each shard at the same time.
      ## When the node fails, those queries must not make its backoff longer.
      let store = await newFakeStore()
      defer:
        await store.switch.stop()
      clientSwitch.addStorePeer(store)
      await clientSwitch.connectTo(store)
      store.failing = true
      # The peer answers when it has all three queries, so the failures come together.
      store.allowAnswer = newFuture[void]("allow answer")
      var atTheSameTime: seq[Future[StoreQueryResult]]
      for _ in 0 ..< 3:
        atTheSameTime.add(client.queryToAny(storeQuery))
      checkUntilTimeout:
        store.queries == 3
      store.allowAnswer.complete()
      for query in atTheSameTime:
        let response = await query
        check response.isErr()
      check:
        client.backoffOf(store.switch.peerInfo.peerId) == client.failedPeerInitialBackoff

    asyncTest "a store peer that failed at the dial gets a query when it has a connection":
      ## A Store node at its connection limit refuses a dial, and it connects later.
      ## The backfill must get its messages then, and not after the backoff.
      let store = await newFakeStore()
      defer:
        await store.switch.stop()
      let unreachable = RemotePeerInfo.init(
        store.switch.peerInfo.peerId, @[MultiAddress.init("/ip4/127.0.0.1/tcp/1").get()]
      )
      unreachable.protocols = @[WakuStoreCodec]
      clientSwitch.peerStore.addPeer(unreachable)
      client.failedPeerInitialBackoff = FailedPeerMaxBackoff # longer than a slow run
      let refused = await client.queryToAny(storeQuery)
      check:
        refused.isErr()
        refused.error.kind == ErrorCode.PEER_DIAL_FAILURE

      await clientSwitch.connectTo(store)
      let afterConnect = await client.queryToAny(storeQuery)
      check:
        afterConnect.isOk()
        store.queries == 1

    asyncTest "queries at the same time to a store peer with no connection make one dial":
      ## A Store node at its connection limit closes each new connection.
      ## Each dial of a query is one more connection that the node must close.
      let closingServer = newFakeTcpServer(closeAtOnce = true)
      defer:
        await closingServer.stop()
      clientSwitch.addStorePeer(closingServer)

      var atTheSameTime: seq[Future[StoreQueryResult]]
      for _ in 0 ..< 3:
        atTheSameTime.add(client.queryToAny(storeQuery))
      for query in atTheSameTime:
        let response = await query
        check response.isErr()
      check closingServer.accepted == 1

    asyncTest "queries use the connection of a store peer that connected while a dial to it failed":
      ## A Store node can connect to this node while a dial to it fails.
      ## The query that dialed and the query that waited must use that connection.
      let store = await newFakeStore()
      let unresponsiveServer = newFakeTcpServer(closeAtOnce = false)
      defer:
        await store.switch.stop()
        await unresponsiveServer.stop()
      # The client knows the Store peer at an address that does not answer.
      clientSwitch.addStorePeer(unresponsiveServer, store.switch.peerInfo.peerId)

      let first = client.queryToAny(storeQuery)
      checkUntilTimeout:
        unresponsiveServer.accepted == 1
      let second = client.queryToAny(storeQuery)
      await store.switch.connect(
        clientSwitch.peerInfo.peerId, clientSwitch.peerInfo.addrs
      )
      checkUntilTimeout:
        clientSwitch.isConnected(store.switch.peerInfo.peerId)
      # The dial of the first query fails now.
      await unresponsiveServer.closeOpenConnections()
      let firstAnswer = await first
      let secondAnswer = await second
      check:
        firstAnswer.isOk()
        secondAnswer.isOk()
        store.queries == 2

    asyncTest "queries that wait for a dial go on when one of them is cancelled":
      ## A query that waits can end at its timeout before the dial ends.
      ## The dial and the other queries that wait must not end with it.
      let unresponsiveServer = newFakeTcpServer(closeAtOnce = false)
      defer:
        await unresponsiveServer.stop()
      clientSwitch.addStorePeer(unresponsiveServer)

      let first = client.queryToAny(storeQuery)
      checkUntilTimeout:
        unresponsiveServer.accepted == 1
      let second = client.queryToAny(storeQuery)
      let third = client.queryToAny(storeQuery)
      await second.cancelAndWait()
      # The dial of the first query fails now.
      await unresponsiveServer.closeOpenConnections()
      let firstAnswer = await first
      let thirdAnswer = await third
      check:
        firstAnswer.isErr()
        thirdAnswer.isErr()
        unresponsiveServer.accepted == 1

    asyncTest "a query dials a store peer when the query that dialed it is cancelled":
      ## A service that stops cancels its query, also in a dial.
      ## A query that waited for that dial must not wait with no end.
      let unresponsiveServer = newFakeTcpServer(closeAtOnce = false)
      defer:
        await unresponsiveServer.stop()
      clientSwitch.addStorePeer(unresponsiveServer)

      let first = client.queryToAny(storeQuery)
      checkUntilTimeout:
        unresponsiveServer.accepted == 1
      # The second query finds the dial of the first one, and waits for it.
      let second = client.queryToAny(storeQuery)
      await first.cancelAndWait()
      checkUntilTimeout:
        unresponsiveServer.accepted == 2
      await second.cancelAndWait()

    asyncTest "queryToAny asks only the exclusive store peers":
      let peerManager = PeerManager.new(clientSwitch)
      let exclusiveClient = WakuStoreClient.new(peerManager, crypto.newRng())
      for _ in 0 ..< 3:
        let discovered = newTestSwitch().peerInfo.toRemotePeerInfo()
        discovered.protocols = @[WakuStoreCodec]
        clientSwitch.peerStore.addPeer(discovered)
      let exclusive = newTestSwitch().peerInfo.toRemotePeerInfo()
      peerManager.setExclusivePeers(WakuStoreCodec, @[exclusive])

      for _ in 0 ..< 5:
        let res = await exclusiveClient.queryToAny(storeQuery)
        check:
          res.isErr()
          res.error.kind == ErrorCode.PEER_DIAL_FAILURE
          res.error.address == $exclusive

      # A connection gives no preference among the exclusive store peers.
      let connectedStore = await newFakeStore()
      let notConnectedStore = await newFakeStore()
      defer:
        await allFutures(connectedStore.switch.stop(), notConnectedStore.switch.stop())
      peerManager.setExclusivePeers(
        WakuStoreCodec,
        @[
          connectedStore.switch.peerInfo.toRemotePeerInfo(),
          notConnectedStore.switch.peerInfo.toRemotePeerInfo(),
        ],
      )
      await clientSwitch.connectTo(connectedStore)
      for _ in 0 ..< 30:
        check (await exclusiveClient.queryToAny(storeQuery)).isOk()
      check:
        connectedStore.queries > 0
        notConnectedStore.queries > 0

    asyncTest "queryToAny asks a store peer of another shard when no peer has the shard":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let otherShardStore = await newFakeStore()
      defer:
        await otherShardStore.switch.stop()
      # The shards that the node knows of a store peer can be old.
      clientSwitch.addStorePeer(otherShardStore, @[shard + 1])

      let rangeRes = await client.queryToAny(storeQuery)
      let hashRes = await client.queryToAny(
        StoreQueryRequest(messageHashes: @[hash1]), shards = @[DefaultPubsubTopic]
      )
      check:
        rangeRes.isOk()
        hashRes.isOk()
        otherShardStore.queries == 2

    asyncTest "queryToAny refuses an invalid request and asks no peer":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let store = await newFakeStore()
      defer:
        await store.switch.stop()

      clientSwitch.addStorePeer(store, @[shard])
      await clientSwitch.connectTo(store)

      let invalidReq = StoreQueryRequest(
        includeData: true,
        pubsubTopic: Opt.some(DefaultPubsubTopic),
        messageHashes: @[hash1],
      )
      let res = await client.queryToAny(invalidReq)
      check:
        res.isErr()
        store.queries == 0
        client.backoffOf(store.switch.peerInfo.peerId) == ZeroDuration
      if res.isErr():
        check ($res.error).startsWith("BAD_REQUEST: request validation failed: ")

    asyncTest "queryToAny fails over after a remote BAD_REQUEST":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let peerA = await newFakeStore()
      let peerB = await newFakeStore()
      defer:
        await allFutures(peerA.switch.stop(), peerB.switch.stop())

      clientSwitch.addStorePeer(peerA, @[shard])
      clientSwitch.addStorePeer(peerB, @[shard])
      await clientSwitch.connectTo(peerA)

      peerA.failing = true
      peerA.failError = Opt.some(StoreError(kind: ErrorCode.BAD_REQUEST, cause: "bad"))
      let res = await client.queryToAny(storeQuery)
      check:
        res.isOk()
        peerA.queries == 1
        peerB.queries == 1
        client.backoffOf(peerA.switch.peerInfo.peerId) > ZeroDuration

    asyncTest "sendStoreRequest reports a failed stream write":
      let writeConn = FailedWriteConnectionRef(peerId: serverPeerInfo.peerId)
      writeConn.initStream()
      let res = await client.sendStoreRequest(storeQuery, Connection(writeConn))
      check res.isErr()
      if res.isErr():
        check $res.error == "STREAM_FAILURE: store write failed: test write failure"

    test "the status 505 of a store peer is not a STREAM_FAILURE":
      check:
        StoreError.new(505, "from a peer").kind == ErrorCode.UNKNOWN
        ErrorCode.STREAM_FAILURE.into() == StatusCode.BAD_RESPONSE

    asyncTest "the status 504 of a store peer starts a backoff and ErrorCode.into maps each kind":
      check:
        StoreError.new(504, "from a peer").kind == ErrorCode.UNKNOWN
        ErrorCode.UNKNOWN.into() == StatusCode.UNKNOWN
        ErrorCode.BAD_RESPONSE.into() == StatusCode.BAD_RESPONSE
        ErrorCode.BAD_REQUEST.into() == StatusCode.BAD_REQUEST
        ErrorCode.TOO_MANY_REQUESTS.into() == StatusCode.TOO_MANY_REQUESTS
        ErrorCode.SERVICE_UNAVAILABLE.into() == StatusCode.SERVICE_UNAVAILABLE
        ErrorCode.PEER_DIAL_FAILURE.into() == StatusCode.PEER_DIAL_FAILURE
        ErrorCode.STREAM_FAILURE.into() == StatusCode.BAD_RESPONSE

      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let spoofPeer = await newFakeStore()
      defer:
        await spoofPeer.switch.stop()
      spoofPeer.failing = true
      spoofPeer.failError =
        Opt.some(StoreError(kind: ErrorCode.PEER_DIAL_FAILURE, address: "spoofed 504"))
      clientSwitch.addStorePeer(spoofPeer, @[shard])
      await clientSwitch.connectTo(spoofPeer)
      let res = await client.queryToAny(storeQuery)
      check:
        res.isErr()
        client.backoffOf(spoofPeer.switch.peerInfo.peerId) > ZeroDuration
      if res.isErr():
        check res.error.kind == ErrorCode.UNKNOWN

    asyncTest "sendStoreRequest reports a failed stream read":
      let readConn = FailedReadConnectionRef(peerId: serverPeerInfo.peerId)
      readConn.initStream()
      let res = await client.sendStoreRequest(storeQuery, Connection(readConn))
      check res.isErr()
      if res.isErr():
        check $res.error == "STREAM_FAILURE: store read failed: test read failure"

    asyncTest "queryToAny starts a backoff for a store peer whose response fails the checks":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let badPeer = await newFakeStore()
      defer:
        await badPeer.switch.stop()
      badPeer.response =
        Opt.some(StoreQueryResponse(messages: @[otherContentTopicRow()]))
      client.failedPeerInitialBackoff = FailedPeerMaxBackoff
      clientSwitch.addStorePeer(badPeer, @[shard])
      await clientSwitch.connectTo(badPeer)
      var dataQuery = storeQuery
      dataQuery.includeData = true

      let refusedErr = await client.queryToAny(dataQuery)
      let againErr = await client.queryToAny(dataQuery)
      const cause =
        "BAD_RESPONSE: response validation failed: store row content topic mismatch"
      check:
        refusedErr.isErr()
        againErr.isErr()
        # The peer is in its backoff, so the second query does not ask it again.
        badPeer.queries == 1
        client.backoffOf(badPeer.switch.peerInfo.peerId) == FailedPeerMaxBackoff
      if refusedErr.isErr() and againErr.isErr():
        check:
          $refusedErr.error == cause
          $againErr.error == cause

    asyncTest "a refused response doubles an earlier failure backoff of the store peer":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let badPeer = await newFakeStore()
      defer:
        await badPeer.switch.stop()
      badPeer.response =
        Opt.some(StoreQueryResponse(messages: @[otherContentTopicRow()]))
      clientSwitch.addStorePeer(badPeer, @[shard])
      await clientSwitch.connectTo(badPeer)
      var dataQuery = storeQuery
      dataQuery.includeData = true

      # With no backoff time, the peer gets the next query at once.
      client.failedPeerInitialBackoff = ZeroDuration
      badPeer.failing = true
      let failedRes = await client.queryToAny(dataQuery)
      badPeer.failing = false
      let refusedRes = await client.queryToAny(dataQuery)
      client.failedPeerInitialBackoff = chronos.seconds(1)
      check:
        failedRes.isErr()
        refusedRes.isErr()
        badPeer.queries == 2
        client.backoffOf(badPeer.switch.peerInfo.peerId) == chronos.seconds(2)

    asyncTest "queryToAny gives no backoff for a row whose hash is not the hash of its message":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let peer = await newFakeStore()
      defer:
        await peer.switch.stop()
      # A store node can have such a row, so the response is an answer.
      var changedRow = messageSeq[1]
      changedRow.message = Opt.some(
        fakeWakuMessage(payload = "changed", contentTopic = DefaultContentTopic)
      )
      peer.response = Opt.some(StoreQueryResponse(messages: @[changedRow]))
      clientSwitch.addStorePeer(peer, @[shard])
      await clientSwitch.connectTo(peer)
      var dataQuery = storeQuery
      dataQuery.includeData = true

      let res = await client.queryToAny(dataQuery)
      check:
        res.isOk()
        peer.queries == 1
        client.backoffOf(peer.switch.peerInfo.peerId) == ZeroDuration
      if res.isOk():
        check res.get().messages == @[changedRow]

    asyncTest "queryToAny gives no backoff to a store peer that does not have the cursor message":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let peerA = await newFakeStore()
      let peerB = await newFakeStore()
      defer:
        await allFutures(peerA.switch.stop(), peerB.switch.stop())
      peerA.failing = true
      peerA.failError = Opt.some(
        StoreError(
          kind: ErrorCode.BAD_RESPONSE,
          cause: "archive error: DRIVER_ERROR: cursor not found",
        )
      )
      clientSwitch.addStorePeer(peerA, @[shard])
      clientSwitch.addStorePeer(peerB, @[shard])
      await clientSwitch.connectTo(peerA)
      var cursorQuery = storeQuery
      cursorQuery.paginationCursor = Opt.some(hash1)

      let res = await client.queryToAny(cursorQuery)
      check:
        res.isOk()
        peerA.queries == 1
        peerB.queries == 1
        client.backoffOf(peerA.switch.peerInfo.peerId) == ZeroDuration

    asyncTest "queryToAny gives a backoff for a cursor error when the request has no cursor":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let peer = await newFakeStore()
      defer:
        await peer.switch.stop()
      peer.failing = true
      peer.failError = Opt.some(
        StoreError(
          kind: ErrorCode.BAD_RESPONSE,
          cause: "archive error: DRIVER_ERROR: cursor not found",
        )
      )
      clientSwitch.addStorePeer(peer, @[shard])
      await clientSwitch.connectTo(peer)

      let res = await client.queryToAny(storeQuery)
      check:
        res.isErr()
        peer.queries == 1
        client.backoffOf(peer.switch.peerInfo.peerId) > ZeroDuration

    asyncTest "queryToAny gives a backoff for another error of a query with a cursor":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let peer = await newFakeStore()
      defer:
        await peer.switch.stop()
      peer.failing = true
      peer.failError = Opt.some(
        StoreError(
          kind: ErrorCode.BAD_RESPONSE, cause: "archive error: DRIVER_ERROR: disk full"
        )
      )
      clientSwitch.addStorePeer(peer, @[shard])
      await clientSwitch.connectTo(peer)
      var cursorQuery = storeQuery
      cursorQuery.paginationCursor = Opt.some(hash1)

      let res = await client.queryToAny(cursorQuery)
      check:
        res.isErr()
        peer.queries == 1
        client.backoffOf(peer.switch.peerInfo.peerId) > ZeroDuration

    asyncTest "queryToAny gives a backoff for a failed dial of a query with a cursor":
      # No server runs for this store peer, so the dial fails.
      let peerInfo = newTestSwitch().peerInfo.toRemotePeerInfo()
      peerInfo.protocols = @[WakuStoreCodec]
      clientSwitch.peerStore.addPeer(peerInfo)
      var cursorQuery = storeQuery
      cursorQuery.paginationCursor = Opt.some(hash1)

      let res = await client.queryToAny(cursorQuery)
      check:
        res.isErr()
        client.backoffOf(peerInfo.peerId) > ZeroDuration
      if res.isErr():
        check res.error.kind == ErrorCode.PEER_DIAL_FAILURE

    asyncTest "queryToAny checks the error kind and queue cursor text for cursor errors":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let peerQueue = await newFakeStore()
      let peerBadReq = await newFakeStore()
      let peerGood = await newFakeStore()
      defer:
        await allFutures(
          peerQueue.switch.stop(), peerBadReq.switch.stop(), peerGood.switch.stop()
        )
      peerQueue.failing = true
      peerQueue.failError = Opt.some(
        StoreError(
          kind: ErrorCode.BAD_RESPONSE,
          cause: "archive error: DRIVER_ERROR: invalid_cursor",
        )
      )
      peerBadReq.failing = true
      peerBadReq.failError = Opt.some(
        StoreError(
          kind: ErrorCode.BAD_REQUEST,
          cause: "archive error: DRIVER_ERROR: cursor not found",
        )
      )
      clientSwitch.addStorePeer(peerQueue, @[shard])
      clientSwitch.addStorePeer(peerBadReq, @[shard])
      clientSwitch.addStorePeer(peerGood, @[shard])
      await clientSwitch.connectTo(peerQueue)
      await clientSwitch.connectTo(peerBadReq)
      var cursorQuery = storeQuery
      cursorQuery.paginationCursor = Opt.some(hash1)

      let res = await client.queryToAny(cursorQuery)
      check:
        res.isOk()
        peerQueue.queries == 1
        peerBadReq.queries == 1
        peerGood.queries == 1
        client.backoffOf(peerQueue.switch.peerInfo.peerId) == ZeroDuration
        client.backoffOf(peerBadReq.switch.peerInfo.peerId) > ZeroDuration

    asyncTest "queryToAny keeps a transient or backoff error over cursor not found":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let peerTransient = await newFakeStore()
      let peerNoCursor = await newFakeStore()
      defer:
        await allFutures(peerTransient.switch.stop(), peerNoCursor.switch.stop())
      peerTransient.failing = true
      peerTransient.failError = Opt.some(StoreError(kind: ErrorCode.TOO_MANY_REQUESTS))
      peerNoCursor.failing = true
      peerNoCursor.failError = Opt.some(
        StoreError(
          kind: ErrorCode.BAD_RESPONSE,
          cause: "archive error: DRIVER_ERROR: cursor not found",
        )
      )
      client.failedPeerInitialBackoff = FailedPeerMaxBackoff
      clientSwitch.addStorePeer(peerTransient, @[shard])
      clientSwitch.addStorePeer(peerNoCursor, @[shard])
      # Connect only `peerTransient` so it is asked first, then `peerNoCursor`.
      await clientSwitch.connectTo(peerTransient)
      var cursorQuery = storeQuery
      cursorQuery.paginationCursor = Opt.some(hash1)

      let first = await client.queryToAny(cursorQuery)
      check:
        first.isErr()
        peerTransient.queries == 1
        peerNoCursor.queries == 1
      if first.isErr():
        check first.error.kind == ErrorCode.TOO_MANY_REQUESTS

      # Now `peerTransient` is in backoff and skipped while `peerNoCursor` is asked.
      let second = await client.queryToAny(cursorQuery)
      check:
        second.isErr()
        peerTransient.queries == 1
        peerNoCursor.queries == 2
      if second.isErr():
        check second.error.kind == ErrorCode.TOO_MANY_REQUESTS

    asyncTest "queryToAny asks the next peer after a response that fails the checks":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let firstBadPeer = await newFakeStore()
      let secondBadPeer = await newFakeStore()
      let goodPeer = await newFakeStore()
      defer:
        await allFutures(
          firstBadPeer.switch.stop(),
          secondBadPeer.switch.stop(),
          goodPeer.switch.stop(),
        )
      firstBadPeer.response =
        Opt.some(StoreQueryResponse(messages: @[otherContentTopicRow()]))
      secondBadPeer.response =
        Opt.some(StoreQueryResponse(messages: @[otherContentTopicRow()]))
      goodPeer.response = Opt.some(StoreQueryResponse(messages: @[messageSeq[1]]))
      var dataQuery = storeQuery
      dataQuery.includeData = true

      # A long backoff keeps a failed peer after `goodPeer` on the second query.
      client.failedPeerInitialBackoff = FailedPeerMaxBackoff
      clientSwitch.addStorePeer(firstBadPeer, @[shard])
      await clientSwitch.connectTo(firstBadPeer)
      let firstRes = await client.queryToAny(dataQuery)
      check firstRes.isErr()
      let refused = logos_delivery_store_errors.value([ResponseValidationFailure])

      clientSwitch.addStorePeer(secondBadPeer, @[shard])
      clientSwitch.addStorePeer(goodPeer, @[shard])
      await clientSwitch.connectTo(secondBadPeer)
      let res = await client.queryToAny(dataQuery)
      check res.isOk()
      if res.isErr():
        return
      check:
        res.get().messages.mapIt(it.messageHash) == @[hash2]
        # `secondBadPeer` is connected and not failed, so it goes first.
        # `goodPeer` is next and succeeds before `firstBadPeer`, which failed earlier.
        firstBadPeer.queries == 1
        secondBadPeer.queries == 1
        goodPeer.queries == 1
        client.backoffOf(firstBadPeer.switch.peerInfo.peerId) > ZeroDuration
        client.backoffOf(secondBadPeer.switch.peerInfo.peerId) > ZeroDuration
        logos_delivery_store_errors.value([ResponseValidationFailure]) == refused + 1

    asyncTest "queryToAny gives the error of the peer that got the query":
      let shard = RelayShard.parse(DefaultPubsubTopic).get().shardId
      let peerInBackoff = await newFakeStore()
      let askedPeer = await newFakeStore()
      defer:
        await allFutures(peerInBackoff.switch.stop(), askedPeer.switch.stop())
      peerInBackoff.failing = true

      client.failedPeerInitialBackoff = FailedPeerMaxBackoff
      clientSwitch.addStorePeer(peerInBackoff, @[shard])
      let failedRes = await client.queryToAny(storeQuery)
      check failedRes.isErr()

      # The peer in its backoff comes after the peer that the query asks.
      askedPeer.failing = true
      askedPeer.failError = Opt.some(StoreError(kind: ErrorCode.SERVICE_UNAVAILABLE))
      clientSwitch.addStorePeer(askedPeer, @[shard])
      let res = await client.queryToAny(storeQuery)
      check:
        res.isErr()
        askedPeer.queries == 1
        peerInBackoff.queries == 1
      if res.isErr():
        check res.error.kind == ErrorCode.SERVICE_UNAVAILABLE

    test "checkResponse refuses a lookup response that is no answer to the request":
      proc row(payload: string): WakuMessageKeyValue =
        let message = fakeWakuMessage(payload = payload)
        return WakuMessageKeyValue(
          messageHash: computeMessageHash(DefaultPubsubTopic, message),
          message: Opt.some(message),
          pubsubTopic: Opt.some(DefaultPubsubTopic),
        )

      let row1 = row("one")
      let row2 = row("two")
      let row3 = row("three")
      let wanted = @[row1.messageHash, row2.messageHash]
      let request = StoreQueryRequest(includeData: true, messageHashes: wanted)
      var noMessage = row1
      noMessage.message = Opt.none(WakuMessage)
      proc refusal(response: StoreQueryResponse): string =
        checkResponse(request, response).errorOr("")

      proc refusalWithLimitOne(response: StoreQueryResponse): string =
        let limited =
          StoreQueryRequest(messageHashes: wanted, paginationLimit: Opt.some(1'u64))
        return checkResponse(limited, response).errorOr("")

      let hashRow1 = WakuMessageKeyValue(messageHash: row1.messageHash)
      let hashRow2 = WakuMessageKeyValue(messageHash: row2.messageHash)

      check:
        refusal(StoreQueryResponse(messages: @[row1])) == ""
        refusal(StoreQueryResponse(messages: @[row1, row2])) == ""
        refusal(
          StoreQueryResponse(
            messages: @[row1, row2], paginationCursor: Opt.some(row2.messageHash)
          )
        ) == ""
        refusal(StoreQueryResponse(messages: @[row1, row3])) ==
          "store row message hash not requested"
        refusal(StoreQueryResponse(messages: @[noMessage])) ==
          "store row without a message"
        refusal(StoreQueryResponse(paginationCursor: Opt.some(row1.messageHash))) ==
          "store page is empty but claims more"
        # A store node can have one hash at two times.
        refusal(StoreQueryResponse(messages: @[row1, row1])) == ""
        # A store node with a smaller page gives a cursor before the page is full.
        refusal(
          StoreQueryResponse(
            messages: @[row1], paginationCursor: Opt.some(row1.messageHash)
          )
        ) == ""
        # Without `includeData`, a row has only its hash.
        refusalWithLimitOne(StoreQueryResponse(messages: @[hashRow1])) == ""
        # A limit below the number of hashes gives a full page with a cursor.
        refusalWithLimitOne(
          StoreQueryResponse(
            messages: @[hashRow1], paginationCursor: Opt.some(row1.messageHash)
          )
        ) == ""
        refusalWithLimitOne(StoreQueryResponse(messages: @[hashRow1, hashRow2])) ==
          "store returned more messages than requested"

    test "checkResponse refuses a range response that is no answer to the request":
      const OtherContentTopic = ContentTopic("/other/1/topic/proto")
      let otherShard = PubsubTopic(
        $RelayShard(
          clusterId: RelayShard.parse(DefaultPubsubTopic).get().clusterId,
          shardId: RelayShard.parse(DefaultPubsubTopic).get().shardId + 1,
        )
      )
      let rangeStart = message1.timestamp
      let rangeEnd = rangeStart + 1000
      proc row(
          payload: string,
          time: Timestamp,
          contentTopic = DefaultContentTopic,
          pubsubTopic = DefaultPubsubTopic,
      ): WakuMessageKeyValue =
        let message =
          fakeWakuMessage(payload = payload, contentTopic = contentTopic, ts = time)
        return WakuMessageKeyValue(
          messageHash: computeMessageHash(pubsubTopic, message),
          message: Opt.some(message),
          pubsubTopic: Opt.some(pubsubTopic),
        )

      proc refusal(
          response: StoreQueryResponse,
          limit = 10'u64,
          direction = PagingDirection.FORWARD,
      ): string =
        let request = StoreQueryRequest(
          includeData: true,
          pubsubTopic: Opt.some(DefaultPubsubTopic),
          contentTopics: @[DefaultContentTopic],
          startTime: Opt.some(rangeStart),
          endTime: Opt.some(rangeEnd),
          paginationForward: direction,
          paginationLimit: Opt.some(limit),
        )
        return checkResponse(request, response).errorOr("")

      let row1 = row("m1", rangeStart + 10)
      let row2 = row("m2", rangeStart + 20)
      let row3 = row("m3", rangeStart + 30)
      var changedRow = row1
      changedRow.message = row("changed", rangeStart + 10).message
      let tieA = row("t1", rangeStart + 40)
      let tieB = row("t2", rangeStart + 40)
      var noMessage = row1
      noMessage.message = Opt.none(WakuMessage)

      check:
        refusal(StoreQueryResponse(messages: @[row1, row2])) == ""
        # The start of the time range is inclusive.
        refusal(
          StoreQueryResponse(messages: @[row("a", rangeStart), row("z", rangeEnd - 1)])
        ) == ""
        # A store node gives the rows oldest first, also for a backward query.
        refusal(
          StoreQueryResponse(messages: @[row1, row2]),
          direction = PagingDirection.BACKWARD,
        ) == ""
        # The order of rows of one time gets no check.
        refusal(StoreQueryResponse(messages: @[tieA, tieB])) == ""
        refusal(StoreQueryResponse(messages: @[tieB, tieA])) == ""
        # The value of a cursor gets no check.
        refusal(
          StoreQueryResponse(
            messages: @[row1, row2], paginationCursor: Opt.some(row3.messageHash)
          ),
          limit = 2,
        ) == ""
        refusal(StoreQueryResponse(messages: @[row1, row2]), limit = 1) ==
          "store returned more messages than requested"
        refusal(StoreQueryResponse(messages: @[noMessage])) ==
          "store row without a message"
        refusal(
          StoreQueryResponse(
            messages: @[row("s", rangeStart + 10, pubsubTopic = otherShard)]
          )
        ) == "store row pubsub topic mismatch"
        refusal(
          StoreQueryResponse(messages: @[row("o", rangeStart + 10, OtherContentTopic)])
        ) == "store row content topic mismatch"
        refusal(StoreQueryResponse(messages: @[row("e", rangeStart - 1)])) ==
          "store row outside requested time range"
        # A request with no topic filter accepts the rows of each topic.
        checkResponse(
          StoreQueryRequest(includeData: true),
          StoreQueryResponse(
            messages: @[row("o", rangeStart + 10, OtherContentTopic, otherShard)]
          ),
        )
          .errorOr("") == ""
        # A store node can have a row whose hash is not the hash of its message.
        refusal(StoreQueryResponse(messages: @[changedRow, row2])) == ""
        # The end of the time range is exclusive.
        refusal(StoreQueryResponse(messages: @[row("l", rangeEnd)])) ==
          "store row outside requested time range"
        refusal(StoreQueryResponse(messages: @[row("l", rangeEnd + 1)])) ==
          "store row outside requested time range"
        refusal(StoreQueryResponse(messages: @[row2, row1])) == "store rows out of order"
        refusal(StoreQueryResponse(paginationCursor: Opt.some(row1.messageHash))) ==
          "store page is empty but claims more"

    test "checkResponse uses the page limit of a store node":
      proc hashRows(count: int): seq[WakuMessageKeyValue] =
        var rows: seq[WakuMessageKeyValue]
        for i in 0 ..< count:
          var hash: WakuMessageHash
          hash[0] = byte(i div 256 + 1)
          hash[1] = byte(i mod 256)
          rows.add(WakuMessageKeyValue(messageHash: hash))
        return rows

      proc refusal(count: int, limit = Opt.none(uint64)): string =
        let request = StoreQueryRequest(
          pubsubTopic: Opt.some(DefaultPubsubTopic), paginationLimit: limit
        )
        let response = StoreQueryResponse(messages: hashRows(count))
        return checkResponse(request, response).errorOr("")

      const tooMany = "store returned more messages than requested"
      check:
        # With no limit, and with a limit of 0, a page has `DefaultPageSize` rows.
        refusal(20) == ""
        refusal(21) == tooMany
        refusal(20, Opt.some(0'u64)) == ""
        refusal(21, Opt.some(0'u64)) == tooMany
        # A page has `MaxPageSize` rows at most.
        refusal(100, Opt.some(200'u64)) == ""
        refusal(101, Opt.some(200'u64)) == tooMany

suite "Store Client - peers that hold their streams":
  ## Two Store peers read the request and keep their streams open until teardown.
  var serverSwitches {.threadvar.}: seq[Switch]
  var clientSwitch {.threadvar.}: Switch
  var client {.threadvar.}: WakuStoreClient
  var answer {.threadvar.}: bool
  var requests {.threadvar.}: int
  var requestSeen {.threadvar.}: AsyncEvent
  var release {.threadvar.}: AsyncEvent

  asyncSetup:
    answer = true
    requests = 0
    requestSeen = newAsyncEvent()
    release = newAsyncEvent()
    proc hold(conn: Connection, proto: string) {.async: (raises: [CancelledError]).} =
      try:
        let buf = await conn.readLp(DefaultMaxQuerySize)
        inc requests
        if answer:
          let req = StoreQueryRequest.decode(buf).valueOr:
            return
          let resp = StoreQueryResponse(
            requestId: req.requestId, statusCode: uint32(StatusCode.SUCCESS)
          )
          await conn.writeLp(resp.encode())
      except LPStreamError:
        return
      requestSeen.fire()
      await release.wait()
      await conn.close()

    serverSwitches = @[newTestSwitch(), newTestSwitch()]
    for serverSwitch in serverSwitches:
      serverSwitch.mount(LPProtocol.new(codecs = @[WakuStoreCodec], handler = hold))
    clientSwitch = newTestSwitch()
    client = newTestWakuStoreClient(clientSwitch)
    await allFutures(serverSwitches.mapIt(it.start()) & @[clientSwitch.start()])
    for serverSwitch in serverSwitches:
      let peerInfo = serverSwitch.peerInfo.toRemotePeerInfo()
      peerInfo.protocols = @[WakuStoreCodec]
      clientSwitch.peerStore.addPeer(peerInfo)

  asyncTeardown:
    release.fire()
    await allFutures(serverSwitches.mapIt(it.stop()) & @[clientSwitch.stop()])

  asyncTest "the query returns with the answer, without waiting for the EOF":
    let query = client.queryToAny(StoreQueryRequest(includeData: false))
    check await requestSeen.wait().withTimeout(chronos.seconds(5))

    # Apply the timeout to join() so it cannot cancel the query under test.
    check:
      await query.join().withTimeout(chronos.seconds(3))
      query.completed()
      query.read().isOk()

  asyncTest "a cancelled query ends cancelled, without asking another Store peer":
    answer = false
    let query = client.queryToAny(StoreQueryRequest(includeData: false))
    check await requestSeen.wait().withTimeout(chronos.seconds(5))

    query.cancelSoon()
    check:
      await query.join().withTimeout(chronos.seconds(3))
      query.cancelled()
      requests == 1

suite "Store Client - response size":
  asyncTest "the client reads a response up to its own limit":
    let
      serverSwitch = newTestSwitch()
      clientSwitch = newTestSwitch()
    proc reply(conn: Connection, proto: string) {.async: (raises: [CancelledError]).} =
      try:
        let buf = await conn.readLp(DefaultMaxQuerySize)
        let req = StoreQueryRequest.decode(buf).valueOr:
          return
        let message = fakeWakuMessage(payload = newSeq[byte](2000))
        let resp = StoreQueryResponse(
          requestId: req.requestId,
          statusCode: uint32(StatusCode.SUCCESS),
          messages: @[
            WakuMessageKeyValue(
              messageHash: computeMessageHash(DefaultPubsubTopic, message),
              message: Opt.some(message),
              pubsubTopic: Opt.some(DefaultPubsubTopic),
            )
          ],
        )
        await conn.writeLp(resp.encode())
      except LPStreamError:
        return

    serverSwitch.mount(LPProtocol.new(codecs = @[WakuStoreCodec], handler = reply))
    await allFutures(serverSwitch.start(), clientSwitch.start())
    let
      serverPeerInfo = serverSwitch.peerInfo.toRemotePeerInfo()
      peerManager = PeerManager.new(clientSwitch)
      small = WakuStoreClient.new(peerManager, crypto.newRng(), maxResponseSize = 1000)
      default = WakuStoreClient.new(peerManager, crypto.newRng())
      request = StoreQueryRequest(contentTopics: @[DefaultContentTopic])

    let tooLarge = await small.query(request, peer = serverPeerInfo)
    let fits = await default.query(request, peer = serverPeerInfo)
    check:
      tooLarge.isErr()
      tooLarge.error.kind == ErrorCode.BAD_RESPONSE
      fits.isOk()

    await allFutures(clientSwitch.stop(), serverSwitch.stop())
