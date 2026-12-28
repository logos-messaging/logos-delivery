{.push raises: [].}

import results, chronos, chronicles, libp2p/stream/connection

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
): Future[Result[void, string]] {.async: (raises: []).} =
  ## Succeeds if the peer ends its side of the stream in time, with no more data.
  if stream.atEof():
    return ok()
  var eofBuf: array[8, byte]
  let bytesRead =
    try:
      await stream.readOnce(addr eofBuf[0], eofBuf.len).wait(timeout)
    except CancelledError:
      return err("stream EOF wait cancelled")
    except AsyncTimeoutError:
      return err("stream EOF wait timed out after: " & $timeout)
    except LPStreamError as exc:
      # A mix connection reports the end of its data as an error.
      if stream.atEof():
        return ok()
      return err("stream error while waiting for EOF: " & exc.msg)
  if bytesRead != 0:
    return err("unexpected bytes while waiting for EOF: " & $bytesRead)
  return ok()

# TODO: workaround for iftech/nim-libp2p#3701 and untimed `closeWithEOF`.
# Issue iftech/nim-libp2p#3701 (PR #3704) fixes `reset` on `OptimisticStream`.
# `closeWithEOF` still lacks a timeout and reset (no nim-libp2p issue yet).
# A QUIC/mplex stream leaks if `close` runs before EOF (see fcecin/nim-libp2p#18).
# After a bump with timed `closeWithEOF`, replace calls of this proc with it.
proc closeWithEofOrReset*(
    stream: Connection, timeout = CloseWithEofTimeout
) {.async: (raises: []).} =
  ## Ends a stream after a complete exchange.
  ## After a failed exchange, call `reset` instead.
  ## Resets the stream if the peer does not end its side in time, or on a cancel.
  await stream.closeWrite()
  (await stream.readEof(timeout)).isOkOr:
    trace "Stream EOF wait failed, resetting stream",
      peerId = shortLog(stream.peerId), protocol = stream.protocol, error = error
    await stream.reset()
    return
  await stream.close()
