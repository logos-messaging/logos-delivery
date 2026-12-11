import libp2p/crypto/crypto
{.push raises: [].}

import results, chronicles, chronos, metrics, stew/byteutils
import libp2p/peerid, libp2p/stream/connection
import
  ../common/rpc_exchange,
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
  ## Default limit for writing a request and reading its reply on an opened
  ## stream (excludes `DefaultDialTimeout`), chosen to bound unresponsive peers
  ## while leaving margin for healthy single-hop replies and retries.

type WakuLightPushClient* = ref object
  rng*: crypto.Rng
  peerManager*: PeerManager
  pushRequestTimeout: Duration = PushRequestTimeout
    ## Default RPC timeout on an opened stream; callers can also pass an
    ## explicit dial + RPC `timeout` to `publish`.

proc new*(T: type WakuLightPushClient, peerManager: PeerManager, rng: crypto.Rng): T =
  return WakuLightPushClient(peerManager: peerManager, rng: rng)

## Short log string for peer identifiers (overloads for convenience)
func shortPeerId(peer: PeerId): string =
  shortLog(peer)

func shortPeerId(peer: RemotePeerInfo): string =
  shortLog(peer.peerId)

proc handleExchangeError(peerId: string, error: RpcExchangeError): WakuLightPushResult =
  debug "Lightpush request failed",
    peerId = peerId, kind = error.kind, error = error.detail
  case error.kind
  of RpcExchangeErrorKind.WriteTimedOut:
    logos_delivery_lightpush_v3_errors.inc(labelValues = [writeFailure])
    return lightpushResultServiceUnavailable(
      "Failed to write request to peer: " & error.detail,
      PublishLocalErrorCode.RequestWriteFailed,
    )
  of RpcExchangeErrorKind.WriteFailed:
    logos_delivery_lightpush_v3_errors.inc(labelValues = [writeFailure])
    return lightpushResultInternalError(
      "Failed to write request to peer: " & error.detail,
      PublishLocalErrorCode.RequestWriteFailed,
    )
  of RpcExchangeErrorKind.ReadTimedOut:
    logos_delivery_lightpush_v3_errors.inc(labelValues = [readFailure])
    return lightpushResultServiceUnavailable(
      "Failed to read response from peer: " & error.detail,
      PublishLocalErrorCode.ResponseReadFailed,
    )
  of RpcExchangeErrorKind.ReadFailed:
    logos_delivery_lightpush_v3_errors.inc(labelValues = [readFailure])
    return lightpushResultInternalError(
      "Failed to read response from peer: " & error.detail,
      PublishLocalErrorCode.ResponseReadFailed,
    )

proc dialLightpushPeer(
    wl: WakuLightPushClient, peer: PeerId | RemotePeerInfo, budget: RpcBudget
): Future[Result[Connection, ErrorStatus]] {.async.} =
  let dialTimeout = min(budget.left(DefaultDialTimeout), DefaultDialTimeout)
  if dialTimeout <= ZeroDuration:
    debug "Lightpush request timed out before dial", peerId = shortPeerId(peer)
    return err(
      ErrorStatus(
        code: LightPushErrorCode.SERVICE_NOT_AVAILABLE,
        desc: Opt.some("Lightpush request timed out before dial"),
        localErrorCode: PublishLocalErrorCode.DialFailure,
      )
    )
  let dialRes =
    await wl.peerManager.dialPeer(peer, WakuLightPushCodec, dialTimeout = dialTimeout)
  let connection = dialRes.valueOr:
    logos_delivery_lightpush_v3_errors.inc(labelValues = [dialFailure])
    if budget.left(DefaultDialTimeout) <= ZeroDuration:
      debug "Lightpush dial timed out",
        peerId = shortPeerId(peer), dialTimeout = dialTimeout
      return err(
        ErrorStatus(
          code: LightPushErrorCode.SERVICE_NOT_AVAILABLE,
          desc: Opt.some("Lightpush dial timed out: " & $peer),
          localErrorCode: PublishLocalErrorCode.DialFailure,
        )
      )
    debug "Lightpush dial failed", peerId = shortPeerId(peer)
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
    budget: RpcBudget,
    conn: Opt[Connection] = Opt.none(Connection),
): Future[WakuLightPushResult] {.async.} =
  let connection = conn.valueOr:
    (await wl.dialLightpushPeer(peer, budget)).valueOr:
      return err(error)

  let buffer = (
    await exchangeRpc(
      connection,
      req.encode(),
      DefaultMaxPushResponseSize,
      budget.left(wl.pushRequestTimeout),
    )
  ).valueOr:
    return handleExchangeError(shortPeerId(peer), error)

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
    timeout: Opt[Duration] = Opt.none(Duration),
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
    msg_hash = msgHash,
    sentTime = getNowInNanosecondTime()

  let request = LightpushRequest(
    requestId: generateRequestId(wl.rng), pubsubTopic: pubSubTopic, message: message
  )
  let budget = RpcBudget.init(timeout)

  when dest is Connection:
    return await wl.sendPushRequest(request, dest.peerId, budget, Opt.some(dest))
  else:
    return await wl.sendPushRequest(request, dest, budget)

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
