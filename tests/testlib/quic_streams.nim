{.push raises: [].}

## `closed` is true for a libp2p QUIC stream when its write side ends.
## Its native stream stays in memory until the lsquic engine closes it.

import std/[importutils, sequtils, strutils, tables]
import
  chronos,
  libp2p/[protocodec, connmanager, switch, muxers/muxer, protocols/protocol],
  libp2p/[stream/connection, transports/quictransport]
import logos_delivery/waku/[waku_core/peers, waku_node]

privateAccess(QuicStream)

type
  QuicStreamLog* = ref object ## The streams that the watched protocols served.
    dialed*: seq[QuicStream] ## The ends of the node that sent the requests.
    accepted*: seq[QuicStream] ## The ends of the node that serves the protocols.

  HeldStream = ref object of Connection
    ## Passes the data of `stream` on, but does not end `stream` with its own end.
    stream: Connection

  StreamDelay =
    proc(stream: Stream): Future[void] {.async: (raises: [CancelledError]), gcsafe.}

method getWrapped(held: HeldStream): Connection =
  held.stream

method atEof(held: HeldStream): bool =
  held.stream.atEof()

method readOnce(
    held: HeldStream, pbytes: pointer, nbytes: int
): Future[int] {.async: (raises: [CancelledError, LPStreamError], raw: true).} =
  held.stream.readOnce(pbytes, nbytes)

method write(
    held: HeldStream, data: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError], raw: true).} =
  held.stream.write(move(data))

method closeWrite(held: HeldStream) {.async: (raises: []).} =
  discard

proc delayEnd(proto: LPProtocol, delay: StreamDelay) =
  ## Makes `proto` answer as before, but end its side of a stream only after `delay`.
  let serve = proto.handler
  proto.handler = proc(
      stream: Stream, codec: ProtoCodec
  ) {.async: (raises: [CancelledError]).} =
    let held = HeldStream(stream: stream, peerId: stream.peerId, dir: stream.dir)
    held.initStream()
    await serve(held, codec)
    await held.close()
    await delay(stream)

proc holdOpen*(proto: LPProtocol, release: AsyncEvent) =
  ## Makes `proto` keep its side of each stream open until `release` fires.
  ## Call this before `watch`.
  proto.delayEnd(
    proc(stream: Stream) {.async: (raises: [CancelledError]).} =
      await release.wait()
  )

proc endAfterPeer*(proto: LPProtocol) =
  ## Makes `proto` end its side of each stream after the other node ends its side.
  ## Call this before `watch`.
  proc untilEof(stream: Stream) {.async: (raises: [CancelledError]).} =
    var buf: array[1, byte]
    try:
      while not stream.atEof():
        discard await stream.readOnce(addr buf[0], buf.len)
    except LPStreamError:
      discard

  proto.delayEnd(untilEof)

proc newSilentProtocol*(codec: string, release: AsyncEvent): LPProtocol =
  ## Never answers, and keeps its side of each stream open until `release` fires.
  proc handle(stream: Stream, proto: ProtoCodec) {.async: (raises: [CancelledError]).} =
    await release.wait()

  return LPProtocol.new(@[ProtoCodec(codec)], handle)

proc newScriptedProtocol*(
    codec: string, responses: seq[seq[byte]], requests: AsyncQueue[seq[byte]] = nil
): LPProtocol =
  ## Answers the first request of each stream with the next of `responses`.
  ## Adds each request to `requests`.
  var answered = 0
  proc handle(stream: Stream, proto: ProtoCodec) {.async: (raises: [CancelledError]).} =
    try:
      let request = await stream.readLp(1024 * 1024)
      if not requests.isNil():
        await requests.addLast(request)
      if answered < responses.len:
        answered.inc()
        await stream.writeLp(responses[answered - 1])
    except LPStreamError:
      discard

  return LPProtocol.new(@[ProtoCodec(codec)], handle)

proc newRefusingProtocol*(codec: string): LPProtocol =
  ## Takes the first message of each stream, and then resets the stream.
  proc handle(stream: Stream, proto: ProtoCodec) {.async: (raises: [CancelledError]).} =
    try:
      discard await stream.readLp(1024 * 1024)
    except LPStreamError:
      discard
    await stream.reset()

  return LPProtocol.new(@[ProtoCodec(codec)], handle)

proc watch*(log: QuicStreamLog, dialer: Switch, protocols: varargs[LPProtocol]) =
  ## Logs both ends of each stream that `protocols` serve from now on.
  ## Also logs the other streams that `dialer` has open when a request arrives.
  proc watchOne(proto: LPProtocol) =
    let serve = proto.handler
    proto.handler = proc(
        accepted: Stream, codec: ProtoCodec
    ) {.async: (raises: [CancelledError]).} =
      log.accepted.add(QuicStream(accepted))
      for muxer in toSeq(dialer.connManager.getConnections().values).concat():
        for stream in muxer.getStreams():
          if stream.dir == Direction.Out and QuicStream(stream) notin log.dialed:
            log.dialed.add(QuicStream(stream))
      await serve(accepted, codec)

  for proto in protocols:
    watchOne(proto)

func unreleased*(streams: openArray[QuicStream]): seq[string] =
  ## The protocol of each stream that the lsquic engine did not close.
  streams.filterIt(not it.stream.closedByEngine).mapIt($it.protocol)

func resetLocally*(streams: openArray[QuicStream]): seq[string] =
  ## The protocol of each stream that its own node reset.
  streams.filterIt(it.wasResetLocally()).mapIt($it.protocol)

func resetByPeer*(stream: QuicStream): bool =
  stream.stream.resetByPeer

proc connectOverQuic*(client, server: WakuNode): Future[RemotePeerInfo] {.async.} =
  ## Starts both nodes, and connects `client` to the QUIC address of `server`.
  await allFutures(client.start(), server.start())
  var ready = false
  defer:
    if not ready:
      await allFutures(client.stop(), server.stop())
  let serverInfo = server.switch.peerInfo.toRemotePeerInfo()
  serverInfo.addrs.keepItIf("quic-v1" in $it)
  await client.connectToNodes(@[serverInfo])
  doAssert client.switch.isConnected(serverInfo.peerId)
  ready = true
  return serverInfo
