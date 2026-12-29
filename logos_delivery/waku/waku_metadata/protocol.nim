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
import ../common/nimchronos, ../waku_core, ./rpc, ../common/callbacks

from ../waku_core/codecs import WakuMetadataCodec
export WakuMetadataCodec

logScope:
  topics = "waku metadata"

const RpcResponseMaxBytes* = 1024

type WakuMetadata* = ref object of LPProtocol
  clusterId*: uint32
  getShards: GetShards

proc respond(
    m: WakuMetadata, conn: Connection
): Future[Result[void, string]] {.async, gcsafe.} =
  let response = WakuMetadataResponse(
    clusterId: Opt.some(m.clusterId.uint32), shards: m.getShards().mapIt(it.uint32)
  )

  try:
    await conn.writeLP(response.encode())
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    return err(exc.msg)

  return ok()

proc request*(
    m: WakuMetadata, conn: Connection
): Future[Result[WakuMetadataResponse, string]] {.async, gcsafe.} =
  let request = WakuMetadataRequest(
    clusterId: Opt.some(m.clusterId), shards: m.getShards().mapIt(it.uint32)
  )

  var readOk = false
  defer:
    if readOk:
      try:
        await conn.closeWithEof()
      except CancelledError as exc:
        raise exc
      except CatchableError as exc:
        debug "Failed to close WakuMetadata request stream", error = exc.msg
    else:
      await noCancel conn.reset()

  try:
    await conn.writeLP(request.encode())
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    return err("write failed: " & exc.msg)

  var buffer: seq[byte]
  try:
    buffer = await conn.readLp(RpcResponseMaxBytes)
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    return err("read failed: " & exc.msg)

  let response = WakuMetadataResponse.decode(buffer).valueOr:
    return err("decode failed: " & $error)

  readOk = true
  return ok(response)

proc initProtocolHandler(m: WakuMetadata) =
  proc handler(conn: Connection, proto: string) {.async: (raises: [CancelledError]).} =
    var responded = false
    defer:
      if responded:
        # close, no data is expected
        await conn.closeWithEof()
      else:
        await noCancel conn.reset()

    var buffer: seq[byte]
    try:
      buffer = await conn.readLp(RpcResponseMaxBytes)
    except CancelledError as exc:
      raise exc
    except CatchableError as exc:
      debug "Connection reading error", error = exc.msg
      return

    let response = WakuMetadataResponse.decode(buffer).valueOr:
      debug "Response decoding error", error = error
      return

    debug "Received WakuMetadata request",
      remoteClusterId = response.clusterId,
      remoteShards = response.shards,
      localClusterId = m.clusterId,
      localShards = m.getShards(),
      peer = conn.peerId

    try:
      let respondRes = await m.respond(conn)
      if respondRes.isOk():
        responded = true
      else:
        debug "Failed to respond to WakuMetadata request", error = respondRes.error
    except CancelledError as exc:
      raise exc
    except CatchableError:
      debug "Failed to respond to WakuMetadata request",
        error = getCurrentExceptionMsg()

  m.handler = handler
  m.codec = WakuMetadataCodec

proc new*(T: type WakuMetadata, clusterId: uint32, getShards: GetShards): T =
  let wm = WakuMetadata(clusterId: clusterId, getShards: getShards)

  wm.initProtocolHandler()

  info "Created WakuMetadata protocol",
    clusterId = wm.clusterId, shards = wm.getShards()

  return wm
