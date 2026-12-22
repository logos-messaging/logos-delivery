## Waku layer API — message publish primitives used by the messaging send
## pipeline.
##
## Unlike `relay.nim`/`lightpush.nim`, these preserve the rich
## `WakuLightPushResult` (status code + description) that the send processors
## branch on for their retry decisions, and expose relay/lightpush availability
## so the messaging layer never inspects `waku.node` directly.
{.push raises: [].}

import std/[sets, tables]
import results, chronos, libp2p/crypto/rng, libp2p/peerid, libp2p_mix/pool

import logos_delivery/waku/waku
import
  logos_delivery/waku/[
    waku_core,
    node/health_monitor/mix_readiness,
    node/waku_node,
    rln/rln_api,
    rln/rln_plugin,
    node/waku_node/lightpush,
    node/peer_manager,
    waku_lightpush/common,
    waku_lightpush/rpc,
    waku_lightpush/callbacks,
  ]

# WakuLightPushResult, PushMessageHandler, LightPushErrorCode (common) plus the
# LightPushStatusCode `$`/`==` the send processors branch on (rpc).
export common, rpc

proc hasRelay*(self: Waku): bool =
  ## True if relay (gossipsub publishing) is mounted.
  return not self.node.wakuRelay.isNil()

proc hasLightpush*(self: Waku): bool =
  ## True if a lightpush client is mounted.
  return not self.node.wakuLightpushClient.isNil()

proc relayPushHandler*(self: Waku): PushMessageHandler =
  ## Builds the relay publish handler used by the send pipeline. Caller
  ## ensures relay is mounted. The handler validates and republishes; the
  ## proof is attached by the messaging layer via `attachRlnProof`.
  return getRelayPushHandler(self.node.wakuRelay)

proc rlnEpochQuota*(
    self: Waku, timestamp: uint64
): Future[Result[EpochQuota, RlnError]] {.async.} =
  ## The mounted RLN backend's budget snapshot for the epoch derived from
  ## `timestamp` (Unix seconds). An error without a backend that keeps one.
  return await epochQuota(self.node.rlnPlugin, timestamp)

proc rlnEpochSizeSec*(self: Waku): Opt[uint64] =
  ## The epoch length of the mounted RLN backend, when it states one.
  let plugin = self.node.rlnPlugin.valueOr:
    return Opt.none(uint64)
  return plugin.epochSizeSec

proc rateLimitStatus*(self: Waku): RateLimitStatus =
  ## Whether the mounted rate-limit backend can serve sends, `Ready` without one.
  return self.node.rlnPlugin.rateLimitStatus()

proc attachRlnProof*(
    self: Waku, message: WakuMessage
): Future[Result[WakuMessage, RlnError]] {.async.} =
  ## Returns `message` carrying an RLN proof. A message that already has one is
  ## returned untouched, so retrying a task neither redraws a nonce nor changes
  ## the bytes. Without RLN mounted the message passes through unproven. The
  ## error's kind tells the caller whether a retry can succeed.
  return await attachProof(self.node.rlnPlugin, message)

func needsRlnProof*(self: Waku, message: WakuMessage): bool =
  ## True when `attachRlnProof` makes a proof for `message` and reserves an RLN
  ## message id.
  return self.node.rlnPlugin.needsProof(message)

proc messageForSizeCheck*(
    self: Waku, message: WakuMessage
): Result[WakuMessage, RlnError] =
  return self.node.rlnPlugin.messageForSizeCheck(message)

proc onRlnProofRejected*(self: Waku): bool =
  ## Tells the mounted RLN backend its proof was rejected. True when the
  ## backend will refresh what proofs are built against; see
  ## `notifyProofRejected`.
  return self.node.rlnPlugin.notifyProofRejected()

proc selectLightpushPeer*(
    self: Waku,
    shard: PubsubTopic,
    exclude: HashSet[PeerId] = default(HashSet[PeerId]),
    deprioritize: HashSet[PeerId] = default(HashSet[PeerId]),
): Opt[RemotePeerInfo] =
  ## Selects a lightpush service peer for `shard` outside `exclude`, keeping
  ## peers in `deprioritize` as a fallback.
  return self.node.peerManager.selectPeer(
    WakuLightPushCodec, Opt.some(shard), exclude, deprioritize
  )

proc lightpushPeerAvailable*(
    self: Waku, shard: PubsubTopic, exclude: HashSet[PeerId] = default(HashSet[PeerId])
): bool =
  ## True if a lightpush service peer is available for `shard` outside `exclude`.
  return self.selectLightpushPeer(shard, exclude).isSome()

proc selectMixLightpushPeer*(self: Waku, shard: PubsubTopic): Opt[RemotePeerInfo] =
  ## Selects a lightpush service peer for `shard` that mix can route to. With
  ## `exit_is_dest` the server is the last node of the sphinx path, so the mix
  ## pool must hold a `MixPubInfo` for it. The selection reads the service slot
  ## first, then draws one usable pool member uniformly. It reads the pool of the
  ## mix protocol, so it accepts the same hop addresses as the paths do.
  if self.node.wakuMix.isNil() or self.node.wakuMix.nodePool.isNil():
    return Opt.none(RemotePeerInfo)
  let peerStore = self.node.peerManager.switch.peerStore
  let pool = self.node.wakuMix.nodePool

  let slotted = self.node.peerManager.serviceSlots.getOrDefault(WakuLightPushCodec)
  if not slotted.isNil() and pool.get(slotted.peerId).isSome():
    return Opt.some(peerStore.getPeer(slotted.peerId))

  let shardInfo = RelayShard.parse(shard).valueOr:
    return Opt.none(RemotePeerInfo)

  var exits: seq[PeerId]
  for peerId in pool.peerIds():
    if not peerStore[ProtoBook][peerId].contains(WakuLightPushCodec):
      continue
    if not peerStore.hasShard(peerId, shardInfo.clusterId, shardInfo.shardId):
      continue
    if pool.get(peerId).isSome():
      exits.add(peerId)

  # The exit choice must not be predictable, so draw it from the node's CSPRNG,
  # as the mix delay strategy and the mix library's hop selection do. `pickOne`
  # is rejection-sampled and uniform.
  let exit = self.rng.pickOne(exits).valueOr:
    return Opt.none(RemotePeerInfo)
  return Opt.some(peerStore.getPeer(exit))

proc mixReady*(self: Waku): bool =
  ## True when mix can carry a message of this node now, given an exit for it.
  ## `mixLightpushPublishToAny` selects the exit and reports SERVICE_NOT_AVAILABLE
  ## when it finds none.
  return self.node.mixUnusable() == MixUnusable.None

proc mixLightpushSize*(
    self: Waku, shard: PubsubTopic, message: WakuMessage
): tuple[size, limit: int] =
  ## The bytes of a lightpush request over mix for `message`, and the limit of
  ## one mix message.
  return lightpush.mixLightpushSize(shard, message)

func maxMessageSizeBytes*(self: Waku): uint64 =
  ## Configured maximum encoded WakuMessage size in bytes, or 0 if uninitialized.
  if self.isNil() or self.conf.isNil():
    return 0'u64
  return self.conf.maxMessageSizeBytes

proc resolvePubsubTopic*(
    self: Waku, contentTopic: ContentTopic
): Result[PubsubTopic, string] =
  ## Maps `contentTopic` to its pubsub topic using the node's sharding config.
  if self.isNil() or self.node.isNil():
    return err("Waku node is not initialized")
  let shard = ?self.node.deduceRelayShard(contentTopic, Opt.none(PubsubTopic))
  return ok(shard.toPubsubTopic())

proc mixLightpushMaxPayloadSize*(
    self: Waku, shard: PubsubTopic, baseMessage: WakuMessage
): Result[int, string] =
  ## Largest payload for `baseMessage` that fits in one mix lightpush request.
  ## `baseMessage` must already have its timestamp and its proof.
  return lightpush.mixLightpushMaxPayloadSize(shard, baseMessage)

proc lightpushPublishToPeer*(
    self: Waku,
    shard: PubsubTopic,
    message: WakuMessage,
    peer: RemotePeerInfo,
    mixify: bool = false,
    timeout: Opt[Duration] = Opt.none(Duration),
): Future[WakuLightPushResult] {.async: (raises: [CancelledError]).} =
  ## Publishes `message` on `shard` to `peer` through the node's lightpush flow.
  ## With RLN mounted the flow proves `message` only if it carries no proof, so
  ## an already-proven task reuses its nonce.
  ## When set, `timeout` bounds the remote dial and RPC wait (or mix reply wait).
  try:
    return await self.node.lightpushPublish(
      Opt.some(shard), message, Opt.some(peer), mixify, timeout
    )
  except CancelledError as exc:
    # The send service cancels this attempt when it stops.
    # It also cancels a mix attempt when the message comes back from the network.
    # Raise the cancel again, so that no caller counts a failed attempt.
    raise exc
  except CatchableError as e:
    return lightpushResultInternalError(e.msg, PublishLocalErrorCode.OtherError)

proc mixLightpushPublishToAny*(
    self: Waku, shard: PubsubTopic, message: WakuMessage
): Future[WakuLightPushResult] {.async: (raises: [CancelledError]).} =
  ## Selects a mix-capable lightpush exit peer for `shard` and publishes
  ## `message` over mix via `lightpushPublishToPeer`. Returns
  ## `SERVICE_NOT_AVAILABLE` when no mix exit is available.
  let peer = self.selectMixLightpushPeer(shard).valueOr:
    return lightpushResultServiceUnavailable(
      "no mix-capable lightpush peer available for shard",
      PublishLocalErrorCode.NoMixServicePeer,
    )
  return await self.lightpushPublishToPeer(shard, message, peer, mixify = true)
