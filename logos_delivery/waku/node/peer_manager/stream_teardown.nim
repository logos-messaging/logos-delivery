{.push raises: [].}

import chronos, chronicles, libp2p/stream/connection

logScope:
  topics = "waku stream teardown"

const
  CloseWithEofTimeout* = chronos.seconds(1)
    ## Bounds the wait for the remote EOF, so a peer that omits FIN cannot stall it.

  LastMessageEofTimeout* = chronos.seconds(10)
    ## The same limit for a stream whose last message is from this node.
    ## Over mplex, a reset can discard a message that a slow peer did not read yet.

proc readEof(
    stream: Connection, timeout: Duration
): Future[bool] {.async: (raises: []).} =
  ## Returns true if the peer ended its side of the stream in time, with no more data.
  if stream.atEof():
    return true
  var eofBuf: array[8, byte]
  try:
    return (await stream.readOnce(addr eofBuf[0], eofBuf.len).wait(timeout)) == 0
  except CancelledError, AsyncTimeoutError:
    return false
  except LPStreamError:
    # A mix connection reports the end of its data as an error.
    return stream.atEof()

# TODO: workaround until nim-libp2p `closeWithEOF` has a time limit and then resets.
# A QUIC or mplex stream stays in memory if `close` ends it before its EOF is read.
# After `closeWithEOF`, `reset` does not reach the stream in an `OptimisticStream`.
# So this proc ends only the write side, waits for the EOF, and resets if none comes.
# After that fix, replace the calls of this proc with `closeWithEOF`.
proc closeWithEofOrReset*(
    stream: Connection, timeout = CloseWithEofTimeout
) {.async: (raises: []).} =
  ## Ends a stream after a complete exchange.
  ## After a failed exchange, call `reset` instead.
  ## Resets the stream if the peer does not end its side in time, or on a cancel.
  await stream.closeWrite()
  if await stream.readEof(timeout):
    await stream.close()
  else:
    trace "Stream has no remote EOF, resetting it",
      peerId = shortLog(stream.peerId), protocol = stream.protocol
    await stream.reset()
