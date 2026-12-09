{.push raises: [].}

import chronos, results, libp2p/stream/connection

const CloseWithEofTimeout = chronos.seconds(1)
  ## Bounds `closeWithEOF` after a reply: long enough for a healthy peer's FIN
  ## across high-latency links, short enough that a peer omitting FIN cannot
  ## stall stream teardown until libp2p's idle reset.

type
  RpcBudget* = object
    ## A caller `timeout` limits dial and exchange together. With `none`, each
    ## phase keeps its own default limit.
    timeout: Opt[Duration]
    start: Moment

  RpcExchangeErrorKind* {.pure.} = enum
    WriteTimedOut
    WriteFailed
    ReadTimedOut
    ReadFailed

  RpcExchangeError* = object
    kind*: RpcExchangeErrorKind
    detail*: string

proc init*(T: type RpcBudget, timeout: Opt[Duration]): T =
  return RpcBudget(timeout: timeout, start: Moment.now())

proc left*(budget: RpcBudget, phaseLimit: Duration): Duration =
  ## Remaining time for a phase whose default bound is `phaseLimit`.
  let timeout = budget.timeout.valueOr:
    return phaseLimit
  if timeout.isInfinite():
    return timeout
  let elapsed = Moment.now() - budget.start
  if elapsed >= timeout:
    return ZeroDuration
  return timeout - elapsed

proc exchangeRpc*(
    conn: Connection, payload: seq[byte], maxResponseSize: int, timeout: Duration
): Future[Result[seq[byte], RpcExchangeError]] {.async: (raises: [CancelledError]).} =
  ## Writes `payload`, reads a length-prefixed reply within `timeout`, and
  ## closes `conn`: gracefully (up to `CloseWithEofTimeout`) after a reply, or
  ## via `reset()` on error, timeout, or cancel.
  var replied = false
  defer:
    if replied:
      discard await noCancel conn.closeWithEOF().withTimeout(CloseWithEofTimeout)
    else:
      await conn.reset()

  if timeout <= ZeroDuration:
    return err(
      RpcExchangeError(
        kind: RpcExchangeErrorKind.WriteTimedOut, detail: "timed out before write"
      )
    )

  var requestWritten = false
  proc exchange(): Future[seq[byte]] {.
      async: (raises: [CancelledError, LPStreamError])
  .} =
    await conn.writeLp(payload)
    requestWritten = true
    return await conn.readLp(maxResponseSize)

  try:
    let reply = await exchange().wait(timeout)
    replied = true
    return ok(reply)
  except AsyncTimeoutError:
    let kind =
      if requestWritten:
        RpcExchangeErrorKind.ReadTimedOut
      else:
        RpcExchangeErrorKind.WriteTimedOut
    return err(RpcExchangeError(kind: kind, detail: "timed out after " & $timeout))
  except LPStreamError as exc:
    let kind =
      if requestWritten:
        RpcExchangeErrorKind.ReadFailed
      else:
        RpcExchangeErrorKind.WriteFailed
    return err(RpcExchangeError(kind: kind, detail: exc.msg))
