{.used.}

import
  libp2p/protocodec,
  std/[importutils, strutils],
  results,
  chronos,
  metrics,
  testutils/unittests,
  libp2p/crypto/crypto,
  libp2p/protocols/protocol,
  libp2p/stream/connection
import
  logos_delivery/waku/waku,
  logos_delivery/waku/api/filter as waku_api_filter,
  logos_delivery/waku/node/peer_manager,
  logos_delivery/waku/waku_core,
  logos_delivery/waku/waku_node,
  logos_delivery/waku/waku_filter_v2/
    [client {.all.}, common, protocol_metrics, rpc, rpc_codec],
  ../testlib/[wakucore, wakunode, testasync, futures, fake_tcp_server],
  ./waku_filter_utils

proc filterErrorCount(label: string): float64 =
  try:
    return logos_delivery_filter_errors.valueByName(
      "logos_delivery_filter_errors_total", [label]
    )
  except ValueError:
    return 0.0

suite "Waku Filter Client request timeout":
  var
    serverSwitch {.threadvar.}: Switch
    clientSwitch {.threadvar.}: Switch
    client {.threadvar.}: WakuFilterClient
    wasReset {.threadvar.}: Future[bool]
    requestReceived {.threadvar.}: Future[void]

  proc unresponsiveHandler(
      conn: Connection, proto: ProtoCodec
  ) {.async: (raises: [CancelledError]).} =
    var buf: array[32, byte]
    try:
      discard await conn.readLp(int(DefaultMaxSubscribeSize))
      if not requestReceived.finished():
        requestReceived.complete()
      while (await conn.readOnce(addr buf[0], buf.len)) > 0:
        discard
      discard await conn.readOnce(addr buf[0], buf.len)
      if not wasReset.finished():
        wasReset.complete(false)
    except LPStreamResetError:
      if not wasReset.finished():
        wasReset.complete(true)
    except LPStreamError:
      if not wasReset.finished():
        wasReset.complete(false)

  asyncSetup:
    privateAccess(WakuFilterClient)
    wasReset = newFuture[bool]("stream of the request")
    requestReceived = newFuture[void]("request received")
    serverSwitch = newTestSwitch()
    serverSwitch.mount(
      LPProtocol.new(
        codecs = @[ProtoCodec(WakuFilterSubscribeCodec)], handler = unresponsiveHandler
      )
    )
    clientSwitch = newTestSwitch()
    client = await newTestWakuFilterClient(clientSwitch)
    client.filterRequestTimeout = chronos.milliseconds(300)
    await allFutures(serverSwitch.start(), clientSwitch.start())
    await clientSwitch.connect(serverSwitch.peerId, serverSwitch.peerAddrs)

  asyncTeardown:
    await allFutures(client.stop(), clientSwitch.stop(), serverSwitch.stop())

  asyncTest "subscribe times out and resets the stream on a silent peer":
    let beforeReadErrs = filterErrorCount(readFailure)
    let subFut = client.subscribe(
      serverSwitch.peerInfo.toRemotePeerInfo(),
      DefaultPubsubTopic,
      @[DefaultContentTopic],
    )
    check await subFut.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not subFut.completed():
      return
    let res = subFut.read()
    check:
      res.isErr()
      filterErrorCount(readFailure) == beforeReadErrs + 1.0
    if res.isErr():
      check:
        res.error.kind == FilterSubscribeErrorKind.SERVICE_UNAVAILABLE
        res.error.cause.startsWith("Filter read timed out after: ")
    check await wasReset.withTimeout(FUTURE_TIMEOUT)
    check wasReset.completed() and wasReset.read()

  asyncTest "ping times out and resets the stream on a silent peer":
    privateAccess(WakuFilterClient)
    client.filterRequestTimeout = FUTURE_TIMEOUT_LONG
    let pingFut = client.ping(
      serverSwitch.peerInfo.toRemotePeerInfo(), Opt.some(chronos.milliseconds(500))
    )
    check await pingFut.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not pingFut.completed():
      return
    let res = pingFut.read()
    check res.isErr() and res.error.kind == FilterSubscribeErrorKind.SERVICE_UNAVAILABLE
    check await wasReset.withTimeout(FUTURE_TIMEOUT)
    check wasReset.completed() and wasReset.read()

  asyncTest "ping with default Opt.none uses filterRequestTimeout":
    privateAccess(WakuFilterClient)
    client.filterRequestTimeout = FUTURE_TIMEOUT_SHORT
    let pingFut = client.ping(serverSwitch.peerInfo.toRemotePeerInfo())
    check await pingFut.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not pingFut.completed():
      return
    let res = pingFut.read()
    check res.isErr() and res.error.kind == FilterSubscribeErrorKind.SERVICE_UNAVAILABLE
    check await wasReset.withTimeout(FUTURE_TIMEOUT)
    check wasReset.completed() and wasReset.read()

  asyncTest "an explicit timeout parameter on subscribe overrides filterRequestTimeout":
    privateAccess(WakuFilterClient)
    client.filterRequestTimeout = FUTURE_TIMEOUT_LONG
    let subFut = client.subscribe(
      serverSwitch.peerInfo.toRemotePeerInfo(),
      DefaultPubsubTopic,
      @[DefaultContentTopic],
      Opt.some(chronos.milliseconds(500)),
    )
    check await subFut.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not subFut.completed():
      return
    let res = subFut.read()
    check res.isErr() and res.error.kind == FilterSubscribeErrorKind.SERVICE_UNAVAILABLE
    check await wasReset.withTimeout(FUTURE_TIMEOUT)
    check wasReset.completed() and wasReset.read()

  asyncTest "an explicit timeout parameter bounds a stalled dial and returns SERVICE_UNAVAILABLE":
    privateAccess(WakuFilterClient)
    let beforeDialErrs = filterErrorCount(dialFailure)
    let fake = newFakeTcpServer(closeAtOnce = false)
    defer:
      await fake.stop()
    let stalledPeer = RemotePeerInfo.init(
      PeerId.init(generateSecp256k1Key()).tryGet(),
      @[MultiAddress.init("/ip4/127.0.0.1/tcp/" & $fake.port()).tryGet()],
    )
    client.filterRequestTimeout = FUTURE_TIMEOUT_LONG
    let subFut = client.subscribe(
      stalledPeer,
      DefaultPubsubTopic,
      @[DefaultContentTopic],
      Opt.some(chronos.milliseconds(300)),
    )
    check await subFut.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not subFut.completed():
      return
    let res = subFut.read()
    check:
      fake.accepted >= 1
      res.isErr()
      filterErrorCount(dialFailure) == beforeDialErrs + 1.0
    if res.isErr():
      check:
        res.error.kind == FilterSubscribeErrorKind.SERVICE_UNAVAILABLE
        res.error.cause.startsWith("Filter dial timed out after: ")

  asyncTest "a non-positive explicit timeout fails before dialing without incrementing dialFailure":
    let beforeDialErrs = filterErrorCount(dialFailure)
    let fake = newFakeTcpServer(closeAtOnce = false)
    defer:
      await fake.stop()
    let stalledPeer = RemotePeerInfo.init(
      PeerId.init(generateSecp256k1Key()).tryGet(),
      @[MultiAddress.init("/ip4/127.0.0.1/tcp/" & $fake.port()).tryGet()],
    )
    for limit in [ZeroDuration, chronos.milliseconds(-1)]:
      let res = await client.subscribe(
        stalledPeer, DefaultPubsubTopic, @[DefaultContentTopic], Opt.some(limit)
      )
      check:
        fake.accepted == 0
        res.isErr()
        filterErrorCount(dialFailure) == beforeDialErrs
      if res.isErr():
        check:
          res.error.kind == FilterSubscribeErrorKind.SERVICE_UNAVAILABLE
          res.error.cause == "Filter timed out before dial"

  asyncTest "a stream reset during read returns BAD_RESPONSE and counts readFailure":
    let beforeReadErrs = filterErrorCount(readFailure)
    proc resetHandler(
        conn: Connection, proto: ProtoCodec
    ) {.async: (raises: [CancelledError]).} =
      try:
        discard await conn.readLp(int(DefaultMaxSubscribeSize))
      except LPStreamError:
        discard
      await conn.reset()

    let resetSwitch = newTestSwitch()
    resetSwitch.mount(
      LPProtocol.new(
        codecs = @[ProtoCodec(WakuFilterSubscribeCodec)], handler = resetHandler
      )
    )
    await resetSwitch.start()
    defer:
      await resetSwitch.stop()

    let res = await client.subscribe(
      resetSwitch.peerInfo.toRemotePeerInfo(),
      DefaultPubsubTopic,
      @[DefaultContentTopic],
    )
    check:
      res.isErr()
      filterErrorCount(readFailure) == beforeReadErrs + 1.0
    if res.isErr():
      check:
        res.error.kind == FilterSubscribeErrorKind.BAD_RESPONSE
        res.error.cause.startsWith("Filter read failed: ")

  asyncTest "a reply without remote EOF does not hang stream teardown":
    let holdOpen = newAsyncEvent()
    proc noEofHandler(
        conn: Connection, proto: ProtoCodec
    ) {.async: (raises: [CancelledError]).} =
      try:
        let raw = await conn.readLp(int(DefaultMaxSubscribeSize))
        let req = FilterSubscribeRequest.decode(raw).valueOr:
          return
        let resp = FilterSubscribeResponse.ok(req.requestId)
        await conn.writeLP(resp.encode())
        await holdOpen.wait()
      except LPStreamError:
        discard

    let noEofSwitch = newTestSwitch()
    noEofSwitch.mount(
      LPProtocol.new(
        codecs = @[ProtoCodec(WakuFilterSubscribeCodec)], handler = noEofHandler
      )
    )
    await noEofSwitch.start()
    defer:
      holdOpen.fire()
      await noEofSwitch.stop()

    proc streamResetCount(kind: string): float64 =
      try:
        return
          libp2p_stream_resets.valueByName("libp2p_stream_resets_total", [kind, "out"])
      except ValueError:
        return 0.0

    let beforeOptimisticResets = streamResetCount("OptimisticStream")
    let beforeYamuxResets = streamResetCount("YamuxStream")
    let subFut = client.subscribe(
      noEofSwitch.peerInfo.toRemotePeerInfo(),
      DefaultPubsubTopic,
      @[DefaultContentTopic],
    )
    check await subFut.withTimeout(CloseWithEofTimeout + FUTURE_TIMEOUT_MEDIUM)
    if not subFut.completed():
      return
    check:
      subFut.read().isOk()
      streamResetCount("OptimisticStream") == beforeOptimisticResets + 1.0
      streamResetCount("YamuxStream") == beforeYamuxResets + 1.0

  asyncTest "cancelling a subscribe with no reply propagates CancelledError and resets the stream":
    privateAccess(WakuFilterClient)
    client.filterRequestTimeout = FUTURE_TIMEOUT_LONG
    let subFut = client.subscribe(
      serverSwitch.peerInfo.toRemotePeerInfo(),
      DefaultPubsubTopic,
      @[DefaultContentTopic],
    )
    check await requestReceived.withTimeout(FUTURE_TIMEOUT)
    check await subFut.cancelAndWait().join().withTimeout(FUTURE_TIMEOUT)
    check subFut.cancelled()
    check await wasReset.withTimeout(FUTURE_TIMEOUT)
    check wasReset.completed() and wasReset.read()

  asyncTest "autosharded WakuNode.filterSubscribe and filterUnsubscribe forward timeout and cancel child shard RPCs":
    var receivedCount = 0
    var resetCount = 0
    let bothReceived = newAsyncEvent()
    let bothReset = newAsyncEvent()
    proc multiShardSilentHandler(
        conn: Connection, proto: ProtoCodec
    ) {.async: (raises: [CancelledError]).} =
      var buf: array[32, byte]
      try:
        discard await conn.readLp(int(DefaultMaxSubscribeSize))
        receivedCount.inc()
        if receivedCount >= 2:
          bothReceived.fire()
        while (await conn.readOnce(addr buf[0], buf.len)) > 0:
          discard
        discard await conn.readOnce(addr buf[0], buf.len)
      except LPStreamResetError:
        resetCount.inc()
        if resetCount >= 2:
          bothReset.fire()
      except LPStreamError:
        discard

    let multiSwitch = newTestSwitch()
    multiSwitch.mount(
      LPProtocol.new(
        codecs = @[ProtoCodec(WakuFilterSubscribeCodec)],
        handler = multiShardSilentHandler,
      )
    )
    await multiSwitch.start()
    defer:
      await multiSwitch.stop()

    privateAccess(WakuFilterClient)
    let node = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    check node.mountAutoSharding(DefaultClusterId, 8).isOk()
    await node.mountFilterClient()
    node.wakuFilterClient.filterRequestTimeout = FUTURE_TIMEOUT_LONG
    await node.start()
    defer:
      await node.stop()

    let serverPeer = multiSwitch.peerInfo.toRemotePeerInfo()
    # Pick two content topics whose application names map to distinct autoshards.
    var topics: seq[ContentTopic]
    for i in 0 ..< 32:
      let candidate = ContentTopic("/app-" & $i & "/1/topic/proto")
      if topics.len == 0:
        topics.add(candidate)
      else:
        let shardMap = node.wakuAutoSharding
          .get()
          .getShardsFromContentTopics(@[topics[0], candidate])
          .tryGet()
        if shardMap.len == 2:
          topics.add(candidate)
          break
    check topics.len == 2
    let subFut = node.filterSubscribe(Opt.none(PubsubTopic), topics, serverPeer)
    check await bothReceived.wait().withTimeout(FUTURE_TIMEOUT)
    check await subFut.cancelAndWait().join().withTimeout(FUTURE_TIMEOUT)
    check subFut.cancelled()
    check await bothReset.wait().withTimeout(FUTURE_TIMEOUT)
    check resetCount == 2

    # Same cancellation cleanup for autosharded `filterUnsubscribe`.
    receivedCount = 0
    resetCount = 0
    bothReceived.clear()
    bothReset.clear()
    let unsubFut = node.filterUnsubscribe(Opt.none(PubsubTopic), topics, serverPeer)
    check await bothReceived.wait().withTimeout(FUTURE_TIMEOUT)
    check await unsubFut.cancelAndWait().join().withTimeout(FUTURE_TIMEOUT)
    check unsubFut.cancelled()
    check await bothReset.wait().withTimeout(FUTURE_TIMEOUT)
    check resetCount == 2

    # Explicit timeout forwarding bounds autosharded multi-shard `filterSubscribe`.
    receivedCount = 0
    resetCount = 0
    bothReceived.clear()
    bothReset.clear()
    let timedSubFut = node.filterSubscribe(
      Opt.none(PubsubTopic), topics, serverPeer, Opt.some(chronos.milliseconds(500))
    )
    check await timedSubFut.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not timedSubFut.completed():
      return
    let timedRes = timedSubFut.read()
    check timedRes.isErr()
    if timedRes.isErr():
      check timedRes.error.kind == FilterSubscribeErrorKind.SERVICE_UNAVAILABLE
    check await bothReset.wait().withTimeout(FUTURE_TIMEOUT)
    check resetCount == 2

    # Explicit timeout forwarding also bounds autosharded multi-shard `filterUnsubscribe`.
    receivedCount = 0
    resetCount = 0
    bothReceived.clear()
    bothReset.clear()
    let timedUnsubFut = node.filterUnsubscribe(
      Opt.none(PubsubTopic), topics, serverPeer, Opt.some(chronos.milliseconds(500))
    )
    check await timedUnsubFut.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not timedUnsubFut.completed():
      return
    let timedUnsubRes = timedUnsubFut.read()
    check timedUnsubRes.isErr()
    if timedUnsubRes.isErr():
      check timedUnsubRes.error.kind == FilterSubscribeErrorKind.SERVICE_UNAVAILABLE
    check await bothReset.wait().withTimeout(FUTURE_TIMEOUT)
    check resetCount == 2

  asyncTest "Waku API filter wrappers include operation context in formatted errors":
    proc resetHandler(
        conn: Connection, proto: ProtoCodec
    ) {.async: (raises: [CancelledError]).} =
      try:
        discard await conn.readLp(int(DefaultMaxSubscribeSize))
      except LPStreamError:
        discard
      await conn.reset()

    let resetSwitch = newTestSwitch()
    resetSwitch.mount(
      LPProtocol.new(
        codecs = @[ProtoCodec(WakuFilterSubscribeCodec)], handler = resetHandler
      )
    )
    await resetSwitch.start()
    defer:
      await resetSwitch.stop()

    let waku = (await Waku.new(defaultTestKernelConf())).expect("Waku.new")
    await waku.node.mountFilterClient()
    (await waku.start()).expect("Waku.start")
    defer:
      (await waku.stop()).expect("Waku.stop")
    waku.node.peerManager.addServicePeer(
      resetSwitch.peerInfo.toRemotePeerInfo(), WakuFilterSubscribeCodec
    )
    let noopHandler: FilterPushHandler = proc(
        pubsubTopic: PubsubTopic, msg: WakuMessage
    ) {.async, gcsafe, closure.} =
      discard

    let subRes = await waku_api_filter.filterSubscribe(
      waku, DefaultPubsubTopic, @[DefaultContentTopic], noopHandler
    )
    let unsubRes = await waku_api_filter.filterUnsubscribe(
      waku, DefaultPubsubTopic, @[DefaultContentTopic]
    )
    let unsubAllRes = await waku_api_filter.filterUnsubscribeAll(waku)
    check:
      subRes.errorOr("").startsWith(
        "failed filter subscribe: BAD_RESPONSE: Filter read failed: "
      )
      unsubRes.errorOr("").startsWith(
        "failed filter unsubscribe: BAD_RESPONSE: Filter read failed: "
      )
      unsubAllRes.errorOr("").startsWith(
        "failed filter unsubscribe all: BAD_RESPONSE: Filter read failed: "
      )
