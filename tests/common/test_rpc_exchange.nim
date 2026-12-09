{.used.}

import chronos, results, testutils/unittests, libp2p/stream/connection
import logos_delivery/waku/common/rpc_exchange {.all.}

type
  StalledWriteConnectionRef = ref object of Connection
    writeStarted: bool
    writeCancelled: bool

  StalledReadConnectionRef = ref object of Connection
    readStarted: bool

  FailingConnectionRef = ref object of Connection
    failOnWrite: bool

  ReplyConnectionRef = ref object of Connection
    written: seq[byte]
    reply: seq[byte]
    readOffset: int
    stallOnEof: bool
    stalledAfterReply: bool

method write(
    s: StalledWriteConnectionRef, msg: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  s.writeStarted = true
  try:
    await sleepAsync(chronos.seconds(30))
  except CancelledError as exc:
    s.writeCancelled = true
    raise exc

method write(
    s: StalledReadConnectionRef, msg: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  return

method readOnce(
    s: StalledReadConnectionRef, pbytes: pointer, nbytes: int
): Future[int] {.async: (raises: [CancelledError, LPStreamError]).} =
  s.readStarted = true
  await sleepAsync(chronos.seconds(30))
  return 0

method write(
    s: FailingConnectionRef, msg: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  if s.failOnWrite:
    raise newException(LPStreamError, "synthetic write error")
  return

method readOnce(
    s: FailingConnectionRef, pbytes: pointer, nbytes: int
): Future[int] {.async: (raises: [CancelledError, LPStreamError]).} =
  raise newException(LPStreamError, "synthetic read error")

method write(
    s: ReplyConnectionRef, msg: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  s.written.add(msg)
  return

method readOnce(
    s: ReplyConnectionRef, pbytes: pointer, nbytes: int
): Future[int] {.async: (raises: [CancelledError, LPStreamError]).} =
  let remaining = s.reply.len - s.readOffset
  if remaining <= 0:
    if s.stallOnEof:
      s.stalledAfterReply = true
      await sleepAsync(chronos.hours(1))
    return 0
  let toCopy = min(nbytes, remaining)
  copyMem(pbytes, addr s.reply[s.readOffset], toCopy)
  s.readOffset += toCopy
  return toCopy

suite "RpcExchange":
  asyncTest "RpcBudget handles default, infinite, zero, and finite deadlines":
    let zeroInit = default(RpcBudget)
    check:
      zeroInit.left(chronos.seconds(10)) == chronos.seconds(10)
      zeroInit.left(chronos.seconds(5)) == chronos.seconds(5)

    let defaultBudget = RpcBudget.init(Opt.none(Duration))
    check:
      defaultBudget.left(chronos.seconds(10)) == chronos.seconds(10)
      defaultBudget.left(chronos.seconds(5)) == chronos.seconds(5)

    let infBudget = RpcBudget.init(Opt.some(InfiniteDuration))
    check:
      infBudget.left(chronos.seconds(5)) == InfiniteDuration
      min(infBudget.left(chronos.seconds(10)), chronos.seconds(10)) ==
        chronos.seconds(10)

    let zeroBudget = RpcBudget.init(Opt.some(ZeroDuration))
    check:
      zeroBudget.left(chronos.seconds(10)) == ZeroDuration
      zeroBudget.left(chronos.seconds(5)) == ZeroDuration

    let finiteBudget = RpcBudget.init(Opt.some(chronos.milliseconds(150)))
    check finiteBudget.left(chronos.seconds(5)) > ZeroDuration
    await sleepAsync(chronos.milliseconds(200))
    check finiteBudget.left(chronos.seconds(5)) == ZeroDuration

  asyncTest "exchangeRpc writes request, reads reply, and classifies stream errors":
    let replyConn = ReplyConnectionRef(reply: @[3'u8, 0xaa'u8, 0xbb'u8, 0xcc'u8])
    replyConn.initStream()
    let okRes =
      await exchangeRpc(Connection(replyConn), @[1'u8, 2'u8], 64, chronos.seconds(1))
    check:
      okRes.isOk()
      okRes.get() == @[0xaa'u8, 0xbb'u8, 0xcc'u8]
      replyConn.written == @[2'u8, 1'u8, 2'u8]
      replyConn.isClosed
      not replyConn.wasResetLocally()

    let failWriteConn = FailingConnectionRef(failOnWrite: true)
    failWriteConn.initStream()
    let writeErr = await exchangeRpc(
      Connection(failWriteConn), @[1'u8, 2'u8], 64, chronos.seconds(1)
    )
    check:
      writeErr.isErr()
      writeErr.error.kind == RpcExchangeErrorKind.WriteFailed
      failWriteConn.wasResetLocally()

    let failReadConn = FailingConnectionRef(failOnWrite: false)
    failReadConn.initStream()
    let readErr =
      await exchangeRpc(Connection(failReadConn), @[1'u8, 2'u8], 64, chronos.seconds(1))
    check:
      readErr.isErr()
      readErr.error.kind == RpcExchangeErrorKind.ReadFailed
      failReadConn.wasResetLocally()

  asyncTest "exchangeRpc ends stalled write with WriteTimedOut and stalled read with ReadTimedOut":
    let writeConn = StalledWriteConnectionRef()
    writeConn.initStream()
    let writeRes = await exchangeRpc(
      Connection(writeConn), @[1'u8, 2'u8], 64, chronos.milliseconds(50)
    )
    check:
      writeConn.writeStarted
      writeConn.writeCancelled
      writeConn.wasResetLocally()
      writeRes.isErr()
      writeRes.error.kind == RpcExchangeErrorKind.WriteTimedOut

    let zeroConn = StalledWriteConnectionRef()
    zeroConn.initStream()
    let zeroRes =
      await exchangeRpc(Connection(zeroConn), @[1'u8, 2'u8], 64, ZeroDuration)
    check:
      not zeroConn.writeStarted
      not zeroConn.writeCancelled
      zeroConn.wasResetLocally()
      zeroRes.isErr()
      zeroRes.error.kind == RpcExchangeErrorKind.WriteTimedOut
      zeroRes.error.detail == "timed out before write"

    let negConn = StalledWriteConnectionRef()
    negConn.initStream()
    let negRes = await exchangeRpc(
      Connection(negConn), @[1'u8, 2'u8], 64, chronos.milliseconds(-1)
    )
    check:
      not negConn.writeStarted
      negConn.wasResetLocally()
      negRes.isErr()
      negRes.error.kind == RpcExchangeErrorKind.WriteTimedOut
      negRes.error.detail == "timed out before write"

    let readConn = StalledReadConnectionRef()
    readConn.initStream()
    let readRes = await exchangeRpc(
      Connection(readConn), @[1'u8, 2'u8], 64, chronos.milliseconds(50)
    )
    check:
      readConn.readStarted
      readConn.wasResetLocally()
      readRes.isErr()
      readRes.error.kind == RpcExchangeErrorKind.ReadTimedOut

  asyncTest "exchangeRpc bounds graceful closeWithEOF wait after a reply without FIN":
    let conn = ReplyConnectionRef(reply: @[2'u8, 0x11'u8, 0x22'u8], stallOnEof: true)
    conn.initStream()
    let fut = exchangeRpc(Connection(conn), @[1'u8], 64, chronos.seconds(5))
    check await fut.withTimeout(CloseWithEofTimeout + chronos.seconds(2))
    check:
      fut.completed()
      fut.read().isOk()
      fut.read().get() == @[0x11'u8, 0x22'u8]
      conn.isClosed
      conn.stalledAfterReply
