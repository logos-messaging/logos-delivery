{.push raises: [].}

import
  std/sequtils,
  results,
  chronicles,
  chronos,
  metrics,
  libp2p/protocols/protocol,
  libp2p/stream/connection,
  libp2p/crypto/crypto,
  eth/p2p/discoveryv5/enr
import
  ../common/nimchronos,
  ../node/peer_manager/stream_teardown,
  ../waku_core,
  ./rpc,
  ../common/callbacks

from ../waku_core/codecs import WakuMetadataCodec
export WakuMetadataCodec

logScope:
  topics = "waku metadata"

const
  RpcResponseMaxBytes* = 1024
  MetadataExchangeTimeout* = chronos.seconds(10)

type WakuMetadata* = ref object of LPProtocol
  clusterId*: uint32
  getShards: GetShards

proc respond(
    m: WakuMetadata, conn: Connection
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  let response = WakuMetadataResponse(
    clusterId: Opt.some(m.clusterId.uint32), shards: m.getShards().mapIt(it.uint32)
  )

  try:
    await conn.writeLP(response.encode()).wait(MetadataExchangeTimeout)
  except CancelledError as e:
    raise e
  except AsyncTimeoutError:
    return err("write timed out after: " & $MetadataExchangeTimeout)
  except CatchableError as e:
    return err(e.msg)

  return ok()

proc exchange(
    m: WakuMetadata, conn: Connection
): Future[Result[WakuMetadataResponse, string]] {.async: (raises: [CancelledError]).} =
  let request = WakuMetadataRequest(
    clusterId: Opt.some(m.clusterId), shards: m.getShards().mapIt(it.uint32)
  )

  try:
    await conn.writeLP(request.encode()).wait(MetadataExchangeTimeout)
  except CancelledError as e:
    raise e
  except AsyncTimeoutError:
    return err("write timed out after: " & $MetadataExchangeTimeout)
  except CatchableError as e:
    return err("write failed: " & e.msg)

  var buffer: seq[byte]
  try:
    buffer = await conn.readLp(RpcResponseMaxBytes).wait(MetadataExchangeTimeout)
  except CancelledError as e:
    raise e
  except AsyncTimeoutError:
    return err("read timed out after: " & $MetadataExchangeTimeout)
  except CatchableError as e:
    return err("read failed: " & e.msg)

  let response = WakuMetadataResponse.decode(buffer).valueOr:
    return err("decode failed: " & $error)

  return ok(response)

proc request*(
    m: WakuMetadata, conn: Connection
): Future[Result[WakuMetadataResponse, string]] {.async: (raises: [CancelledError]).} =
  ## Asks the peer of `conn` for its metadata, and closes `conn`.
  try:
    let response = await m.exchange(conn)
    if response.isErr():
      await noCancel conn.reset()
    else:
      await noCancel conn.closeWithEofOrReset()
    return response
  except CancelledError as e:
    await noCancel conn.reset()
    raise e

proc serve(
    m: WakuMetadata, conn: Connection
): Future[bool] {.async: (raises: [CancelledError]).} =
  var buffer: seq[byte]
  try:
    buffer = await conn.readLp(RpcResponseMaxBytes).wait(MetadataExchangeTimeout)
  except CancelledError as e:
    raise e
  except AsyncTimeoutError:
    debug "Connection reading timed out",
      peerId = shortLog(conn.peerId), timeout = MetadataExchangeTimeout
    return false
  except CatchableError as e:
    debug "Connection reading error", peerId = shortLog(conn.peerId), error = e.msg
    return false

  let response = WakuMetadataResponse.decode(buffer).valueOr:
    debug "Response decoding error", peerId = shortLog(conn.peerId), error = error
    return false

  debug "Received WakuMetadata request",
    remoteClusterId = response.clusterId,
    remoteShards = response.shards,
    localClusterId = m.clusterId,
    localShards = m.getShards(),
    peerId = shortLog(conn.peerId)

  (await m.respond(conn)).isOkOr:
    debug "Failed to respond to WakuMetadata request",
      peerId = shortLog(conn.peerId), error = error
    return false
  return true

proc initProtocolHandler(m: WakuMetadata) =
  proc handler(conn: Connection, proto: string) {.async: (raises: [CancelledError]).} =
    var served = false
    try:
      served = await m.serve(conn)
    except CancelledError as e:
      await noCancel conn.reset()
      raise e
    if served:
      await noCancel conn.closeWithEofOrReset(LastMessageEofTimeout)
    else:
      await noCancel conn.reset()

  m.handler = handler
  m.codec = WakuMetadataCodec

proc new*(T: type WakuMetadata, clusterId: uint32, getShards: GetShards): T =
  let wm = WakuMetadata(clusterId: clusterId, getShards: getShards)

  wm.initProtocolHandler()

  info "Created WakuMetadata protocol",
    clusterId = wm.clusterId, shards = wm.getShards()

  return wm
