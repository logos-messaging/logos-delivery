{.push raises: [].}

import
  results,
  std/[tables, sequtils, sets],
  chronos,
  chronicles,
  eth/p2p/discoveryv5/enr,
  libp2p/builders,
  libp2p/peerstore,
  libp2p/peerid,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p_mix/pool

import
  ../../discovery/delivery_advert,
  ../../waku_core,
  ../../waku_enr/sharding,
  ../../waku_enr/capabilities,
  ../../common/utils/sequence,
  ../../net/net_config,
  ../../waku_core/peers

export peerstore, builders

type
  # Keeps track of the Connectedness state of a peer
  ConnectionBook* = ref object of PeerBook[Connectedness]

  # Keeps track of the timestamp of the last failed connection attempt
  LastFailedConnBook* = ref object of PeerBook[Moment]

  # Keeps track of the number of failed connection attempts
  NumberFailedConnBook* = ref object of PeerBook[int]

  # Keeps track of when peers were disconnected in Unix timestamps
  DisconnectBook* = ref object of PeerBook[int64]

  # Keeps track of the origin of a peer
  SourceBook* = ref object of PeerBook[PeerOrigin]

  # Keeps track of the direction of a peer connection
  DirectionBook* = ref object of PeerBook[PeerDirection]

  # Keeps track of the ENR (Ethereum Node Record) of a peer
  ENRBook* = ref object of PeerBook[enr.Record]

  # Keeps track of when a discovery mechanism last vouched for the peer's ENR
  ENRAliveBook* = ref object of PeerBook[Moment]

  # Keeps track of peer shards, as the peer's metadata gives them
  ShardBook* = ref object of PeerBook[seq[uint16]]

  # Keeps track of the shards the newest discovery record of a peer claims.
  # Apart from `ShardBook`: a record can be older than the metadata, because a
  # node signs a new one when its addresses or mix part change, and not when it
  # subscribes to a shard.
  AdvertisedShardBook* = ref object of PeerBook[seq[uint16]]

  # Keeps track of the sequence number of the newest record, from service
  # discovery or rendezvous, that set or removed the peer's mix key
  MixRecordSeqBook* = ref object of PeerBook[uint64]

  # Keeps track of the sequence number of the newest service discovery record of a peer.
  # Apart from `MixRecordSeqBook`, which Rendezvous also writes.
  # A node signs its Rendezvous record again at each registration.
  # Thus that number is almost always higher.
  ServiceRecordSeqBook* = ref object of PeerBook[uint64]

const DiscoveredEnrTtl* = chronos.minutes(15)
  ## How long a discovered ENR is trusted without being rediscovered or connected.

func isDiscoveryOrigin(origin: PeerOrigin): bool =
  return origin in [Discv5, Kademlia]

proc dialAddresses(peerStore: PeerStore, peerId: PeerId): seq[MultiAddress] =
  # LastSeenOutboundBook holds the address we dialled, so it comes first; the
  # address of an inbound connection is the peer's source port, which nothing
  # listens on, and stays out of the dial list.
  return
    if peerStore[LastSeenOutboundBook][peerId].isSome():
      @[peerStore[LastSeenOutboundBook][peerId].get()] & peerStore[AddressBook][peerId]
    else:
      peerStore[AddressBook][peerId]

proc getPeer*(peerStore: PeerStore, peerId: PeerId): RemotePeerInfo =
  RemotePeerInfo(
    peerId: peerId,
    addrs: peerStore.dialAddresses(peerId),
    enr:
      if peerStore[ENRBook][peerId] != default(enr.Record):
        Opt.some(peerStore[ENRBook][peerId])
      else:
        Opt.none(enr.Record),
    protocols: peerStore[ProtoBook][peerId],
    shards: peerStore[ShardBook][peerId],
    advertisedShards: peerStore[AdvertisedShardBook][peerId],
    agent: peerStore[AgentBook][peerId],
    protoVersion: peerStore[ProtoVersionBook][peerId],
    publicKey: peerStore[KeyBook][peerId],
    connectedness: peerStore[ConnectionBook][peerId],
    disconnectTime: peerStore[DisconnectBook][peerId],
    origin: peerStore[SourceBook][peerId],
    direction: peerStore[DirectionBook][peerId],
    lastFailedConn: peerStore[LastFailedConnBook][peerId],
    numberFailedConn: peerStore[NumberFailedConnBook][peerId],
    mixPubKey:
      if peerStore[MixPubKeyBook][peerId] != default(Curve25519Key):
        Opt.some(peerStore[MixPubKeyBook][peerId])
      else:
        Opt.none(Curve25519Key),
  )

proc delete*(peerStore: PeerStore, peerId: PeerId) =
  # Delete all the information of a given peer.
  peerStore.del(peerId)

proc peers*(peerStore: PeerStore): seq[RemotePeerInfo] =
  # An expired address stays in the raw table until libp2p prunes it, while reads
  # already hide it. Skip those keys, or the peer is listed with no address.
  let addressBook = peerStore[AddressBook]
  let allKeys = concat(
      toSeq(peerStore[LastSeenOutboundBook].book.keys()),
      toSeq(addressBook.book.keys()).filterIt(addressBook.contains(it)),
      toSeq(peerStore[ProtoBook].book.keys()),
      toSeq(peerStore[KeyBook].book.keys()),
      toSeq(peerStore[ShardBook].book.keys()),
    )
    .toHashSet()

  return allKeys.mapIt(peerStore.getPeer(it))

proc admitMixRecord*(peerStore: PeerStore, peerId: PeerId, seqNo: uint64): bool =
  ## Record `seqNo` in `MixRecordSeqBook` for `peerId`. A lookup can return
  ## an older advert after a newer one changes the peer's key. Return `false`
  ## when `seqNo` is lower than the stored value. Accept equal values so a
  ## repeated lookup can refresh the key. `observeMixRecord` resolves
  ## equal-sequence decisions in favor of revocation.
  ##
  ## Call this only when applying an admission or revocation. An unrelated
  ## peer record must leave the sequence number of the last Mix update intact.
  if seqNo < peerStore[MixRecordSeqBook][peerId]:
    return false
  peerStore[MixRecordSeqBook][peerId] = seqNo
  return true

proc observeMixRecord*(
    peerStore: PeerStore,
    peerId: PeerId,
    seqNo: uint64,
    eligibility: MixHopEligibility,
    hasUsablePeerInfo: bool,
): Opt[Curve25519Key] =
  ## Apply the advert's `eligibility` for `peerId`.
  ## The Mix pool reads `MixPubKeyBook` directly.
  ##
  ## For `Ignore`, leave `MixPubKeyBook` and `MixRecordSeqBook` unchanged.
  ##
  ## For `Remove`, delete the stored key and record `seqNo` in `MixRecordSeqBook`.
  ## Run this even when `hasUsablePeerInfo` is false or no key is stored.
  ##
  ## For `Admit`, require `hasUsablePeerInfo` and an embedded secp256k1 key.
  ## Write the secp256k1 key to `KeyBook` and the Mix key to `MixPubKeyBook`.
  ## Leave both books unchanged when `seqNo` is stale or ties a revocation.
  ##
  ## Return the stored Mix key, or `None` if no key was stored.
  ## Callers use `addPeer` separately for addresses and protocols.
  case eligibility.kind
  of MixHopEligibilityKind.Ignore:
    return Opt.none(Curve25519Key)
  of MixHopEligibilityKind.Remove:
    if not peerStore.admitMixRecord(peerId, seqNo):
      trace "Skipping stale Mix key revocation",
        peerId, seqNo, reason = eligibility.reason
      return Opt.none(Curve25519Key)
    let removed = peerStore[MixPubKeyBook].del(peerId)
    debug "Mix key revoked", peerId, seqNo, reason = eligibility.reason, removed
    return Opt.none(Curve25519Key)
  of MixHopEligibilityKind.Admit:
    # An applied sequence without a key records a revocation.
    # Let revocation win ties.
    if peerId in peerStore[MixRecordSeqBook] and
        seqNo == peerStore[MixRecordSeqBook][peerId] and
        peerId notin peerStore[MixPubKeyBook]:
      trace "Skipping Mix key admission after equal-sequence revocation", peerId, seqNo
      return Opt.none(Curve25519Key)
    if not hasUsablePeerInfo:
      trace "Skipping Mix key admission without usable peer info", peerId, seqNo
      return Opt.none(Curve25519Key)
    var publicKey: crypto.PublicKey
    if not peerId.extractPublicKey(publicKey) or publicKey.scheme != Secp256k1:
      trace "Skipping Mix key admission without secp256k1 peer key", peerId, seqNo
      return Opt.none(Curve25519Key)
    if not peerStore.admitMixRecord(peerId, seqNo):
      trace "Skipping stale Mix key admission", peerId, seqNo
      return Opt.none(Curve25519Key)

    peerStore[KeyBook][peerId] = publicKey
    peerStore[MixPubKeyBook][peerId] = eligibility.key
    return Opt.some(eligibility.key)

proc keepNewerRecord*(
    peerStore: PeerStore,
    peer: RemotePeerInfo,
    seqNo: uint64,
    prevMixSeq = Opt.none(uint64),
) =
  ## Call this before `addPeer` for the peer of a service discovery record.
  ## A registrar keeps a record until it expires, so a lookup can return an old one.
  ## An old record still tells what the peer serves.
  ## Its addresses and shards must not replace the ones of a newer record.
  let
    peerId = peer.peerId
    newest = peerStore[ServiceRecordSeqBook][peerId]
    mixSeq = prevMixSeq.get(peerStore[MixRecordSeqBook][peerId])
    newestAddresses = max(newest, mixSeq)
  if seqNo < newest:
    peer.advertisedShards = peerStore[AdvertisedShardBook][peerId]
  else:
    peerStore[ServiceRecordSeqBook][peerId] = seqNo
  # Equal or older seqNo records must not overwrite newer or live addresses.
  if seqNo <= newestAddresses:
    let known = peerStore[AddressBook][peerId]
    if known.len > 0:
      peer.addrs = known

proc addPeer*(peerStore: PeerStore, peer: RemotePeerInfo, origin = UnknownOrigin) =
  ## Stores peer metadata and ignores `peer.mixPubKey`.
  ## Mix keys enter the peer store only through `observeMixRecord` or `nodePool.add`.
  let effectiveOrigin = if origin != UnknownOrigin: origin else: peer.origin
  if peer.enr.isSome() and effectiveOrigin.isDiscoveryOrigin():
    peerStore[ENRAliveBook][peer.peerId] = Moment.now()

  ## Notice that the origin parameter is used to manually override the given peer origin.
  ## At the time of writing, this is used in waku_discv5 or waku_node (peer exchange.)
  if peerStore[AddressBook][peer.peerId] == peer.addrs and
      peerStore[KeyBook][peer.peerId] == peer.publicKey and
      peerStore[ENRBook][peer.peerId].raw.len > 0:
    let incomingEnr = peer.enr.valueOr:
      trace "peer already managed and incoming ENR is empty",
        remote_peer_id = $peer.peerId
      return

    if peerStore[ENRBook][peer.peerId].raw == incomingEnr.raw or
        peerStore[ENRBook][peer.peerId].seqNum > incomingEnr.seqNum:
      trace "peer already managed and ENR info is already saved",
        remote_peer_id = $peer.peerId
      return

  peerStore[AddressBook][peer.peerId] = peer.addrs

  var protos = peerStore[ProtoBook][peer.peerId]
  for new_proto in peer.protocols:
    ## append new discovered protocols to the current known protocols set
    if not protos.contains(new_proto):
      protos.add($new_proto)
  peerStore[ProtoBook][peer.peerId] = protos

  ## A discovery record's shards replace the ones an earlier record claimed,
  ## and leave the metadata's alone.
  if peer.advertisedShards.len > 0:
    peerStore[AdvertisedShardBook][peer.peerId] = peer.advertisedShards

  ## We don't care whether the item was already present in the table or not. Hence, we always discard the hasKeyOrPut's bool returned value

  discard peerStore[AgentBook].book.hasKeyOrPut(peer.peerId, peer.agent)
  discard peerStore[ProtoVersionBook].book.hasKeyOrPut(peer.peerId, peer.protoVersion)
  discard peerStore[KeyBook].book.hasKeyOrPut(peer.peerId, peer.publicKey)

  discard peerStore[ConnectionBook].book.hasKeyOrPut(peer.peerId, peer.connectedness)
  discard peerStore[DisconnectBook].book.hasKeyOrPut(peer.peerId, peer.disconnectTime)
  if origin != UnknownOrigin:
    peerStore[SourceBook][peer.peerId] = origin
  else:
    discard peerStore[SourceBook].book.hasKeyOrPut(peer.peerId, peer.origin)

  discard peerStore[DirectionBook].book.hasKeyOrPut(peer.peerId, peer.direction)
  discard
    peerStore[LastFailedConnBook].book.hasKeyOrPut(peer.peerId, peer.lastFailedConn)
  discard
    peerStore[NumberFailedConnBook].book.hasKeyOrPut(peer.peerId, peer.numberFailedConn)
  if peer.enr.isSome():
    ## Never replace a stored ENR with an older one, or PX serves stale records.
    let stored = peerStore[ENRBook][peer.peerId]
    if stored.raw.len == 0 or stored.seqNum <= peer.enr.get().seqNum:
      peerStore[ENRBook][peer.peerId] = peer.enr.get()

proc setShardInfo*(peerStore: PeerStore, peerId: PeerID, shards: seq[uint16]) =
  peerStore[ShardBook][peerId] = shards

proc connectedness*(peerStore: PeerStore, peerId: PeerId): Connectedness =
  peerStore[ConnectionBook].book.getOrDefault(peerId, NotConnected)

func knownShards(metadata, advertised: seq[uint16]): seq[uint16] =
  ## The metadata's shards once the peer gave them, else its record's.
  if metadata.len > 0: metadata else: advertised

proc knownShards*(peerStore: PeerStore, peerId: PeerId): seq[uint16] =
  ## Returns metadata shards once reported by the peer, else its advertised shards.
  peerStore[ShardBook].book.withValue(peerId, shards):
    if shards[].len > 0:
      return shards[]
  peerStore[AdvertisedShardBook].book.getOrDefault(peerId, @[])

proc hasShard*(peerStore: PeerStore, peerId: PeerID, cluster, shard: uint16): bool =
  return
    peerStore[ENRBook].book.getOrDefault(peerId).containsShard(cluster, shard) or
    peerStore.knownShards(peerId).contains(shard)

proc hasCapability*(peerStore: PeerStore, peerId: PeerID, cap: Capabilities): bool =
  peerStore[ENRBook].book.getOrDefault(peerId).supportsCapability(cap)

proc peerExists*(peerStore: PeerStore, peerId: PeerId): bool =
  peerStore[AddressBook].contains(peerId)

proc hasDirectAddress*(peerStore: PeerStore, peerId: PeerId): bool =
  ## Reads the addresses that `getPeer` gives for a dial.
  ## False for a peer that is known only by its relay routes.
  return peerStore.dialAddresses(peerId).anyIt(
      it.isDirectAddress() and it.isConcreteEndpoint()
    )

proc isConnected*(peerStore: PeerStore, peerId: PeerID): bool =
  # Returns `true` if the peer is connected
  peerStore.connectedness(peerId) == Connected

proc hasConnectedPeers*(peerStore: PeerStore): bool =
  # Returns `true` if any peer is connected
  for connectedness in peerStore[ConnectionBook].book.values():
    if connectedness == Connected:
      return true
  return false

proc hasPeer*(peerStore: PeerStore, peerId: PeerID, proto: string): bool =
  # Returns `true` if peer is included in manager for the specified protocol
  return peerStore[ProtoBook][peerId].contains(proto)

proc hasPeers*(peerStore: PeerStore, proto: string): bool =
  # Returns `true` if the peerstore has any peer for exactly the specified protocol
  for protocols in peerStore[ProtoBook].book.values():
    if protocols.contains(proto):
      return true
  return false

proc getCapacity*(peerStore: PeerStore): int =
  peerStore.capacity

proc setCapacity*(peerStore: PeerStore, capacity: int) =
  peerStore.capacity = capacity

proc getWakuProtos*(peerStore: PeerStore): seq[string] =
  ## Only our codecs: peers advertise any protocol string they like.
  toSeq(peerStore[ProtoBook].book.values()).flatten().deduplicate().filterIt(
    it in WakuCodecs
  )

proc getPeersByDirection*(
    peerStore: PeerStore, direction: PeerDirection
): seq[RemotePeerInfo] =
  return peerStore.peers.filterIt(it.direction == direction)

proc getDisconnectedPeers*(peerStore: PeerStore): seq[RemotePeerInfo] =
  return peerStore.peers.filterIt(it.connectedness != Connected)

proc getConnectedPeers*(peerStore: PeerStore): seq[RemotePeerInfo] =
  return peerStore.peers.filterIt(it.connectedness == Connected)

proc getPeersByProtocol*(peerStore: PeerStore, proto: string): seq[RemotePeerInfo] =
  # Returns the peers that support exactly the specified protocol
  var matching: seq[RemotePeerInfo]
  for peerId, protocols in peerStore[ProtoBook].book.pairs():
    if protocols.contains(proto):
      matching.add(peerStore.getPeer(peerId))
  return matching

proc getReachablePeers*(peerStore: PeerStore): seq[RemotePeerInfo] =
  return peerStore.peers.filterIt(it.connectedness != CannotConnect)

proc supportsShard*(peer: RemotePeerInfo, cluster, shard: uint16): bool =
  return
    (peer.enr.isSome() and peer.enr.get().containsShard(cluster, shard)) or
    knownShards(peer.shards, peer.advertisedShards).contains(shard)

proc getPeersByShard*(
    peerStore: PeerStore, cluster, shard: uint16
): seq[RemotePeerInfo] =
  return peerStore.peers.filterIt(it.supportsShard(cluster, shard))

proc getPeersByCapability*(
    peerStore: PeerStore, cap: Capabilities
): seq[RemotePeerInfo] =
  return
    peerStore.peers.filterIt(it.enr.isSome() and it.enr.get().supportsCapability(cap))

iterator enrPeers*(
    peerStore: PeerStore
): tuple[
  peerId: PeerId, connectedness: Connectedness, origin: PeerOrigin, enr: enr.Record
] =
  for peerId, enrRecord in tables.pairs(peerStore[ENRBook].book):
    yield (
      peerId,
      peerStore.connectedness(peerId),
      peerStore[SourceBook].book.getOrDefault(peerId, UnknownOrigin),
      enrRecord,
    )

proc hasFreshEnr*(peerStore: PeerStore, peerId: PeerId): bool =
  ## A connected peer is alive. Otherwise a discovery mechanism must have
  ## vouched for the ENR within DiscoveredEnrTtl.
  if peerStore[ConnectionBook].book.getOrDefault(peerId, NotConnected) == Connected:
    return true
  let alive = peerStore[ENRAliveBook].book.getOrDefault(peerId, Moment())
  ## No stamp means never vouched for. Moment is monotonic, so 0 is not "long ago".
  return alive != Moment() and Moment.now() - alive <= DiscoveredEnrTtl

proc pruneStaleEnrs*(peerStore: PeerStore): int =
  ## Drops the ENR of discovered peers that were not rediscovered recently.
  ## The rest of the peer's data is kept.
  let stale = peerStore[ENRBook].book.keys.toSeq().filterIt(
      peerStore[SourceBook].book.getOrDefault(it, UnknownOrigin).isDiscoveryOrigin() and
        not peerStore.hasFreshEnr(it)
    )
  for peerId in stale:
    peerStore[ENRBook].book.del(peerId)
    peerStore[ENRAliveBook].book.del(peerId)
  return stale.len
