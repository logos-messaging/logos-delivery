{.push raises: [].}

import
  std/[strutils, tables, net],
  chronos,
  chronicles,
  metrics,
  results,
  stew/byteutils,
  eth/common/keys,
  eth/p2p/discoveryv5/enr,
  libp2p/crypto/crypto,
  libp2p/protocols/ping,
  libp2p/protocols/pubsub/gossipsub,
  libp2p/protocols/pubsub/rpc/messages,
  libp2p/builders,
  libp2p/transports/tcptransport,
  libp2p/transports/wstransport,
  libp2p/stream/connection,
  libp2p/varint,
  libp2p_mix

import
  ../waku_node,
  ../../waku_core,
  ../../waku_core/topics/sharding,
  ../../waku_lightpush_legacy/client as legacy_lightpush_client,
  ../../waku_lightpush_legacy as legacy_lightpush_protocol,
  ../../waku_lightpush/client as lightpush_client,
  ../../waku_lightpush as lightpush_protocol,
  ../peer_manager,
  ../../common/protobuf,
  ../../common/rate_limit/setting,
  ../../rln,
  ../../rln/rln_plugin
from ../../rln/types import RlnErrorKind

logScope:
  topics = "waku node lightpush api"

const MountWithoutRelayError* = "cannot mount lightpush because relay is not mounted"

const MixReplyTimeout* = chronos.seconds(5)
  ## Time limit for one mix-routed lightpush, so a broken path costs one
  ## attempt.

const MixLightpushSurbs* = 1'u8
  ## The number of SURBs in a lightpush request over mix. One SURB, so the reply
  ## uses one path.

const MixLightpushRequestId = '0'.repeat(20)
  ## `generateRequestId` gives 20 hex characters.

const
  LightpushMessageFieldNumber = 21
  LightpushMessageTagSize =
    computeSize(FieldHeader.init(LightpushMessageFieldNumber, WireKind.LengthDelim))

proc mixLightpushSize*(
    pubsubTopic: PubsubTopic, message: WakuMessage
): tuple[size, limit: int] =
  ## The bytes that the lightpush client writes on a mix connection for
  ## `message`, and the bytes that remain in one mix message after the codec and
  ## the SURBs. `message` must have its timestamp and its proof.
  let request = LightpushRequest(
    requestId: MixLightpushRequestId,
    pubsubTopic: Opt.some(pubsubTopic),
    message: message,
  )
  let encoded = request.encode().len
  # `writeLp` adds the length prefix in the same write.
  let size = vsizeof(uint64(encoded)) + encoded
  let limit = getMaxMessageSizeForCodec(WakuLightPushCodec, MixLightpushSurbs).valueOr:
    error "Could not calculate mix message capacity", error = $error
    0
  return (size, limit)

proc mixLightpushMaxPayloadSize*(
    pubsubTopic: PubsubTopic, baseMessage: WakuMessage
): Result[int, string] =
  ## Largest payload for `baseMessage` that fits in one mix lightpush request.
  ## `baseMessage` must already have its timestamp and its proof.
  let maxBytes = getMaxMessageSizeForCodec(WakuLightPushCodec, MixLightpushSurbs).valueOr:
    return err("could not calculate mix message capacity: " & $error)
  if maxBytes <= 0:
    return err("mix message capacity is not positive")

  var emptyPayloadMsg = baseMessage
  emptyPayloadMsg.payload = @[]
  let baseMsgLen = Protobuf.computeSize(emptyPayloadMsg)
  let reqOverhead = uint64(
    Protobuf.computeSize(
      LightpushRequest(
        requestId: MixLightpushRequestId, pubsubTopic: Opt.some(pubsubTopic)
      )
    )
  )

  let wireLen =
    func (payloadLen: int): uint64 =
      let msgLen = encodedWakuMessageSize(baseMsgLen, payloadLen)
      let reqLen =
        if msgLen == 0:
          reqOverhead
        else:
          reqOverhead + uint64(LightpushMessageTagSize) +
            uint64(computeSize(puint64(msgLen))) + msgLen
      uint64(vsizeof(reqLen)) + reqLen

  let limit = uint64(maxBytes)
  let emptyWireLen = wireLen(0)
  if emptyWireLen > limit:
    return err("message overhead exceeds the mix packet capacity")

  return ok(findMaxPayload(maxBytes - int(emptyWireLen), limit, wireLen))

proc publishOverMix*(
    node: WakuNode,
    conn: Connection,
    pubsubTopic: PubsubTopic,
    message: WakuMessage,
    replyTimeout: Duration = MixReplyTimeout,
): Future[lightpush_protocol.WakuLightPushResult] {.async.} =
  ## Publishes on a mix connection and returns within `replyTimeout` (covering
  ## both first-hop dial and SURB reply). On cancel or timeout, `wait` cancels
  ## the child publish and awaits its teardown, which resets `conn` and
  ## releases reply credentials.
  if replyTimeout <= ZeroDuration:
    await conn.reset()
    debug "Mix lightpush timed out before write", pubsubTopic = pubsubTopic
    return lighpushErrorResult(
      LightPushErrorCode.SERVICE_NOT_AVAILABLE,
      "Lightpush over mix timed out before write",
      PublishLocalErrorCode.MixPublishTimedOut,
    )
  let publishFut = node.wakuLightpushClient.publish(
    Opt.some(pubsubTopic), message, conn, timeout = Opt.some(InfiniteDuration)
  )
  try:
    return await publishFut.wait(replyTimeout)
  except AsyncTimeoutError:
    debug "Mix lightpush timed out", pubsubTopic = pubsubTopic, timeout = replyTimeout
    return lighpushErrorResult(
      LightPushErrorCode.SERVICE_NOT_AVAILABLE,
      "Lightpush over mix timed out after: " & $replyTimeout,
      PublishLocalErrorCode.MixPublishTimedOut,
    )

## Waku lightpush
proc mountLegacyLightPush*(
    node: WakuNode, rateLimit: RateLimitSetting = DefaultGlobalNonRelayRateLimit
): Future[Result[void, string]] {.async.} =
  info "mounting legacy light push"

  if node.wakuRelay.isNil():
    return err(MountWithoutRelayError)

  info "mounting legacy lightpush with relay"
  let pushHandler =
    legacy_lightpush_protocol.getRelayServerPushHandler(node.wakuRelay, node.peerId())

  node.wakuLegacyLightPush = WakuLegacyLightPush.new(
    node.peerManager,
    node.rng,
    pushHandler,
    Opt.some(rateLimit),
    node.wakuRelay.maxEncodedMessageSize,
  )

  if node.started:
    # Node has started already. Let's start lightpush too.
    await node.wakuLegacyLightPush.start()

  node.switch.mount(node.wakuLegacyLightPush, protocolMatcher(WakuLegacyLightPushCodec))

  debug "legacy lightpush mounted successfully"
  return ok()

proc mountLegacyLightPushClient*(node: WakuNode) =
  info "mounting legacy light push client"

  if node.wakuLegacyLightpushClient.isNil():
    node.wakuLegacyLightpushClient =
      WakuLegacyLightPushClient.new(node.peerManager, node.rng)

proc internalLegacyLightpushPublish(
    node: WakuNode, pubsubTopic: PubsubTopic, message: WakuMessage, peer: RemotePeerInfo
): Future[legacy_lightpush_protocol.WakuLightPushResult[string]] {.async, gcsafe.} =
  ## Dispatches to the legacy lightpush client if mounted, otherwise to the
  ## self-hosted server. Callers guarantee at least one is mounted.
  let msgHash = pubsubTopic.computeMessageHash(message).to0xHex()
  if not node.wakuLegacyLightpushClient.isNil():
    debug "Publishing message with legacy lightpush",
      pubsubTopic = pubsubTopic,
      contentTopic = message.contentTopic,
      target_peer_id = peer.peerId,
      msg_hash = msgHash
    return await node.wakuLegacyLightpushClient.publish(pubsubTopic, message, peer)

  debug "Publishing message with self hosted legacy lightpush",
    pubsubTopic = pubsubTopic,
    contentTopic = message.contentTopic,
    target_peer_id = peer.peerId,
    msg_hash = msgHash
  return await node.wakuLegacyLightPush.handleSelfLightPushRequest(pubsubTopic, message)

proc resolveLegacyPubsubTopic(
    node: WakuNode, pubsubTopic: Opt[PubsubTopic], contentTopic: ContentTopic
): Result[PubsubTopic, string] =
  ## Returns the explicit pubsub topic, else derives it from `contentTopic`
  ## via autosharding. The legacy wire format requires a pubsub topic and the
  ## server never derives it, so the client must resolve it here.
  if pubsubTopic.isSome():
    return ok(pubsubTopic.get())
  if node.wakuAutoSharding.isNone():
    return err("Pubsub topic must be specified when static sharding is enabled")
  let parsedTopic = NsContentTopic.parse(contentTopic).valueOr:
    return err("Invalid content-topic: " & $error)
  let shard = node.wakuAutoSharding.get().getShard(parsedTopic).valueOr:
      return err("Autosharding error: " & error)
  return ok($shard)

proc legacyLightpushPublish*(
    node: WakuNode,
    pubsubTopic: Opt[PubsubTopic],
    message: WakuMessage,
    peer: RemotePeerInfo,
): Future[legacy_lightpush_protocol.WakuLightPushResult[string]] {.async, gcsafe.} =
  ## Pushes a `WakuMessage` to a node which relays it further on PubSub topic.
  ## Returns whether relaying was successful or not.
  ## `WakuMessage` should contain a `contentTopic` field for light node
  ## functionality.
  if node.wakuLegacyLightpushClient.isNil() and node.wakuLegacyLightPush.isNil():
    debug "Failed to publish message as legacy lightpush not available"
    return err("Waku lightpush not available")

  # toRLNSignal hashes the timestamp into the proof, so fix it before proof gen;
  # the downstream ensureTimestampSet then becomes a no-op.
  let message = ensureTimestampSet(message)

  let msgWithProof = (await attachProof(node.rlnPlugin, message)).valueOr:
    return err("failed to attach RLN proof: " & $error)

  try:
    let pubsubForPublish = resolveLegacyPubsubTopic(
      node, pubsubTopic, message.contentTopic
    ).valueOr:
      return err(error)

    let publishResult =
      await internalLegacyLightpushPublish(node, pubsubForPublish, msgWithProof, peer)

    # Legacy has no status codes, so string-match the RLN error to detect a
    # rejected proof. Ask the backend to refresh what proofs are built against
    # and hand the error back: retrying is the caller's decision, the same way
    # the non-legacy path behaves. A backend without a refresh hook gets the
    # error back unchanged.
    if publishResult.isOk() or not publishResult.error.contains(RlnValidatorErrorMsg):
      return publishResult
    if not node.rlnPlugin.notifyProofRejected():
      return publishResult

    debug "legacy lightpush send rejected as RLN-invalid; RLN proof refresh scheduled"
    return err(RlnProofRefreshScheduledMsg & ": " & publishResult.error)
  except CatchableError:
    return err(getCurrentExceptionMsg())

# TODO: Move to application module (e.g., logosdeliverynode.nim)
proc legacyLightpushPublish*(
    node: WakuNode, pubsubTopic: Opt[PubsubTopic], message: WakuMessage
): Future[legacy_lightpush_protocol.WakuLightPushResult[string]] {.
    async, gcsafe, deprecated: "Use 'node.legacyLightpushPublish()' instead"
.} =
  if node.wakuLegacyLightpushClient.isNil() and node.wakuLegacyLightPush.isNil():
    debug "Failed to publish message as legacy lightpush not available"
    return err("waku legacy lightpush not available")

  var peerOpt: Opt[RemotePeerInfo] = Opt.none(RemotePeerInfo)
  if not node.wakuLegacyLightpushClient.isNil():
    peerOpt = node.peerManager.selectPeer(WakuLegacyLightPushCodec)
    if peerOpt.isNone():
      let msg = "no suitable remote peers"
      debug "Failed to publish message", err = msg
      return err(msg)
  elif not node.wakuLegacyLightPush.isNil():
    peerOpt = Opt.some(RemotePeerInfo.init($node.switch.peerInfo.peerId))

  return await node.legacyLightpushPublish(pubsubTopic, message, peer = peerOpt.get())

proc mountLightPush*(
    node: WakuNode, rateLimit: RateLimitSetting = DefaultGlobalNonRelayRateLimit
): Future[Result[void, string]] {.async.} =
  info "mounting light push"

  if node.wakuRelay.isNil():
    return err(MountWithoutRelayError)

  info "mounting lightpush with relay"
  let pushHandler =
    lightpush_protocol.getRelayServerPushHandler(node.wakuRelay, node.peerId())

  node.wakuLightPush = WakuLightPush.new(
    node.peerManager,
    node.rng,
    pushHandler,
    node.wakuAutoSharding,
    Opt.some(rateLimit),
    node.wakuRelay.maxEncodedMessageSize,
  )

  if node.started:
    # Node has started already. Let's start lightpush too.
    await node.wakuLightPush.start()

  node.switch.mount(node.wakuLightPush, protocolMatcher(WakuLightPushCodec))

  debug "lightpush mounted successfully"
  return ok()

proc mountLightPushClient*(node: WakuNode) =
  info "mounting light push client"

  if node.wakuLightpushClient.isNil():
    node.wakuLightpushClient = WakuLightPushClient.new(node.peerManager, node.rng)

proc lightpushPublishHandler(
    node: WakuNode,
    pubsubTopic: PubsubTopic,
    message: WakuMessage,
    peer: RemotePeerInfo | PeerInfo,
    mixify: bool = false,
    timeout: Opt[Duration] = Opt.none(Duration),
): Future[lightpush_protocol.WakuLightPushResult] {.async.} =
  let msgHash = pubsubTopic.computeMessageHash(message).to0xHex()
  # The client is always mounted alongside the service, and it cannot dial
  # this node's own peer id.
  let toSelf =
    not node.wakuLightPush.isNil() and peer.peerId == node.peerId() and not mixify
  if not node.wakuLightpushClient.isNil() and not toSelf:
    debug "Publishing message with lightpush",
      pubsubTopic = pubsubTopic,
      contentTopic = message.contentTopic,
      target_peer_id = peer.peerId,
      msg_hash = msgHash,
      mixify = mixify
    if mixify:
      when defined(libp2p_mix_experimental_exit_is_dest):
        let replyTimeout = timeout.get(MixReplyTimeout)
        if replyTimeout <= ZeroDuration:
          debug "Mix lightpush timed out before connecting", pubsubTopic = pubsubTopic
          return lighpushErrorResult(
            LightPushErrorCode.SERVICE_NOT_AVAILABLE,
            "Lightpush over mix timed out before connecting",
            PublishLocalErrorCode.DialFailure,
          )
        #TODO: How to handle multiple addresses?
        # Pass `InfiniteDuration` to the mix connection so `publishOverMix` owns
        # the single deadline without racing `MixEntryConnection`'s internal timer.
        let conn = node.wakuMix.toConnection(
          MixDestination.exitNode(peer.peerId),
          WakuLightPushCodec,
          MixParameters(
            expectReply: Opt.some(true),
            numSurbs: Opt.some(MixLightpushSurbs),
            replyTimeout: Opt.some(InfiniteDuration),
          ),
            # indicating we only want a single path to be used for reply hence numSurbs = 1
        ).valueOr:
          debug "Could not create mix connection"
          return lighpushErrorResult(
            LightPushErrorCode.SERVICE_NOT_AVAILABLE,
            "Waku lightpush with mix not available",
            PublishLocalErrorCode.MixConnectionFailed,
          )

        return await node.publishOverMix(
          conn, pubsubTopic, message, replyTimeout = replyTimeout
        )
      else:
        # Fail the build here, not every mixed send at runtime
        {.error: "mix sends need -d:libp2p_mix_experimental_exit_is_dest".}
    else:
      return await node.wakuLightpushClient.publish(
        Opt.some(pubsubTopic), message, peer, timeout = timeout
      )

  if not node.wakuLightPush.isNil():
    if mixify:
      debug "Mixify is not supported with self hosted lightpush"
      return lighpushErrorResult(
        LightPushErrorCode.SERVICE_NOT_AVAILABLE,
        "Waku lightpush with mix not available",
        PublishLocalErrorCode.MixUnsupportedForSelf,
      )
    debug "Publishing message with self hosted lightpush",
      pubsubTopic = pubsubTopic,
      contentTopic = message.contentTopic,
      target_peer_id = peer.peerId,
      msg_hash = msgHash
    return await node.wakuLightPush.handleSelfLightPushRequest(
      Opt.some(pubsubTopic), message
    )

proc lightpushPublish*(
    node: WakuNode,
    pubsubTopic: Opt[PubsubTopic],
    message: WakuMessage,
    peerOpt: Opt[RemotePeerInfo] = Opt.none(RemotePeerInfo),
    mixify: bool = false,
    timeout: Opt[Duration] = Opt.none(Duration),
): Future[lightpush_protocol.WakuLightPushResult] {.async.} =
  ## Publishes `message` via lightpush. `timeout`, when set, bounds remote
  ## lightpush (dial + RPC) or mix publishing (first-hop dial, routing, and reply
  ## wait); it does not apply to self-hosted local relay publishing or local RLN
  ## proof attachment.
  if node.wakuLightpushClient.isNil() and node.wakuLightPush.isNil():
    debug "Failed to publish message as lightpush not available"
    return lighpushErrorResult(
      LightPushErrorCode.SERVICE_NOT_AVAILABLE, "Waku lightpush not available",
      PublishLocalErrorCode.LightpushUnavailable,
    )
  if mixify and node.wakuMix.isNil():
    debug "Failed to publish message using mix as mix protocol is not mounted"
    return lighpushErrorResult(
      LightPushErrorCode.SERVICE_NOT_AVAILABLE, "Waku lightpush with mix not available",
      PublishLocalErrorCode.MixUnavailable,
    )
  let toPeer: RemotePeerInfo = peerOpt.valueOr:
    if not node.wakuLightPush.isNil():
      RemotePeerInfo.init(node.peerId())
    else:
      node.peerManager.selectPeer(WakuLightPushCodec).valueOr:
        let msg = "no suitable remote peers"
        debug "Failed to publish message", msg = msg
        return lighpushErrorResult(
          LightPushErrorCode.NO_PEERS_TO_RELAY, msg, PublishLocalErrorCode.NoServicePeer
        )

  let pubsubForPublish = pubsubTopic.valueOr:
    if node.wakuAutoSharding.isNone():
      let msg = "Pubsub topic must be specified when static sharding is enabled"
      debug "Lightpush publish error", error = msg
      return lighpushErrorResult(
        LightPushErrorCode.INVALID_MESSAGE, msg,
        PublishLocalErrorCode.MissingPubsubTopic,
      )

    let parsedTopic = NsContentTopic.parse(message.contentTopic).valueOr:
      let msg = "Invalid content-topic:" & $error
      debug "Lightpush request handling error", error = msg
      return lighpushErrorResult(
        LightPushErrorCode.INVALID_MESSAGE, msg,
        PublishLocalErrorCode.InvalidContentTopic,
      )

    node.wakuAutoSharding.get().getShard(parsedTopic).valueOr:
      let msg = "Autosharding error: " & error
      debug "Lightpush publish error", error = msg
      return lighpushErrorResult(
        LightPushErrorCode.INTERNAL_SERVER_ERROR, msg,
        PublishLocalErrorCode.ShardResolutionFailed,
      )

  # toRLNSignal hashes the timestamp into the proof, so fix it before proof gen;
  # the downstream ensureTimestampSet then becomes a no-op.
  let message = ensureTimestampSet(message)

  if mixify:
    # A backend that cannot declare its proof size is a node defect.
    let sizedMessage = node.rlnPlugin.messageForSizeCheck(message).valueOr:
      return lighpushErrorResult(
        LightPushErrorCode.INTERNAL_SERVER_ERROR,
        "failed to determine RLN proof size: " & $error,
        PublishLocalErrorCode.RlnProofSizeUnavailable,
      )
    let (size, limit) = mixLightpushSize(pubsubForPublish, sizedMessage)
    if size > limit:
      return lighpushErrorResult(
        LightPushErrorCode.INVALID_MESSAGE,
        "message too large for mix: the request has: " & $size & " bytes, the limit is: " &
          $limit & " bytes",
        PublishLocalErrorCode.MixRequestTooLarge,
      )

  # Keep the proof attachment status mapping while distinguishing the backend
  # failures for local callers.
  let msgWithProof = (await attachProof(node.rlnPlugin, message)).valueOr:
    let desc = "failed to attach RLN proof: " & $error
    let (statusCode, localErrorCode) =
      case error.kind
      of RlnErrorKind.Permanent:
        (
          LightPushErrorCode.INVALID_MESSAGE,
          PublishLocalErrorCode.RlnProofAttachmentRejected,
        )
      of RlnErrorKind.NotReady:
        (LightPushErrorCode.OUT_OF_RLN_PROOF, PublishLocalErrorCode.RlnProofNotReady)
      of RlnErrorKind.BudgetExhausted:
        (
          LightPushErrorCode.OUT_OF_RLN_PROOF,
          PublishLocalErrorCode.RlnProofBudgetExhausted,
        )
      of RlnErrorKind.Transient:
        (
          LightPushErrorCode.OUT_OF_RLN_PROOF,
          PublishLocalErrorCode.RlnProofAttachmentFailed,
        )
    return lighpushErrorResult(statusCode, desc, localErrorCode)

  let firstResult = await lightpushPublishHandler(
    node, pubsubForPublish, msgWithProof, toPeer, mixify, timeout = timeout
  )

  if firstResult.isOk() or not firstResult.error.localErrorCode.isRlnRejection():
    return firstResult

  # Preserve the rejection if the backend has no refresh hook.
  if not node.rlnPlugin.notifyProofRejected():
    return firstResult
  debug "lightpush send rejected as RLN-invalid; RLN proof refresh scheduled",
    statusCode = $firstResult.error.code
  return lighpushErrorResult(
    LightPushErrorCode.OUT_OF_RLN_PROOF,
    RlnProofRefreshScheduledMsg & ": " &
      firstResult.error.desc.get($firstResult.error.code),
    PublishLocalErrorCode.RlnRefreshScheduled,
  )
