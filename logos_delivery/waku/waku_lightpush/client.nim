import libp2p/crypto/crypto
{.push raises: [].}

import results, chronicles, chronos, metrics, stew/byteutils
import libp2p/peerid, libp2p/stream/connection
import
  ../waku_core/peers,
  ../node/peer_manager,
  ../utils/requests,
  ../waku_core,
  ./common,
  ./protocol_metrics,
  ./rpc,
  ./rpc_codec

logScope:
  topics = "waku lightpush client"

const PushRequestTimeout = chronos.seconds(5)
  ## Default limit for writing a request and reading its reply on an opened stream.

const CloseWithEofTimeout = chronos.seconds(1)
  ## Bounds waiting for remote EOF after a reply so a peer that omits FIN cannot stall teardown.

type WakuLightPushClient* = ref object
  rng*: crypto.Rng
  peerManager*: PeerManager
  pushRequestTimeout: Duration = PushRequestTimeout
    ## Default RPC timeout on an opened stream, overridable via `timeout` in `publish`.

proc new*(T: type WakuLightPushClient, peerManager: PeerManager, rng: crypto.Rng): T =
  return WakuLightPushClient(peerManager: peerManager, rng: rng)

# TODO: workaround until nim-libp2p exposes a stream exchange with one deadline.
# Kademlia has a private `exchange` in message_sender.nim for write and read.
# Then replace the inline `writeLp`/`readLp` waits with that call.
# Keep `PeerManager` dialing, the `conn` path, and Waku error/metric mapping here.
# Duplicated in waku_filter_v2/client.nim and waku_lightpush/client.nim.
proc timeLeft(timeout: Duration, start: Moment): Duration =
  ## Remaining part of `timeout` for a wait that started at `start`.
  if timeout.isInfinite():
    return timeout
  return timeout - (Moment.now() - start)

proc phaseTimeout(
    timeout: Opt[Duration], start: Moment, defaultLimit: Duration
): Duration =
  let limit = timeout.valueOr:
    return defaultLimit
  return timeLeft(limit, start)

proc dialLightpushPeer(
    wl: WakuLightPushClient,
    peer: PeerId | RemotePeerInfo,
    peerId: PeerId,
    timeout: Opt[Duration],
    start: Moment,
): Future[Result[Connection, ErrorStatus]] {.async.} =
  let dialTimeout =
    min(phaseTimeout(timeout, start, DefaultDialTimeout), DefaultDialTimeout)
  if dialTimeout <= ZeroDuration:
    debug "Lightpush timed out before dial", peerId = shortLog(peerId)
    return err(
      ErrorStatus(
        code: LightPushErrorCode.SERVICE_NOT_AVAILABLE,
        desc: Opt.some("Lightpush timed out before dial"),
        localErrorCode: PublishLocalErrorCode.DialFailure,
      )
    )
  let dialStart = Moment.now()
  let dialRes = await wl.peerManager.dialPeer(peer, WakuLightPushCodec, dialTimeout)
  let connection = dialRes.valueOr:
    logos_delivery_lightpush_v3_errors.inc(labelValues = [dialFailure])
    if timeLeft(dialTimeout, dialStart) <= ZeroDuration:
      debug "Lightpush dial timed out",
        peerId = shortLog(peerId), dialTimeout = dialTimeout
      return err(
        ErrorStatus(
          code: LightPushErrorCode.SERVICE_NOT_AVAILABLE,
          desc: Opt.some("Lightpush dial timed out after: " & $dialTimeout),
          localErrorCode: PublishLocalErrorCode.DialFailure,
        )
      )
    debug "Lightpush dial failed", peerId = shortLog(peerId)
    return err(
      ErrorStatus(
        code: LightPushErrorCode.NO_PEERS_TO_RELAY,
        desc: Opt.some(dialFailure & ": " & $peer & " is not accessible"),
        localErrorCode: PublishLocalErrorCode.DialFailure,
      )
    )
  return ok(connection)

proc sendPushRequest(
    wl: WakuLightPushClient,
    req: LightPushRequest,
    peer: PeerId | RemotePeerInfo,
    timeout: Opt[Duration],
    conn: Opt[Connection] = Opt.none(Connection),
): Future[WakuLightPushResult] {.async.} =
  let start = Moment.now()
  let peerId = when peer is PeerId: peer else: peer.peerId

  let connection = conn.valueOr:
    (await wl.dialLightpushPeer(peer, peerId, timeout, start)).valueOr:
      return err(error)

  var replied = false
  defer:
    if replied:
      # TODO: workaround for iftech/nim-libp2p#3701 and untimed `closeWithEOF`.
      # Needs `closeWithEOF` to take a timeout and reset the stream on timeout.
      # Then replace this `if replied:` branch with that call (keep `else: reset()`).
      # Duplicated in waku_filter_v2/client.nim and waku_lightpush/client.nim.

      # Half-close writes first so a reset still reaches the wrapped stream if EOF times out.
      await connection.closeWrite()
      if not connection.atEof():
        var eofBuf: array[8, byte]
        try:
          if (
            await noCancel connection.readOnce(addr eofBuf[0], eofBuf.len).wait(
              CloseWithEofTimeout
            )
          ) != 0:
            trace "Unexpected bytes while waiting for EOF", peerId = shortLog(peerId)
            await connection.reset()
          else:
            await connection.close()
        except AsyncTimeoutError:
          trace "Lightpush stream EOF wait timed out", peerId = shortLog(peerId)
          await connection.reset()
        except LPStreamError:
          await connection.close()
      else:
        await connection.close()
    else:
      await connection.reset()

  let rpcTimeout = phaseTimeout(timeout, start, wl.pushRequestTimeout)
  if rpcTimeout <= ZeroDuration:
    debug "Lightpush timed out before write", peerId = shortLog(peerId)
    return lightpushResultServiceUnavailable(
      "Lightpush timed out before write", PublishLocalErrorCode.RequestWriteFailed
    )

  let rpcStart = Moment.now()
  try:
    await connection.writeLp(req.encode()).wait(rpcTimeout)
  except AsyncTimeoutError:
    debug "Lightpush write timed out", peerId = shortLog(peerId), timeout = rpcTimeout
    logos_delivery_lightpush_v3_errors.inc(labelValues = [writeFailure])
    return lightpushResultServiceUnavailable(
      "Lightpush write timed out after: " & $rpcTimeout,
      PublishLocalErrorCode.RequestWriteFailed,
    )
  except LPStreamError as exc:
    debug "Lightpush write failed", peerId = shortLog(peerId), error = exc.msg
    logos_delivery_lightpush_v3_errors.inc(labelValues = [writeFailure])
    return lightpushResultInternalError(
      "Lightpush write failed: " & exc.msg, PublishLocalErrorCode.RequestWriteFailed
    )

  let readTimeout = timeLeft(rpcTimeout, rpcStart)
  if readTimeout <= ZeroDuration:
    debug "Lightpush timed out before read", peerId = shortLog(peerId)
    return lightpushResultServiceUnavailable(
      "Lightpush timed out before read", PublishLocalErrorCode.ResponseReadFailed
    )

  var buffer: seq[byte]
  try:
    buffer = await connection.readLp(DefaultMaxPushResponseSize).wait(readTimeout)
  except AsyncTimeoutError:
    debug "Lightpush read timed out", peerId = shortLog(peerId), timeout = readTimeout
    logos_delivery_lightpush_v3_errors.inc(labelValues = [readFailure])
    return lightpushResultServiceUnavailable(
      "Lightpush read timed out after: " & $readTimeout,
      PublishLocalErrorCode.ResponseReadFailed,
    )
  except LPStreamError as exc:
    debug "Lightpush read failed", peerId = shortLog(peerId), error = exc.msg
    logos_delivery_lightpush_v3_errors.inc(labelValues = [readFailure])
    return lightpushResultInternalError(
      "Lightpush read failed: " & exc.msg, PublishLocalErrorCode.ResponseReadFailed
    )

  let response = LightpushResponse.decode(buffer).valueOr:
    debug "Failed to decode response"
    logos_delivery_lightpush_v3_errors.inc(labelValues = [decodeRpcFailure])
    return lightpushResultInternalError(
      decodeRpcFailure, PublishLocalErrorCode.ResponseDecodeFailed
    )

  # Rate-limited, oversized and undecodable requests are rejected before the
  # requestId is read, so the service answers with the placeholder id "N/A".
  if response.requestId != req.requestId and
      response.statusCode notin
      [LightPushErrorCode.TOO_MANY_REQUESTS, LightPushErrorCode.PAYLOAD_TOO_LARGE] and
      not (
        response.statusCode == LightPushErrorCode.BAD_REQUEST and
        response.requestId == UnknownRequestId
      ):
    debug "Response failure, requestId mismatch",
      requestId = req.requestId, responseRequestId = response.requestId
    return lightpushResultInternalError(
      "response failure, requestId mismatch",
      PublishLocalErrorCode.ResponseRequestIdMismatch,
    )

  replied = true
  return toPushResult(response)

proc publish*(
    wl: WakuLightPushClient,
    pubSubTopic: Opt[PubsubTopic] = Opt.none(PubsubTopic),
    wakuMessage: WakuMessage,
    dest: Connection | PeerId | RemotePeerInfo,
    timeout: Opt[Duration] = Opt.none(Duration),
): Future[WakuLightPushResult] {.async, gcsafe.} =
  let message = ensureTimestampSet(wakuMessage)

  let msgHash = computeMessageHash(pubSubTopic.get(""), message).to0xHex()

  let peerId =
    when dest is Connection:
      dest.peerId
    elif dest is RemotePeerInfo:
      dest.peerId
    else:
      dest

  debug "Publish",
    myPeerId = shortLog(wl.peerManager.switch.peerInfo.peerId),
    peerId = shortLog(peerId),
    msg_hash = msgHash,
    sentTime = getNowInNanosecondTime()

  let request = LightpushRequest(
    requestId: generateRequestId(wl.rng), pubsubTopic: pubSubTopic, message: message
  )

  when dest is Connection:
    return await wl.sendPushRequest(request, dest.peerId, timeout, Opt.some(dest))
  else:
    return await wl.sendPushRequest(request, dest, timeout)

proc publishToAny*(
    wl: WakuLightPushClient, pubsubTopic: PubsubTopic, wakuMessage: WakuMessage
): Future[WakuLightPushResult] {.async, gcsafe.} =
  # Like publish, but selects a peer automatically from the peer manager
  let peer = wl.peerManager.selectPeer(WakuLightPushCodec).valueOr:
    return lighpushErrorResult(
      LightPushErrorCode.NO_PEERS_TO_RELAY, "no suitable remote peers",
      PublishLocalErrorCode.NoServicePeer,
    )
  return await wl.publish(Opt.some(pubsubTopic), wakuMessage, peer)

proc publishWithConn*(
    wl: WakuLightPushClient,
    pubSubTopic: PubsubTopic,
    message: WakuMessage,
    conn: Connection,
    destPeer: PeerId,
): Future[WakuLightPushResult] {.async, gcsafe.} =
  return await wl.publish(Opt.some(pubSubTopic), message, conn)
