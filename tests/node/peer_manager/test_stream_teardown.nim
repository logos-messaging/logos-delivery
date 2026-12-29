{.used.}

import
  libp2p/protocodec,
  results,
  chronos,
  testutils/unittests,
  libp2p/[builders, connmanager, switch],
  libp2p/muxers/muxer,
  libp2p/protocols/protocol,
  libp2p/stream/connection
import
  logos_delivery/waku/node/peer_manager,
  ../../testlib/[common, futures, quic_streams, testasync]

const TestCodec = "/test/stream-teardown/1.0.0"

type
  Muxing {.pure.} = enum
    Quic
    Yamux
    Mplex

  LateAct {.pure.} = enum ## What a peer does to a stream after its reply.
    EndAfterEof
    Reset
    Hold
    SendMore

  Exchange = object ## A stream whose peer replied.
    muxing: Muxing
    client: Switch
    server: Switch
    log: QuicStreamLog
    stream: Connection

  EofErrorStream = ref object of Connection
    ## Like a mix connection, it reports the end of its data as an error.
    ## Its close also does not set the close event.

method readOnce(
    stream: EofErrorStream, pbytes: pointer, nbytes: int
): Future[int] {.async: (raises: [CancelledError, LPStreamError]).} =
  stream.isEof = true
  raise newLPStreamEOFError()

method closeImpl(stream: EofErrorStream) {.async: (raises: []).} =
  discard

proc newSwitch(muxing: Muxing): Switch =
  let builder = SwitchBuilder.new().withRng(common.rng())
  if muxing == Muxing.Quic:
    return builder
      .withAddress(MultiAddress.init("/ip4/127.0.0.1/udp/0/quic-v1").tryGet())
      .withQuicTransport()
      .build()

  let tcp = builder
    .withAddress(MultiAddress.init("/ip4/127.0.0.1/tcp/0").tryGet())
    .withTcpTransport()
    .withNoise()
  if muxing == Muxing.Yamux:
    return tcp.withYamux().build()
  return tcp.withMplex().build()

proc startExchange(
    muxing: Muxing, afterReply: LPProtoHandler
): Future[Exchange] {.async.} =
  ## Sends one byte to a server that echoes it and then calls `afterReply`.
  proc serve(stream: Stream, proto: ProtoCodec) {.async: (raises: [CancelledError]).} =
    var buf: array[1, byte]
    try:
      await stream.readExactly(addr buf[0], buf.len)
      await stream.write(@buf)
    except LPStreamError:
      return
    await afterReply(stream, proto)

  let
    client = newSwitch(muxing)
    server = newSwitch(muxing)
    log = QuicStreamLog()
    protocol = LPProtocol.new(@[ProtoCodec(TestCodec)], serve)
  server.mount(protocol)
  if muxing == Muxing.Quic:
    log.watch(client, protocol)
  await allFutures(client.start(), server.start())
  var ready = false
  defer:
    if not ready:
      await allFutures(client.stop(), server.stop())

  let stream = await client.dial(
    server.peerInfo.peerId, server.peerInfo.addrs, ProtoCodec(TestCodec)
  )
  var reply: array[1, byte]
  await stream.write(@[1'u8])
  await stream.readExactly(addr reply[0], reply.len)
  ready = true
  return
    Exchange(muxing: muxing, client: client, server: server, log: log, stream: stream)

proc doLate(act: LateAct, release: AsyncEvent): LPProtoHandler =
  ## Only `EndAfterEof` and `SendMore` act before `release` fires.
  proc handle(stream: Stream, proto: ProtoCodec) {.async: (raises: [CancelledError]).} =
    var buf: array[1, byte]
    try:
      if act == LateAct.EndAfterEof:
        discard await stream.readOnce(addr buf[0], buf.len)
        return
      if act == LateAct.SendMore:
        await stream.write(@[2'u8])
    except LPStreamError:
      discard
    await release.wait()
    if act == LateAct.Reset:
      await stream.reset()

  return handle

proc isReleased(exchange: Exchange): bool =
  ## True when neither the muxer nor the QUIC engine holds the stream.
  let muxer = exchange.client.connManager.selectMuxer(exchange.server.peerInfo.peerId)
  if muxer.isNil() or muxer.getStreams().len != 0:
    return false
  if exchange.muxing == Muxing.Quic:
    return exchange.log.dialed.len == 1 and exchange.log.dialed.unreleased().len == 0
  return true

proc stop(exchange: Exchange) {.async.} =
  await allFutures(exchange.client.stop(), exchange.server.stop())

procSuite "Stream teardown":
  asyncTest "a stream ends without a reset when it reports its end as an error":
    let stream = EofErrorStream()
    stream.initStream()
    await stream.closeWithEofOrReset()
    check:
      stream.closed()
      not stream.wasResetLocally()

  asyncTest "a stream is released after each late act of the peer":
    for muxing in Muxing:
      for act in LateAct:
        block:
          checkpoint($muxing & " " & $act)
          let
            release = newAsyncEvent()
            exchange = await startExchange(muxing, doLate(act, release))
          defer:
            release.fire()
            await exchange.stop()
          # Only a held stream needs the time limit to end the wait.
          let
            limit = if act == LateAct.Hold: FUTURE_TIMEOUT_SHORT else: 1.minutes
            ending = exchange.stream.closeWithEofOrReset(limit)
          if act == LateAct.Reset:
            release.fire()
          # Without `join`, `withTimeout` would cancel and so end a late teardown.
          let ended = await ending.join().withTimeout(FUTURE_TIMEOUT_MEDIUM)
          check:
            ended
            act == LateAct.Reset or
              exchange.stream.wasResetLocally() == (act != LateAct.EndAfterEof)
          checkUntilTimeout:
            exchange.isReleased()

  asyncTest "a late mplex peer still reads the last message":
    # The peer gets the end of the stream, or a reset, together with the last message.
    let
      release = newAsyncEvent()
      received = newFuture[seq[byte]]("received")
    proc readLate(
        stream: Stream, proto: ProtoCodec
    ) {.async: (raises: [CancelledError]).} =
      await release.wait()
      try:
        discard await stream.readLp(1)
        received.complete(await stream.readLp(1))
      except LPStreamError as exc:
        received.fail(exc)

    let exchange = await startExchange(Muxing.Mplex, readLate)
    defer:
      release.fire()
      await exchange.stop()
    await exchange.stream.writeLp(@[1'u8])
    await exchange.stream.writeLp(@[2'u8])
    let ending = exchange.stream.closeWithEofOrReset(LastMessageEofTimeout)
    let endedEarly =
      await ending.join().withTimeout(CloseWithEofTimeout + 200.milliseconds)
    check not endedEarly

    release.fire()
    checkUntilTimeout:
      received.finished()
    check received.completed()
    if received.completed():
      check received.value() == @[2'u8]

    let ended = await ending.join().withTimeout(FUTURE_TIMEOUT_MEDIUM)
    check ended
    checkUntilTimeout:
      exchange.isReleased()

  asyncTest "a cancelled teardown resets the stream at once":
    for muxing in Muxing:
      block:
        checkpoint($muxing)
        let
          release = newAsyncEvent()
          exchange = await startExchange(muxing, doLate(LateAct.Hold, release))
        defer:
          release.fire()
          await exchange.stop()
        let ending = exchange.stream.closeWithEofOrReset(1.minutes)
        let cancelled = await ending.cancelAndWait().withTimeout(FUTURE_TIMEOUT_MEDIUM)
        check:
          cancelled
          exchange.stream.wasResetLocally()
        checkUntilTimeout:
          exchange.isReleased()
