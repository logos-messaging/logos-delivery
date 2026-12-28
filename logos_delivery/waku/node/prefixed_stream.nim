{.push raises: [].}

## A stream that gives back bytes that were already read from it.
## A wrapper can read and check a message, then let the next handler read it.
## The wrapper can also see what that handler writes.
## It can also change the first message that the handler reads.

import chronos
import libp2p/[stream/connection, varint]

const MaxFirstMessageSize = 4096
  ## The largest reservation answer that the libp2p `RelayClient` reads.

type
  WriteObserver* = proc(data: openArray[byte]) {.gcsafe, raises: [].}
  MessageFilter* = proc(message: seq[byte]): seq[byte] {.gcsafe, raises: [].}

  PrefixedStream* = ref object of Connection
    inner: Stream
    prefix: seq[byte]
    offset: int
    onWrite: WriteObserver
    onFirstMessage: MessageFilter
    isFirstMessageRead: bool

proc new*(
    T: type PrefixedStream,
    inner: Stream,
    prefix: sink seq[byte],
    onWrite: WriteObserver = nil,
    onFirstMessage: MessageFilter = nil,
): T =
  ## Reads return `prefix` first, then the bytes of `inner`.
  ## `onWrite` gets the bytes of each write before `inner` does.
  ## `onFirstMessage` changes the first message of `inner` before it is read.
  let stream = T(
    inner: inner,
    prefix: prefix,
    onWrite: onWrite,
    onFirstMessage: onFirstMessage,
    objName: "PrefixedStream",
    dir: inner.dir,
    transportDir: inner.transportDir,
    peerId: inner.peerId,
    observedAddr: inner.observedAddr,
    localAddr: inner.localAddr,
    protocol: inner.protocol,
  )
  when defined(libp2p_agents_metrics):
    stream.shortAgent = inner.shortAgent
  stream.initStream()
  return stream

func encodePrefixedLp*(payload: openArray[byte]): seq[byte] =
  ## Frames `payload` like `writeLp`, so that `readLp` can read it again.
  let length = PB.toBytes(payload.len.uint64)
  return @(length.toOpenArray()) & @payload

method getWrapped*(s: PrefixedStream): Connection =
  return s.inner

method atEof*(s: PrefixedStream): bool =
  return s.offset >= s.prefix.len and s.inner.atEof()

method closed*(s: PrefixedStream): bool =
  return s.isClosed or s.inner.closed()

method join*(s: PrefixedStream): Future[void] {.async: (raises: [CancelledError]).} =
  await s.inner.join()
  if not s.closeEvent.isNil() and not s.closeEvent.isSet():
    if s.isClosed:
      await s.closeEvent.wait()
    else:
      await s.close()

method readOnce*(
    s: PrefixedStream, pbytes: pointer, nbytes: int
): Future[int] {.async: (raises: [CancelledError, LPStreamError]).} =
  if not s.onFirstMessage.isNil() and not s.isFirstMessageRead:
    s.isFirstMessageRead = true
    let message = await s.inner.readLp(MaxFirstMessageSize)
    s.prefix.add(encodePrefixedLp(s.onFirstMessage(message)))
  if s.offset < s.prefix.len:
    let count = min(nbytes, s.prefix.len - s.offset)
    if count > 0:
      copyMem(pbytes, addr s.prefix[s.offset], count)
      s.offset.inc(count)
    return count
  return await s.inner.readOnce(pbytes, nbytes)

method write*(
    s: PrefixedStream, msg: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  if not s.onWrite.isNil():
    s.onWrite(msg)
  await s.inner.write(move(msg))

method closeWrite*(s: PrefixedStream): Future[void] {.async: (raises: []).} =
  await s.inner.closeWrite()

method closeImpl*(s: PrefixedStream): Future[void] {.async: (raises: []).} =
  await s.inner.close()
  if not s.closeEvent.isNil() and not s.closeEvent.isSet():
    await procCall Connection(s).closeImpl()

method resetImpl*(s: PrefixedStream): Future[void] {.async: (raises: []).} =
  await s.inner.reset()
  if not s.closeEvent.isNil() and not s.closeEvent.isSet():
    await procCall Connection(s).closeImpl()
