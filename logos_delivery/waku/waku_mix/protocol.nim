{.push raises: [].}

import std/[sequtils, sets, strutils]
import chronicles, chronos, results, metrics

import
  libp2p/crypto/curve25519,
  libp2p/crypto/crypto,
  libp2p_mix,
  libp2p_mix/mix_node,
  libp2p_mix/mix_protocol,
  libp2p_mix/mix_metrics,
  libp2p_mix/multiaddr as mix_multiaddr,
  libp2p_mix/delay_strategy,
  libp2p_mix/spam_protection,
  libp2p_mix/serialization,
  libp2p_mix/tag_manager,
  libp2p_mix/cover_traffic,
  libp2p/[multiaddress, peerid, peeraddrpolicy, stream/lpstream, wire],
  eth/common/keys
from libp2p/protocols/service_discovery/types import Default_E
from mix_rln_spam_protection/constants import DefaultRateBase, EpochDurationSeconds

import
  logos_delivery/waku/node/peer_manager,
  logos_delivery/waku/waku_core,
  logos_delivery/waku/waku_enr,
  logos_delivery/waku/node/peer_manager/waku_peer_store

export CoverConf, DefaultCoverRateFraction, nodePool

logScope:
  topics = "waku mix"

const MinMixPoolSize* = 4
  ## The smallest pool that mix can build a path from. `PathLength` is 3, and
  ## with `exit_is_dest` the exit node is a pool member and not one of the hops.

const MixAllowAllAddressesHint* =
  "A private, a loopback or a circuit relay address needs --mix-allow-all-addresses"

const DirectPublicHopAddressPolicy = proc(
    maddr: MultiAddress
): bool {.gcsafe, raises: [].} =
  ## Accepts a hop address that each node of the public network can dial
  ## directly. `publicHopAddressPolicy` also accepts a circuit relay route, and
  ## a node dials that only as a circuit relay client.
  publicHopAddressPolicy(maddr) and not isCircuitRelayMA(maddr)

const
  ReplacedRecordLifetime = Default_E * 2
    ## How long discovery may still return a replaced mix record (spec: D):
    ## twice libp2p service discovery's advert expiry, because a registrar serves
    ## an expired advert until its next prune, and prunes once per expiry.
  GraceWindow = chronos.minutes(105)
    ## Grace window (spec: G). It exceeds U + D + 2 * max_transit (92 minutes
    ## with the spec's U and max_transit) and leaves the destination 13 minutes
    ## to respond, as the spec's recommended values do.
  KeyRotationTiming = KeyRotationConfig
    .init(graceWindow = GraceWindow, replacedRecordLifetime = ReplacedRecordLifetime)
    .expect("valid mix key rotation timing")
    ## The spec's recommended timing with `ReplacedRecordLifetime` and
    ## `GraceWindow`. A timing that breaks the spec's constraints fails the build.
    ## See: https://lip.logos.co/anoncomms/raw/mix-key-rotation.html#8-parameters

type
  WakuMix* = ref object of MixProtocol
    peerManager*: PeerManager
    clusterId: uint16
    expectedPacketSize: int
      ## `PacketSize` plus the proof length required by the local Mix protocol.
    ring: Opt[MixKeyRing]
    hopMissing: bool
      ## `true` when the last hop derivation found no address the encoder accepts.
      ## The hop that mix still holds is then a leftover, unusable even if it
      ## encodes.
    hopAddressPolicy: PeerAddressPolicy
    excludedLogged: bool
      ## `true` once a log line reported the mix nodes that `countExcluded` counts.
    configuredMixPeers: HashSet[PeerId]
      ## Fixed-key mix peers added from `--mixnode`, the network preset, or `waku_mix_add_peer`.
      ## Retained here so the `MixPubKeyBook` handler can restore the `"mix"` protection tag
      ## if a configured peer loses its mix key temporarily and later rejoins with a valid key,
      ## while keeping unconfigured peers learned only from discovery unprotected.

  WakuMixResult*[T] = Result[T, string]

  MixNodePubInfo* = object
    multiAddr*: string
    pubKey*: Curve25519Key

method handleMixMessages*(
    mix: WakuMix,
    fromPeerId: PeerId,
    receivedBytes: sink seq[byte],
    metadataBytes: sink seq[byte],
) {.async: (raises: [LPStreamError, CancelledError]).} =
  ## Packet hook called by `MixProtocol` after it reads a complete frame.
  ## Drop a short frame before proof extraction. The receive loop can
  ## continue because the frame is already read. Pass an empty frame to
  ## the base hook so it keeps its `NO_DATA` handling.
  if receivedBytes.len > 0 and receivedBytes.len < mix.expectedPacketSize:
    trace "Short Mix packet",
      peerId = fromPeerId,
      received_bytes = receivedBytes.len,
      expected_bytes = mix.expectedPacketSize
    mix_messages_error.inc(labelValues = ["Intermediate/Exit", "WRONG_PACKET_SIZE"])
    return
  await procCall handleMixMessages(
    MixProtocol(mix), fromPeerId, receivedBytes, metadataBytes
  )

const RoutableMixTransport = mapOr(
  TCP_IP4,
  QUIC_V1_IP4,
  mapAnd(DNS4, mapEq("tcp")),
  mapAnd(mapAnd(DNS4, mapEq("udp")), mapEq("quic-v1")),
)
  ## What `parseMixNode` accepts: the transports `MixNodePool.get` routes, and
  ## a `dns4` name for one of them. `parseMixNode` matches the base transport, as
  ## the pool does, so a circuit relay over one of them passes.

proc parseMixNode*(entry: string): Result[MixNodePubInfo, string] =
  ## Parses a `multiaddr:mixPublicKey` entry from `--mixnode` or a preset. It
  ## accepts a `dns4` name, which the node resolves after the mount, and refuses
  ## an address on a transport that the pool cannot route.
  # Split on the last colon: an address can hold colons (IPv6), a key cannot.
  let parts = entry.rsplit(':', maxsplit = 1)
  if parts.len != 2:
    return err("expected `multiaddr:mixPublicKey`, got: " & entry)

  discard MultiAddress.init(parts[0]).valueOr:
    return err("invalid multiaddress in mix node entry: " & parts[0])

  # `ncrutils.fromHex` ignores trailing junk, so check the exact shape first: a
  # mix key is 2*Curve25519KeySize hex characters.
  if parts[1].len != Curve25519KeySize * 2 or not parts[1].allCharsInSet(HexDigits):
    return err(
      "a mix public key is " & $(Curve25519KeySize * 2) & " hex characters, got: " &
        parts[1]
    )

  # `processBootNodes` needs a /p2p/<peer id>, so refuse an entry without one at
  # config. The message carries the parser's own reason.
  let pInfo = parsePeerInfo(parts[0]).valueOr:
    return err(
      "the peer address parser refused the mix node entry (" & error & "): " & parts[0]
    )

  # Require a transport the pool routes once the name is resolved; the peer
  # info parser also takes WebSocket, IPv6, dns6, dns and dnsaddr. Match the base
  # transport, as the pool does, so a relayed entry counts by the relay's address.
  let base = mix_multiaddr.getBaseTransport(pInfo.addrs[0]).valueOr:
    return err("mix cannot read the transport of the mix node entry: " & parts[0])
  if not RoutableMixTransport.match(base):
    return err(
      "mix routes IPv4 TCP or QUIC-v1 only, directly or through a circuit relay (a dns4 name is resolved after the mount), got: " &
        parts[0]
    )

  return ok(
    MixNodePubInfo(
      multiAddr: parts[0], pubKey: intoCurve25519Key(ncrutils.fromHex(parts[1]))
    )
  )

proc poolSize*(mix: WakuMix): int =
  ## The number of pool members a path can use. `nodePool.get` needs an IPv4 TCP
  ## or QUIC-v1 address that the hop address policy accepts and a secp256k1 key;
  ## `MixNodePool.len` checks neither.
  ## Walks the pool; `mixReady` calls it once per send attempt.
  var routable = 0
  for peerId in mix.nodePool.peerIds():
    if mix.nodePool.get(peerId).isSome():
      routable.inc()
  return routable

proc countExcluded*(mix: WakuMix): int =
  ## The number of mix nodes in the peer store that no path can use.
  return mix.nodePool.peerIds().countIt(mix.nodePool.get(it).isNone())

proc updatePoolSize*(mix: WakuMix, size: int) =
  ## Sets `mix_pool_size`; this is its only writer. The mount, `addBootNodes`
  ## and each health pass publish the count they just read: routability can
  ## change when no peer-store handler fires, as when an `AddressBook` entry's
  ## TTL runs out.
  ## Also logs mix nodes that no path can use, one time for each mount.
  mix_pool_size.set(size)
  if mix.excludedLogged:
    return
  let excluded = mix.countExcluded()
  if excluded == 0:
    return
  mix.excludedLogged = true
  info "Mix knows mix nodes that it cannot use. " & MixAllowAllAddressesHint,
    excluded = excluded

proc selectHopAddress(
    mix: WakuMix, node: MixPubInfo, addrs: seq[MultiAddress]
): Opt[MultiAddress] =
  ## The address of `node` that a path can use, from `addrs` or its last dialed one.
  ## The check has its own peer store, because `nodePool.add` writes to the store.
  let store = PeerStore.new(nil)
  store[AddressBook][node.peerId] = addrs
  store[LastSeenOutboundBook][node.peerId] =
    mix.switch.peerStore[LastSeenOutboundBook][node.peerId]
  let pool = MixNodePool.new(store, mix.hopAddressPolicy)
  pool.add(node)
  let hop = pool.get(node.peerId).valueOr:
    return Opt.none(MultiAddress)
  return Opt.some(hop.multiAddr)

const MixProtectionTag = "mix"

proc addPeer*(mix: WakuMix, node: MixPubInfo): Result[void, string] =
  ## Adds a mix node to the pool and to the peer manager.
  ## Stores nothing when no path can use the node.
  ## Refuses this node's own peer ID.
  if node.peerId == mix.switch.peerInfo.peerId:
    # Mix could draw this node as a hop or an exit and route a packet to itself.
    return err("Mix peer is this node")
  var addrs = @[node.multiAddr]
  if mix.selectHopAddress(node, addrs).isNone():
    # A path can still use a stored address, so the write keeps it.
    let stored = mix.switch.peerStore[AddressBook][node.peerId]
    let usable = mix.selectHopAddress(node, stored).valueOr:
      return err("Mix has no usable address for this peer. " & MixAllowAllAddressesHint)
    addrs.add(usable)

  mix.nodePool.add(node)
  let peer = RemotePeerInfo.init(
    node.peerId,
    addrs,
    publicKey = crypto.PublicKey(scheme: PKScheme.Secp256k1, skkey: node.libp2pPubKey),
    mixPubKey = Opt.some(node.mixPubKey),
  )
  mix.peerManager.addPeer(peer)
  if mix.ring.isNone() and node.mixPubKey != default(Curve25519Key):
    # With key rotation, the pool stops using this key after one rotation interval.
    # Only fixed-key mix nodes get protection from peer store pruning.
    mix.configuredMixPeers.incl(node.peerId)
    mix.peerManager.protect(node.peerId, MixProtectionTag)
  return ok()

proc processBootNodes(
    bootnodes: seq[MixNodePubInfo], peermgr: PeerManager, mix: WakuMix
) =
  var count = 0
  var added: seq[tuple[peerId: PeerId, multiAddr: string]]
  for node in bootnodes:
    let pInfo = parsePeerInfo(node.multiAddr).valueOr:
      error "Failed to get peer id from multiaddress: ",
        error = error, multiAddr = $node.multiAddr
      continue
    let peerId = pInfo.peerId

    # A fleet node finds itself in its own preset. Skip that entry, or mix could
    # draw this node as a hop or an exit and route a packet to itself.
    if peerId == peermgr.switch.peerInfo.peerId:
      debug "Skipping a mix bootstrap node that is this node itself", peerId = peerId
      continue

    var peerPubKey: crypto.PublicKey
    if not peerId.extractPublicKey(peerPubKey):
      warn "Failed to extract public key from peerId, skipping node", peerId = peerId
      continue

    if peerPubKey.scheme != PKScheme.Secp256k1:
      warn "Peer public key is not Secp256k1, skipping node",
        peerId = peerId, scheme = peerPubKey.scheme
      continue

    # The wire address, without the `/p2p/<id>` part. Mix compares pool
    # addresses with its transport patterns, and the suffix stops the match.
    let multiAddr = pInfo.addrs[0]

    # The pool entry comes first: `nodePool.add` writes `Infinite` confidence,
    # and libp2p does not lower a confidence that it holds.
    let mixPubInfo = MixPubInfo.init(peerId, multiAddr, node.pubKey, peerPubKey.skkey)
    mix.nodePool.add(mixPubInfo)
    count.inc()
    added.add((peerId, node.multiAddr))

    peermgr.addPeer(
      RemotePeerInfo.init(
        peerId, @[multiAddr], publicKey = peerPubKey, mixPubKey = Opt.some(node.pubKey)
      )
    )
    if mix.ring.isNone() and node.pubKey != default(Curve25519Key):
      mix.configuredMixPeers.incl(peerId)
      peermgr.protect(peerId, MixProtectionTag)
  # One mix node can have many entries, and one usable address is enough. So
  # check each mix node only now, with all its addresses in the pool.
  let unroutable =
    added.filterIt(mix.nodePool.get(it.peerId).isNone()).mapIt(it.multiAddr)
  if unroutable.len > 0:
    warn "Mix paths do not use configured mix nodes that have no usable address. " &
      MixAllowAllAddressesHint,
      unroutable = unroutable.len, examples = unroutable[0 ..< min(unroutable.len, 3)]
  # `count` is the accepted entries; the addresses of one peer make one member.
  let routable = mix.poolSize()
  info "Using mix bootstrap nodes", entries = count, poolSize = routable

proc addBootNodes*(mix: WakuMix, bootnodes: seq[MixNodePubInfo]) =
  ## Adds bootstrap nodes resolved after the mount, and publishes the pool size.
  processBootNodes(bootnodes, mix.peerManager, mix)
  mix.updatePoolSize(mix.poolSize())

proc new*(
    T: typedesc[WakuMix],
    nodeAddr: string,
    peermgr: PeerManager,
    clusterId: uint16,
    mixPrivKey: Curve25519Key,
    bootnodes: seq[MixNodePubInfo],
    spamProtection: Opt[SpamProtection] = Opt.none(SpamProtection),
    allowAllAddresses: bool = false,
    keyRotation: bool = false,
    cover: Opt[CoverConf] = Opt.none(CoverConf),
): WakuMixResult[T] =
  ## With `cover`, the node emits cover traffic while its membership is usable
  ## (or unconditionally at `DefaultRateBase` and `EpochDurationSeconds` when
  ## `spamProtection` is none), and every mix packet it then sends, replies or
  ## forwards takes a slot from the same per-epoch pool. A send that finds no
  ## slot left fails.
  ##
  ## A path uses a pool member only at a public address, because each node of
  ## the path must dial the next one. With `allowAllAddresses`, a path also uses
  ## a private, a loopback or a circuit relay address. Set it for a local
  ## simulation, a test or a private network.
  ##
  ## With `keyRotation`, mix generates this node's mix keys and rotates them
  ## with `KeyRotationTiming`, and `mixPrivKey` is unused. Every node of a
  ## network uses the same timing.
  let mixPubKey = public(mixPrivKey)
  if not keyRotation:
    info "mixPubKey", mixPubKey = mixPubKey
  let nodeMultiAddr = MultiAddress.init(nodeAddr).valueOr:
    return err("failed to parse mix node address: " & $nodeAddr & ", error: " & $error)
  let localMixNodeInfo = initMixNodeInfo(
    peermgr.switch.peerInfo.peerId, nodeMultiAddr, mixPubKey, mixPrivKey,
    peermgr.switch.peerInfo.publicKey.skkey, peermgr.switch.peerInfo.privateKey.skkey,
  )

  let hopAddressPolicy =
    if allowAllAddresses: defaultAddressPolicy else: DirectPublicHopAddressPolicy

  if cover.isSome:
    let c = cover.get()
    if spamProtection.isSome() and spamProtection.get().epochDuration <= ZeroDuration:
      return err("mix cover traffic needs spam protection with an epoch duration")
    if not (c.rateFraction > 0.0 and c.rateFraction <= 1.0):
      return err("mix cover rate fraction must be in (0, 1]")
    if c.precomputeBatchSize < 0:
      return err("mix cover precompute batch size must be non-negative")
  # DefaultMaxTags, the replay cache size without rotation, holds about 101
  # packets per second over the 2 h 45 min each key is accepted; a full table
  # discards packets.
  # https://lip.logos.co/anoncomms/raw/mix-key-rotation.html#34-replay-tables
  let ring =
    if keyRotation:
      Opt.some(MixKeyRing.new(KeyRotationTiming, peermgr.switch.rng, DefaultMaxTags))
    else:
      Opt.none(MixKeyRing)
  # With spam protection, mix runs cover while the membership is usable, with R
  # from it. Without, the node runs it at the spec's base rate R_base and epoch,
  # as for a flat membership.
  let coverTraffic =
    if spamProtection.isNone() and cover.isSome():
      let c = cover.get()
      Opt.some(
        CoverTraffic(
          ConstantRateCoverTraffic.new(
            totalSlots = int(DefaultRateBase),
            epochDuration = chronos.seconds(int64(EpochDurationSeconds)),
            coverRateFraction = c.rateFraction,
            enablePrecomputation = c.enablePrecomputation,
            precomputeBatchSize = c.precomputeBatchSize,
          )
        )
      )
    else:
      Opt.none(CoverTraffic)
  var m = WakuMix(
    peerManager: peermgr,
    clusterId: clusterId,
    expectedPacketSize:
      PacketSize + (if spamProtection.isSome(): spamProtection.get().proofSize
      else: 0),
    ring: ring,
    hopAddressPolicy: hopAddressPolicy,
  )
  procCall MixProtocol(m).init(
    localMixNodeInfo,
    peermgr.switch,
    spamProtection = spamProtection,
    coverConf = (if spamProtection.isSome(): cover
    else: Opt.none(CoverConf)),
    coverTraffic = coverTraffic,
    delayStrategy = Opt.some(
      if spamProtection.isSome():
        DelayStrategy(SpamProtectionDelayStrategy.new(rng = crypto.newRng()))
      else:
        DelayStrategy(
          ExponentialDelayStrategy.new(meanDelay = 50'u16, rng = crypto.newRng())
        )
    ),
    hopAddressPolicy = hopAddressPolicy,
    keyRing = ring,
  )

  if ring.isNone():
    # Keep the mix protection tag aligned with MixPubKeyBook for configured peers.
    # Release it when a peer leaves the mix pool, and restore it if a configured peer
    # rejoins with a valid mix key.
    peermgr.switch.peerStore[MixPubKeyBook].addHandler(
      proc(peerId: PeerId) {.gcsafe, raises: [].} =
        if peermgr.switch.peerStore[MixPubKeyBook][peerId] != default(Curve25519Key):
          if peerId in m.configuredMixPeers:
            peermgr.protect(peerId, MixProtectionTag)
        else:
          peermgr.unprotect(peerId, MixProtectionTag)
    )

  processBootNodes(bootnodes, peermgr, m)

  let usable = m.poolSize()
  m.updatePoolSize(usable)

  if usable < MinMixPoolSize:
    info "Mix cannot publish yet, waiting for more mix nodes",
      poolSize = usable, required = MinMixPoolSize
  return ok(m)

proc selfHopMissing*(mix: WakuMix): bool =
  ## True when the last derivation of this node's own hop found nothing to set.
  mix.hopMissing

func keyRing*(mix: WakuMix): Opt[MixKeyRing] =
  ## The ring that rotates this node's mix key, or none without rotation.
  mix.ring

proc currentMixPubKey*(mix: WakuMix): Opt[Curve25519Key] =
  ## This node's mix public key, or none while mix holds no key for this node's
  ## record.
  let info = mix.localMixPubInfo().valueOr:
    return Opt.none(Curve25519Key)
  return Opt.some(info.mixPubKey)

proc selfHop*(mix: WakuMix): Opt[MultiAddress] =
  ## This node's own hop, or none while mix holds no key for this node's record.
  let info = mix.localMixPubInfo().valueOr:
    return Opt.none(MultiAddress)
  return Opt.some(info.multiAddr)

proc selfHopUsable*(mix: WakuMix): bool =
  ## True when the encoder accepts this node's own hop (IPv4 TCP or QUIC-v1, or
  ## a circuit relay over one), `hopMissing` is not set and mix holds a key for
  ## this node's record. Every reply path and cover packet fails at build time
  ## without them.
  if mix.hopMissing:
    return false
  let info = mix.localMixPubInfo().valueOr:
    return false
  return mix_multiaddr.multiAddrToBytes(info.peerId, info.multiAddr).isOk()

proc updateSelfHop*(
    mix: WakuMix, preferred: seq[MultiAddress], fallback: seq[MultiAddress]
): Opt[MultiAddress] =
  ## Sets this node's own hop to the first candidate in `preferred`, then in
  ## `fallback`, that the library accepts, and returns it. When none encodes,
  ## the hop stays as it was, `hopMissing` is set, and the result is none.
  for candidate in preferred & fallback:
    if mix.setLocalMultiAddr(candidate).isOk():
      mix.hopMissing = false
      return Opt.some(candidate)
  mix.hopMissing = true
  return Opt.none(MultiAddress)

# Mix Protocol
