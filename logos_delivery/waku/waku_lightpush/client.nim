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

type WakuLightPushClient* = ref object
  rng*: crypto.Rng
  peerManager*: PeerManager

proc new*(T: type WakuLightPushClient, peerManager: PeerManager, rng: crypto.Rng): T =
  WakuLightPushClient(peerManager: peerManager, rng: rng)

## Short log string for peer identifiers (overloads for convenience)
func shortPeerId(peer: PeerId): string =
  shortLog(peer)

func shortPeerId(peer: RemotePeerInfo): string =
  shortLog(peer.peerId)

proc sendPushRequest(
    wl: WakuLightPushClient,
    req: LightPushRequest,
    peer: PeerId | RemotePeerInfo,
    conn: Opt[Connection] = Opt.none(Connection),
    exchangeTimeout = InfiniteDuration,
): Future[WakuLightPushResult] {.async.} =
  let connection = conn.valueOr:
    (await wl.peerManager.dialPeer(peer, WakuLightPushCodec)).valueOr:
      logos_delivery_lightpush_v3_errors.inc(labelValues = [dialFailure])
      return lighpushErrorResult(
        LightPushErrorCode.NO_PEERS_TO_RELAY,
        dialFailure & ": " & $peer & " is not accessible",
        PublishLocalErrorCode.DialFailure,
      )

  var receivedReply = false
  defer:
    # A timed-out request must release the stream without waiting for the peer.
    if receivedReply:
      await connection.close()
    else:
      await connection.reset()

  var requestWritten = false
  proc exchange(): Future[seq[byte]] {.
      async: (raises: [CancelledError, LPStreamError])
  .} =
    await connection.writeLP(req.encode())
    requestWritten = true
    return await connection.readLp(DefaultMaxPushResponseSize)

  var buffer: seq[byte]
  try:
    if exchangeTimeout.isZero():
      raise newException(AsyncTimeoutError, "lightpush exchange timed out")
    buffer = await exchange().wait(exchangeTimeout)
    receivedReply = true
  except LPStreamError, AsyncTimeoutError:
    let (phase, code) =
      if requestWritten:
        ("read response from", PublishLocalErrorCode.ResponseReadFailed)
      else:
        ("write request to", PublishLocalErrorCode.RequestWriteFailed)
    let detail = getCurrentExceptionMsg()
    debug "Lightpush exchange failed", phase = phase, error = detail
    return lightpushResultInternalError("Failed to " & phase & " peer: " & detail, code)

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

  return toPushResult(response)

proc publish*(
    wl: WakuLightPushClient,
    pubSubTopic: Opt[PubsubTopic] = Opt.none(PubsubTopic),
    wakuMessage: WakuMessage,
    dest: Connection | PeerId | RemotePeerInfo,
    exchangeTimeout = InfiniteDuration,
): Future[WakuLightPushResult] {.async, gcsafe.} =
  let message = ensureTimestampSet(wakuMessage)

  let msgHash = computeMessageHash(pubSubTopic.get(""), message).to0xHex()

  let peerIdStr =
    when dest is Connection:
      shortPeerId(dest.peerId)
    else:
      shortPeerId(dest)

  debug "Publish",
    myPeerId = wl.peerManager.switch.peerInfo.peerId,
    peerId = peerIdStr,
    msgHash = msgHash,
    sentTime = getNowInNanosecondTime()

  let request = LightpushRequest(
    requestId: generateRequestId(wl.rng), pubsubTopic: pubSubTopic, message: message
  )

  let relayPeerCount =
    when dest is Connection:
      ?await wl.sendPushRequest(request, dest.peerId, Opt.some(dest), exchangeTimeout)
    else:
      ?await wl.sendPushRequest(request, dest, exchangeTimeout = exchangeTimeout)

  return lightpushSuccessResult(relayPeerCount)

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
