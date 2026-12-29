{.push raises: [].}

import
  results,
  std/[sets, sequtils, times, strformat, strutils, math, random, tables, algorithm],
  chronos,
  chronicles,
  metrics,
  libp2p/[muxers/muxer, nameresolving/nameresolver, peerstore],
  libp2p/protocols/[identify, ping],
  brokers/broker_context
from libp2p/protocols/connectivity/autonat/types import AutonatCodec
from libp2p/protocols/connectivity/autonatv2/types import AutonatV2Codec
from libp2p/protocols/connectivity/dcutr/core import DcutrCodec
from libp2p/protocols/connectivity/relay/relay import isRelayed
from libp2p/protocols/connectivity/relay/utils import
  RelayV1Codec, RelayV2HopCodec, RelayV2StopCodec

import
  logos_delivery/waku/[
    waku_core,
    waku_relay,
    waku_metadata,
    waku_metadata/rpc,
    waku_relay/protocol,
    waku_enr/sharding,
    waku_enr/capabilities,
    api/events/peer_events,
    api/events/node_events,
    common/nimchronos,
    common/enr,
    common/callbacks,
    common/utils/parse_size_units,
    net/net_config,
    node/delivery_dialer,
    node/health_monitor/online_monitor,
    node/waku_switch,
  ],
  ./peer_store/peer_storage,
  ./stream_teardown,
  ./waku_peer_store

export waku_peer_store, peer_storage, peers

declareCounter logos_delivery_peers_dials, "Number of peer dials", ["outcome"]
# TODO: Populate from PeerStore.Source when ready
declarePublicCounter logos_delivery_node_conns_initiated,
  "Number of connections initiated", ["source"]
declarePublicCounter logos_delivery_peers_errors,
  "Number of peer manager errors", ["type"]
declarePublicGauge logos_delivery_connected_peers,
  "Number of distinct peers with a stream, per connection direction and protocol",
  labels = ["direction", "protocol"]
declarePublicGauge logos_delivery_connected_peers_per_shard,
  "Number of distinct connected peers per shard", labels = ["shard"]
declarePublicGauge logos_delivery_connected_peers_per_agent,
  "Number of distinct connected peers per agent", labels = ["agent"]
declarePublicGauge logos_delivery_streams_peers,
  "Number of streams per direction and protocol", labels = ["direction", "protocol"]
declarePublicGauge logos_delivery_peer_store_size,
  "Number of peers managed by the peer store"
declarePublicGauge logos_delivery_service_peers,
  "Number of service peers per protocol", labels = ["protocol"]
declarePublicGauge logos_delivery_total_unique_peers, "total number of unique peers"

logScope:
  topics = "waku node peer_manager"

randomize()

const
  # TODO: Make configurable
  DefaultDialTimeout* = chronos.seconds(10)

  # Max attempts before removing the peer
  MaxFailedAttempts = 5

  # Time to wait before attempting to dial again is calculated as:
  # initialBackoffInSec*(backoffFactor^(failedAttempts-1))
  # 120s, 480s, 1920, 7680s
  InitialBackoffInSec = 120
  BackoffFactor = 4

  # Limit the amount of paralel dials
  MaxParallelDials = 10

  # Delay between consecutive relayConnectivityLoop runs
  ConnectivityLoopInterval = chronos.seconds(30)

  # Connection age from which a peer that holds no stream is closed
  IdleConnTimeout = chronos.minutes(1)

  # Time that an older connection has to answer Identify after a newer one opens
  ConnProbeTimeout = chronos.seconds(5)

  # How often the peer store is pruned
  PrunePeerStoreInterval = chronos.minutes(10)

  # How often metrics and logs are shown/updated
  LogAndMetricsInterval = chronos.minutes(5)

  # Max peers that we allow from the same IP
  DefaultColocationLimit* = 5

type ConnectionChangeHandler* = proc(
  peerId: PeerId, peerEvent: PeerEventKind
): Future[void] {.gcsafe, raises: [Defect].}

type PeerManager* = ref object
  brokerCtx: BrokerContext
  switch*: Switch
  wakuMetadata*: WakuMetadata
  initialBackoffInSec*: int
  backoffFactor*: int
  maxFailedAttempts*: int
  storage*: PeerStorage
  serviceSlots*: Table[string, RemotePeerInfo]
  exclusivePeers*: Table[string, seq[RemotePeerInfo]]
    ## Per protocol, the only peers selected for it besides its service slot.
  relayServiceRatio*: string
  maxRelayPeers*: int
  maxServicePeers*: int
  outRelayPeersTarget: int
  inRelayPeersTarget: int
  ipTable*: Table[string, seq[PeerId]]
  colocationLimit*: int
  started: bool
  staticRedialLoopHandle: Future[void]
  shardedPeerManagement: bool # temp feature flag
  onConnectionChange*: ConnectionChangeHandler
  online: bool ## state managed by online_monitor module
  getShards: GetShards
  metricTopics*: TopicLabels
  maxConnections: int
  activeStoreRequests*: Table[PeerId, int]
  joinedAt: Table[PeerId, Moment]
  evictionGrace*: chronos.Duration
    ## Time a new peer gets to open a stream before pruning may pick it.
  idleConnTimeout*: chronos.Duration
    ## Connection age from which `pruneIdleConns` closes a peer that holds no stream.
  connProbeTimeout*: chronos.Duration
    ## Time that an older connection has to answer Identify after a newer one opens.
  connProbes: Table[PeerId, Future[void]]
    ## Active dead-connection probe per peer, cancelled on stop.
  closingInbound: seq[Muxer]
    ## Excess incoming connections being closed for outbound slot headroom.
  protectedPeers: Table[PeerId, HashSet[string]]
    ## Peers kept through the disconnected passes of `prunePeerStore`, by tag.
  isCircuitRelayReservationHolder*: proc(peerId: PeerId): bool {.gcsafe, raises: [].}
    ## Says which peers hold a reservation on the hop server of this node.
    ## Nil when this node has no hop server.

#~~~~~~~~~~~~~~~~~~~#
# Helper Functions  #
#~~~~~~~~~~~~~~~~~~~#

proc calculateBackoff(
    initialBackoffInSec: int, backoffFactor: int, failedAttempts: int
): timer.Duration =
  if failedAttempts == 0:
    return chronos.seconds(0)
  return chronos.seconds(initialBackoffInSec * (backoffFactor ^ (failedAttempts - 1)))

#~~~~~~~~~~~~~~~~~~~~~~~~~~#
# Peer Storage Management  #
#~~~~~~~~~~~~~~~~~~~~~~~~~~#

proc insertOrReplace(ps: PeerStorage, remotePeerInfo: RemotePeerInfo) {.gcsafe.} =
  ## Insert peer entry into persistent storage, or replace existing entry with updated info
  ps.put(remotePeerInfo).isOkOr:
    debug "failed to store peers", err = error
    logos_delivery_peers_errors.inc(labelValues = ["storage_failure"])
    return

proc addPeer*(
    pm: PeerManager, remotePeerInfo: RemotePeerInfo, origin = UnknownOrigin
) {.gcsafe.} =
  ## Adds a peer to the peer store and ignores `remotePeerInfo.mixPubKey`.
  ## Mix keys enter only through `observeMixRecord` or `nodePool.add`.

  if remotePeerInfo.peerId == pm.switch.peerInfo.peerId:
    trace "skipping to manage our unmanageable self"
    return

  let isNewPeer = not pm.switch.peerStore.peerExists(remotePeerInfo.peerId)

  pm.switch.peerStore.addPeer(remotePeerInfo, origin)

  trace "Adding peer to manager",
    peerId = remotePeerInfo.peerId, addresses = remotePeerInfo.addrs, origin

  if isNewPeer:
    logos_delivery_total_unique_peers.inc()

  # Add peer to storage. Entry will subsequently be updated with connectedness information
  if not pm.storage.isNil:
    # Reading from the db (pm.storage) is only done on startup, hence you need to connect to all saved peers.
    # `remotePeerInfo.connectedness` should already be `NotConnected`, but both we reset it to `NotConnected` just in case.
    # This reset is also done when reading from storage, I believe, to ensure the `connectedness` state is the correct one.
    # So many resets are likely redudant, but I haven't verified whether this is the case or not.
    remotePeerInfo.connectedness = NotConnected

    pm.storage.insertOrReplace(remotePeerInfo)

const CircuitRelayProtectionTag* = "circuit-relay"
  ## The tag of a relay that this node has a reservation on.
  ## A prune closes the connection of such a relay only for the IP colocation limit.

proc isCircuitRelayProtected(pm: PeerManager, peerId: PeerId): bool {.gcsafe.} =
  pm.protectedPeers.withValue(peerId, tags):
    return CircuitRelayProtectionTag in tags[]
  return false

proc protect*(pm: PeerManager, peerId: PeerId, tag: string) {.gcsafe.} =
  ## Keeps `peerId` through the disconnected passes of `prunePeerStore` under `tag`.
  ## Failed peer manager dials can still delete the peer.
  pm.protectedPeers.withValue(peerId, tags):
    tags[].incl(tag)
    return
  var tags = initHashSet[string](initialSize = 2)
  tags.incl(tag)
  pm.protectedPeers[peerId] = tags

proc unprotect*(pm: PeerManager, peerId: PeerId, tag: string) {.gcsafe.} =
  ## Removes `tag` from `peerId`. The peer loses protection when no tag remains.
  var removeKey = false
  pm.protectedPeers.withValue(peerId, tags):
    tags[].excl(tag)
    removeKey = tags[].len == 0
  if removeKey:
    pm.protectedPeers.del(peerId)

proc isProtected*(pm: PeerManager, peerId: PeerId): bool {.gcsafe.} =
  ## Returns true when `peerId` holds at least one protection tag.
  peerId in pm.protectedPeers

proc getPeer*(pm: PeerManager, peerId: PeerId): RemotePeerInfo =
  return pm.switch.peerStore.getPeer(peerId)

proc addActiveStoreRequest*(pm: PeerManager, peerId: PeerId) {.gcsafe.} =
  pm.activeStoreRequests.mgetOrPut(peerId, 0).inc()

proc removeActiveStoreRequest*(pm: PeerManager, peerId: PeerId) {.gcsafe.} =
  let count = pm.activeStoreRequests.getOrDefault(peerId, 0)
  if count == 0:
    return

  let newCount = count - 1
  if newCount <= 0:
    pm.activeStoreRequests.del(peerId)
  else:
    pm.activeStoreRequests[peerId] = newCount

proc hasActiveStoreRequest*(pm: PeerManager, peerId: PeerId): bool {.gcsafe.} =
  pm.activeStoreRequests.contains(peerId)

proc loadFromStorage(pm: PeerManager) {.gcsafe.} =
  ## Load peers from storage, if available

  trace "loading peers from storage"

  var amount = 0

  proc onData(remotePeerInfo: RemotePeerInfo) =
    let peerId = remotePeerInfo.peerId

    if pm.switch.peerInfo.peerId == peerId:
      # Do not manage self
      return

    trace "loading peer",
      peerId = peerId,
      address = remotePeerInfo.addrs,
      protocols = remotePeerInfo.protocols,
      agent = remotePeerInfo.agent,
      version = remotePeerInfo.protoVersion

    # nim-libp2p books
    pm.switch.peerStore[AddressBook][peerId] = remotePeerInfo.addrs
    pm.switch.peerStore[ProtoBook][peerId] = remotePeerInfo.protocols
    pm.switch.peerStore[KeyBook][peerId] = remotePeerInfo.publicKey
    pm.switch.peerStore[AgentBook][peerId] = remotePeerInfo.agent
    pm.switch.peerStore[ProtoVersionBook][peerId] = remotePeerInfo.protoVersion

    # custom books
    pm.switch.peerStore[ConnectionBook][peerId] = NotConnected
      # Reset connectedness state
    pm.switch.peerStore[DisconnectBook][peerId] = remotePeerInfo.disconnectTime
    # Mark as Cache so it is distinguishable from live-discovered peers. If the
    # same peer is later rediscovered, addPeer overrides this with the live
    # origin, and reconnect backoff no longer applies to it.
    pm.switch.peerStore[SourceBook][peerId] = Cache

    if remotePeerInfo.enr.isSome():
      pm.switch.peerStore[ENRBook][peerId] = remotePeerInfo.enr.get()

    amount.inc()

  pm.storage.getAll(onData).isOkOr:
    debug "loading peers from storage failed", err = error
    logos_delivery_peers_errors.inc(labelValues = ["storage_load_failure"])
    return

  trace "recovered peers from storage", amount = amount

proc candidatePeers*(pm: PeerManager, proto: string): seq[RemotePeerInfo] =
  ## Copies of the exclusive peers of `proto` when set, otherwise the peer
  ## store's peers that support it. Unordered and not filtered by shard.
  pm.exclusivePeers.withValue(proto, exclusive):
    return exclusive[].mapIt(it.deepCopy())
  return pm.switch.peerStore.getPeersByProtocol(proto)

proc selectPeers*(
    pm: PeerManager,
    proto: string,
    shard: Opt[PubsubTopic] = Opt.none(PubsubTopic),
    exclude: HashSet[PeerId] = default(HashSet[PeerId]),
    deprioritize: HashSet[PeerId] = default(HashSet[PeerId]),
): seq[RemotePeerInfo] =
  ## Returns all peers that support the given protocol (and optionally shard)
  ## outside `exclude`, connected peers first, then unconnected peers, then
  ## peers in `deprioritize` (connected first, then unconnected) as fallback,
  ## each group shuffled randomly. Callers can further filter or pick from this
  ## list.
  var peers = pm.candidatePeers(proto)
  trace "Selecting peers from peerstore",
    protocol = proto, num_peers = peers.len, address = cast[uint](pm.switch.peerStore)

  if shard.isSome() and proto notin pm.exclusivePeers:
    let shardInfo = RelayShard.parse(shard.get()).valueOr:
      trace "Failed to parse shard from pubsub topic", topic = shard.get()
      return @[]

    peers.keepItIf(it.supportsShard(shardInfo.clusterId, shardInfo.shardId))

  shuffle(peers)
  # Order `deprioritize` connected-first too, since callers pick from the front.
  # When all peers failed, retrying a connected peer avoids stalling on a dial.
  var connected, unconnected, deprioritizedConnected, deprioritizedUnconnected:
    seq[RemotePeerInfo]
  for peer in peers:
    if peer.peerId in exclude:
      continue
    let isConnected = pm.switch.isConnected(peer.peerId)
    if peer.peerId in deprioritize:
      if isConnected:
        deprioritizedConnected.add(peer)
      else:
        deprioritizedUnconnected.add(peer)
    elif isConnected:
      connected.add(peer)
    else:
      unconnected.add(peer)
  return connected & unconnected & deprioritizedConnected & deprioritizedUnconnected

proc slotPeer*(pm: PeerManager, proto: string): Opt[RemotePeerInfo] =
  ## The peer in the service slot of `proto`, if any. Relay has no service slot.
  if proto != WakuRelayCodec:
    pm.serviceSlots.withValue(proto, serviceSlot):
      return Opt.some(serviceSlot[])
  return Opt.none(RemotePeerInfo)

proc hasPeers*(pm: PeerManager, proto: string): bool =
  ## True when `selectPeer(proto)` finds a peer.
  if pm.slotPeer(proto).isSome():
    return true
  pm.exclusivePeers.withValue(proto, exclusive):
    return exclusive[].len > 0
  return pm.switch.peerStore.hasPeers(proto)

proc selectPeer*(
    pm: PeerManager,
    proto: string,
    shard: Opt[PubsubTopic] = Opt.none(PubsubTopic),
    exclude: HashSet[PeerId] = default(HashSet[PeerId]),
    deprioritize: HashSet[PeerId] = default(HashSet[PeerId]),
): Opt[RemotePeerInfo] =
  ## Selects a single peer for a given protocol outside `exclude`, checking
  ## service slots first (for non-relay protocols) unless the slot peer is in
  ## `deprioritize`, and falling back to `deprioritize` peers (including a
  ## deprioritized slot peer) if no other peer remains.
  let slotted = pm.slotPeer(proto)
  if slotted.isSome() and slotted.get().peerId notin exclude and
      slotted.get().peerId notin deprioritize:
    trace "Got peer from service slots",
      peerId = slotted.get().peerId, multi = slotted.get().addrs, protocol = proto
    return slotted

  # TODO: proper heuristic here that compares peer scores and selects "best" one. For now the first peer for the given protocol is returned
  let peers = pm.selectPeers(proto, shard, exclude, deprioritize)
  if peers.len > 0:
    trace "Got peer from peerstore",
      peerId = peers[0].peerId, multi = peers[0].addrs, protocol = proto
    return Opt.some(peers[0])

  if slotted.isSome() and slotted.get().peerId notin exclude:
    trace "Got deprioritized peer from service slots",
      peerId = slotted.get().peerId, multi = slotted.get().addrs, protocol = proto
    return slotted

  trace "No peer found for protocol", protocol = proto
  return Opt.none(RemotePeerInfo)

proc setExclusivePeers*(pm: PeerManager, proto: string, peers: seq[RemotePeerInfo]) =
  ## Restricts peer selection for `proto` to `peers` and its service slot.
  ## Discovered peers are no longer selected for it, and the exclusive peers
  ## are selected regardless of the requested shard.
  pm.exclusivePeers[proto] = peers

func isSelectable*(pm: PeerManager, peerId: PeerId, proto: string): bool =
  ## False for a peer outside the exclusive peers and service slot of `proto`.
  pm.exclusivePeers.withValue(proto, exclusive):
    pm.serviceSlots.withValue(proto, slot):
      if slot[].peerId == peerId:
        return true
    return exclusive[].anyIt(it.peerId == peerId)
  return true

# Adds a peer to the service slots, which is a list of peers that are slotted for a given protocol
proc addServicePeer*(pm: PeerManager, remotePeerInfo: RemotePeerInfo, proto: string) =
  # Do not add relay peers
  if proto == WakuRelayCodec:
    debug "Can't add relay peer to service peers slots"
    return

  # Check if the number of service peers has reached the maximum limit
  if pm.serviceSlots.len >= pm.maxServicePeers:
    debug "Maximum number of service peers reached. Cannot add more.",
      peerId = remotePeerInfo.peerId, service = proto
    return

  debug "Adding peer to service slots",
    peerId = remotePeerInfo.peerId, addr = remotePeerInfo.addrs, service = proto
  logos_delivery_service_peers.set(1, labelValues = [codecLabel(proto)])

  # Set peer for service slot
  pm.serviceSlots[proto] = remotePeerInfo

  pm.addPeer(remotePeerInfo)

#~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~#
# Connection Lifecycle Management #
#~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~#

# require pre-connection
proc pruneInRelayConns(pm: PeerManager, amount: int): Future[int] {.async.}

# Connects to a given node. Note that this function uses `connect` and
# does not provide a protocol. Streams for relay (gossipsub) are created
# automatically without the needing to dial.
proc connectPeer*(
    pm: PeerManager,
    peer: RemotePeerInfo,
    dialTimeout = DefaultDialTimeout,
    source = "api",
): Future[bool] {.async.} =
  let peerId = peer.peerId

  var peerStore = pm.switch.peerStore

  # Do not attempt to dial self
  if peerId == pm.switch.peerInfo.peerId:
    return false

  if not peerStore.peerExists(peerId):
    pm.addPeer(peer)

  # A connect to a connected peer is a no-op in the switch, not a dial.
  if pm.switch.isConnected(peerId):
    peerStore[ConnectionBook][peerId] = Connected
    return true

  let failedAttempts = peerStore[NumberFailedConnBook][peerId]
  trace "Connecting to peer",
    wireAddr = peer.addrs, peerId = peerId, failedAttempts = failedAttempts

  var deadline = sleepAsync(dialTimeout)
  let workfut = pm.switch.connect(peerId, peer.addrs)

  # Can't use catch: with .withTimeout() in this case
  let res = catch:
    await workfut or deadline

  let timedOut = not workfut.finished()
  let reasonFailed =
    if timedOut:
      await workfut.cancelAndWait()
      "timed out"
    elif res.isErr():
      res.error.msg
    else:
      if not deadline.finished():
        await deadline.cancelAndWait()

      logos_delivery_peers_dials.inc(labelValues = ["successful"])
      logos_delivery_node_conns_initiated.inc(labelValues = [dialSourceLabel(source)])

      peerStore[NumberFailedConnBook][peerId] = 0
      peerStore[ConnectionBook][peerId] = Connected

      return true

  # The free-form reason goes to the trace above: labels must stay bounded.
  logos_delivery_peers_dials.inc(
    labelValues = [if timedOut: "timed_out" else: "failed"]
  )

  # The peer connected in while our dial was in flight, so it is reachable.
  if pm.switch.isConnected(peerId):
    trace "Dial failed but peer is connected", peerId = peerId, reason = reasonFailed
    peerStore[ConnectionBook][peerId] = Connected
    return true

  peerStore[NumberFailedConnBook][peerId] = peerStore[NumberFailedConnBook][peerId] + 1
  peerStore[LastFailedConnBook][peerId] = Moment.init(getTime().toUnix, Second)
  peerStore[ConnectionBook][peerId] = CannotConnect

  trace "Connecting peer failed",
    peerId = peerId,
    reason = reasonFailed,
    failedAttempts = peerStore[NumberFailedConnBook][peerId]

  return false

proc connectToNodes*(
    pm: PeerManager,
    nodes: seq[string] | seq[RemotePeerInfo],
    dialTimeout = DefaultDialTimeout,
    source = "api",
) {.async.} =
  if nodes.len == 0:
    return

  debug "Dialing multiple peers", numOfPeers = nodes.len, nodes = $nodes

  var futConns: seq[Future[bool]]
  var connectedPeers: seq[RemotePeerInfo]
  for node in nodes:
    let node = parsePeerInfo(node)
    if node.isOk():
      futConns.add(pm.connectPeer(node.value))
      connectedPeers.add(node.value)
    else:
      debug "Couldn't parse node info", error = node.error

  await allFutures(futConns)

  # Filtering successful connectedPeers based on futConns
  let combined = zip(connectedPeers, futConns)
  connectedPeers = combined.filterIt(it[1].read() == true).mapIt(it[0])

  when defined(debugDiscv5):
    let peerIds = connectedPeers.mapIt(it.peerId)
    let origin = connectedPeers.mapIt(it.origin)
    if peerIds.len > 0:
      debug "established connections with found peers",
        peerIds = peerIds.mapIt(shortLog(it)), origin = origin
    else:
      debug "could not connect to new peers", attempted = nodes.len

  debug "Finished dialing multiple peers",
    successfulConns = connectedPeers.len, attempted = nodes.len

proc disconnectNode*(pm: PeerManager, peerId: PeerId) {.async.} =
  await pm.switch.disconnect(peerId)

proc disconnectNode*(pm: PeerManager, peer: RemotePeerInfo) {.async.} =
  let peerId = peer.peerId
  await pm.disconnectNode(peerId)

# Dialing should be used for just protocols that require a stream to write and read
# This shall not be used to dial Relay protocols, since that would create
# unneccesary unused streams.
proc dialPeer(
    pm: PeerManager,
    peerId: PeerID,
    addrs: seq[MultiAddress],
    proto: string,
    dialTimeout = DefaultDialTimeout,
    source = "api",
): Future[Opt[Connection]] {.async.} =
  if peerId == pm.switch.peerInfo.peerId:
    error "could not dial self"
    return Opt.none(Connection)

  if proto == WakuRelayCodec:
    error "dial shall not be used to connect to relays"
    return Opt.none(Connection)

  trace "Dialing peer", wireAddr = addrs, peerId = peerId, proto = proto

  # Dial Peer
  let dialFut = pm.switch.dial(peerId, addrs, proto)

  let res = catch:
    if await dialFut.withTimeout(dialTimeout):
      return Opt.some(dialFut.read())
    else:
      await cancelAndWait(dialFut)

  if res.isErr() and res.error of CancelledError:
    raise res.error

  let reasonFailed = if res.isOk: "timed out" else: res.error.msg

  trace "Dialing peer failed", peerId = peerId, reason = reasonFailed, proto = proto

  return Opt.none(Connection)

proc dialPeer*(
    pm: PeerManager,
    remotePeerInfo: RemotePeerInfo,
    proto: string,
    dialTimeout = DefaultDialTimeout,
    source = "api",
): Future[Opt[Connection]] {.async.} =
  # Dial a given peer and add it to the list of known peers
  # TODO: check peer validity and score before continuing. Limit number of peers to be managed.

  # First add dialed peer info to peer store, if it does not exist yet..
  # TODO: nim libp2p peerstore already adds them
  if not pm.switch.peerStore.hasPeer(remotePeerInfo.peerId, proto):
    trace "Adding newly dialed peer to manager",
      peerId = $remotePeerInfo.peerId, address = $remotePeerInfo.addrs, proto = proto
    pm.addPeer(remotePeerInfo)

  return await pm.dialPeer(
    remotePeerInfo.peerId, remotePeerInfo.addrs, proto, dialTimeout, source
  )

proc dialPeer*(
    pm: PeerManager,
    peerId: PeerID,
    proto: string,
    dialTimeout = DefaultDialTimeout,
    source = "api",
): Future[Opt[Connection]] {.async.} =
  # Dial an existing peer by looking up it's existing addrs in the switch's peerStore
  # TODO: check peer validity and score before continuing. Limit number of peers to be managed.

  let addrs = pm.switch.peerStore[AddressBook][peerId]
  return await pm.dialPeer(peerId, addrs, proto, dialTimeout, source)

proc canBeConnected*(pm: PeerManager, peerId: PeerId): bool =
  # Returns if we can try to connect to this peer, based on past failed attempts
  # It uses an exponential backoff. Each connection attempt makes us
  # wait more before trying again.
  let peerStore = pm.switch.peerStore
  let failedAttempts = peerStore[NumberFailedConnBook][peerId]

  # if it never errored, we can try to connect
  if failedAttempts == 0:
    return true

  # if there are too many failed attempts, do not reconnect
  if failedAttempts >= pm.maxFailedAttempts:
    return false

  # If it errored we wait an exponential backoff from last connection
  # the more failed attempts, the greater the backoff since last attempt
  let now = Moment.init(getTime().toUnix, Second)
  let lastFailed = peerStore[LastFailedConnBook][peerId]
  let backoff =
    calculateBackoff(pm.initialBackoffInSec, pm.backoffFactor, failedAttempts)

  return now >= (lastFailed + backoff)

proc connectedPeers*(
    pm: PeerManager, protocol: string = ""
): (seq[PeerId], seq[PeerId]) =
  ## Returns the PeerIds of peers with an active socket connection.
  ## If a protocol is specified, it returns peers that currently have one
  ## or more active logical streams for that protocol.

  var inPeers: seq[PeerId]
  var outPeers: seq[PeerId]

  for peerId, muxers in pm.switch.connManager.getConnections():
    let used = muxers.filterIt(
      protocol.len == 0 or it.getStreams().anyIt(it.protocol == protocol)
    )
    # A peer can have two connections, and it counts once for each direction.
    if used.anyIt(it.connection.transportDir == Direction.In):
      inPeers.add(peerId)
    if used.anyIt(it.connection.transportDir == Direction.Out):
      outPeers.add(peerId)

  return (inPeers, outPeers)

proc connectedSince*(pm: PeerManager, peerId: PeerId): Opt[Moment] =
  pm.joinedAt.withValue(peerId, joined):
    return Opt.some(joined[])
  return Opt.none(Moment)

proc evictPeer*(pm: PeerManager, peerId: PeerId) {.async.} =
  ## Policy-based eviction (relay-peer limit, IP colocation, pruning).
  ## Skips the disconnect when the peer has an in-flight store request to
  ## avoid aborting active store requests.
  if pm.hasActiveStoreRequest(peerId):
    trace "skipping peer eviction: active store request", peerId = peerId
    return
  await pm.switch.disconnect(peerId)

proc capablePeers*(pm: PeerManager, protocol: string): (seq[PeerId], seq[PeerId]) =
  ## Returns the PeerIds of peers with an active socket connection.
  ## If a protocol is specified, it returns peers that have identified
  ## themselves as supporting the protocol.

  var inPeers: seq[PeerId]
  var outPeers: seq[PeerId]

  for peerId, muxers in pm.switch.connManager.getConnections():
    # filter out peers that don't have the capability registered in the peer store
    if pm.switch.peerStore.hasPeer(peerId, protocol):
      # A peer can have two connections, and it counts once for each direction.
      if muxers.anyIt(it.connection.transportDir == Direction.In):
        inPeers.add(peerId)
      if muxers.anyIt(it.connection.transportDir == Direction.Out):
        outPeers.add(peerId)

  return (inPeers, outPeers)

func uniquePeersCount(inOut: (seq[PeerId], seq[PeerId])): int =
  let (inPeers, outPeers) = inOut
  return (inPeers & outPeers).toHashSet().len

proc getSelectablePeersCount*(pm: PeerManager, protocol: string): int =
  ## Like `getCapablePeersCount`, counting only the peers `selectPeer` may pick.
  let (inPeers, outPeers) = pm.capablePeers(protocol)
  return (
    inPeers.filterIt(pm.isSelectable(it, protocol)),
    outPeers.filterIt(pm.isSelectable(it, protocol)),
  ).uniquePeersCount()

proc getConnectedPeersCount*(pm: PeerManager, protocol: string): int =
  ## Returns the total number of unique connected peers (inbound + outbound)
  ## with active streams for a specific protocol.
  return pm.connectedPeers(protocol).uniquePeersCount()

proc getCapablePeersCount*(pm: PeerManager, protocol: string): int =
  ## Returns the total number of unique connected peers (inbound + outbound)
  ## who have identified themselves as supporting the given protocol.
  return pm.capablePeers(protocol).uniquePeersCount()

proc getPeersForShard*(pm: PeerManager, protocolId: string, shard: PubsubTopic): int =
  let (inPeers, outPeers) = pm.connectedPeers(protocolId)
  let connectedProtocolPeers = (inPeers & outPeers).toHashSet()
  if connectedProtocolPeers.len == 0:
    return 0

  let shardInfo = RelayShard.parse(shard).valueOr:
    # count raw peers of the given protocol if for some reason we can't get
    # a shard mapping out of the gossipsub topic string.
    return connectedProtocolPeers.len

  var shardPeers = 0
  for peerId in connectedProtocolPeers:
    if pm.switch.peerStore.hasShard(peerId, shardInfo.clusterId, shardInfo.shardId):
      shardPeers.inc()

  return shardPeers

proc disconnectAllPeers*(pm: PeerManager) {.async.} =
  let (inPeerIds, outPeerIds) = pm.connectedPeers()
  let connectedPeers = deduplicate(concat(inPeerIds, outPeerIds))

  let futs = connectedPeers.mapIt(pm.disconnectNode(it))
  await allFutures(futs)

proc isGoWaku*(pm: PeerManager, peerId: PeerId): bool =
  ## go-waku light clients close push streams after each message.
  if not pm.switch.peerStore[AgentBook].contains(peerId):
    return false
  return pm.switch.peerStore[AgentBook][peerId].toLowerAscii().contains("go-waku")

proc getStreamByPeerIdAndProtocol*(
    pm: PeerManager, peerId: PeerId, protocol: string
): Future[Result[Connection, string]] {.async.} =
  ## Establishes a new stream to the given peer and protocol or returns the existing stream, if any.
  ## Notice that the "Connection" type represents a stream within a transport connection
  ## (we will need to adapt this term.)

  let peerIdsMuxers: Table[PeerId, seq[Muxer]] = pm.switch.connManager.getConnections()
  if not peerIdsMuxers.contains(peerId):
    return err("peerId not found in connManager: " & $peerId)

  let muxers = peerIdsMuxers[peerId]

  var streams = newSeq[Connection](0)
  for m in muxers:
    for s in m.getStreams():
      ## getStreams is defined in nim-libp2p
      streams.add(s)

  ## Try to get the opened streams for the given protocol
  let streamsOfInterest = streams.filterIt(
    it.protocol == protocol and not LPStream(it).isClosed and
      not LPStream(it).isClosedRemotely
  )

  if streamsOfInterest.len > 0:
    ## In theory there should be one stream per protocol. Then we just pick up the 1st
    return ok(streamsOfInterest[0])

  ## There isn't still a stream. Let's dial to create one
  let streamRes = await pm.dialPeer(peerId, protocol)
  if streamRes.isNone():
    return err("getStreamByPeerIdProto no connection to peer: " & $peerId)

  return ok(streamRes.get())

proc connectDirectly(pm: PeerManager, peers: seq[RemotePeerInfo]) {.async.} =
  ## Dials only the direct addresses of `peers`.
  ## GossipSub quickly uses all the data of a circuit, so it would dial again and again.
  for peer in peers:
    # A peer behind NAT can also have a private address, which Identify gives.
    peer.addrs.keepItIf(it.isDirectAddress())
  await pm.connectToNodes(peers)

proc connectToRelayPeers*(pm: PeerManager) {.async.} =
  # only attempt if current node is online
  if not pm.online:
    debug "connectToRelayPeers: won't attempt new connections - node is offline"
    return

  var (inRelayPeers, outRelayPeers) = pm.connectedPeers(WakuRelayCodec)
  let totalRelayPeers = (inRelayPeers, outRelayPeers).uniquePeersCount()

  # Read before pruning, so that the list holds no peer that this call evicts
  let notConnectedPeers = pm.switch.peerStore.getDisconnectedPeers()

  var outsideBackoffPeers = notConnectedPeers.filterIt(
    pm.canBeConnected(it.peerId) and pm.switch.peerStore.hasDirectAddress(it.peerId)
  )

  let evicted = await pm.pruneInRelayConns(inRelayPeers.len - pm.inRelayPeersTarget)

  # Slots under the relay peer limit, with the ones that pruning frees
  let freeRelaySlots = pm.maxRelayPeers - totalRelayPeers + evicted
  if outRelayPeers.len >= pm.outRelayPeersTarget or freeRelaySlots <= 0:
    return

  shuffle(outsideBackoffPeers)

  var index = 0
  var numPendingConnReqs = min(
    outsideBackoffPeers.len,
    min(pm.outRelayPeersTarget - outRelayPeers.len, freeRelaySlots),
  ) ## number of outstanding connection requests

  while numPendingConnReqs > 0 and outRelayPeers.len < pm.outRelayPeersTarget:
    let numPeersToConnect = min(numPendingConnReqs, MaxParallelDials)
    await pm.connectDirectly(outsideBackoffPeers[index ..< (index + numPeersToConnect)])

    (inRelayPeers, outRelayPeers) = pm.connectedPeers(WakuRelayCodec)

    index += numPeersToConnect
    numPendingConnReqs -= numPeersToConnect

proc reconnectPeers*(
    pm: PeerManager, proto: string, backoffTime: chronos.Duration = chronos.seconds(0)
) {.async.} =
  ## Reconnect to peers registered for this protocol. This will update connectedness.
  ## Especially useful to resume connections from persistent storage after a restart.
  ## A relay peer gets no dial over a relay route, as in `connectToRelayPeers`.

  debug "Reconnecting peers", proto = proto

  # Only reconnect peers that come from persistent storage (Cache). Freshly
  # discovered peers must not be delayed by the reconnect backoff: they are
  # connected right away by the relay connectivity loop. Rediscovered peers get
  # their origin overridden by addPeer, so they naturally drop out of this set.
  var peersToReconnect = pm.switch.peerStore.getPeersByProtocol(proto).filterIt(
      it.origin == Cache and it.connectedness != CannotConnect
    )
  if proto == WakuRelayCodec:
    peersToReconnect.keepItIf(pm.switch.peerStore.hasDirectAddress(it.peerId))

  if peersToReconnect.len == 0:
    return

  # We disconnected recently and still need to wait a backoff period before
  # reconnecting. The wait is shared across all peers rather than applied once
  # per peer, so reconnection can't stall behind a slow/unreachable peer and
  # keep the node from taking on freshly discovered ones.
  if backoffTime > ZeroDuration:
    debug "Backing off before reconnect", backoffTime = backoffTime
    await sleepAsync(backoffTime)

  # Dial all reconnectable peers in parallel; a single slow dial must not delay
  # the rest.
  if proto == WakuRelayCodec:
    await allFutures(peersToReconnect.mapIt(pm.connectDirectly(@[it])))
  else:
    await allFutures(peersToReconnect.mapIt(pm.connectToNodes(@[it])))

proc getNumStreams*(pm: PeerManager, protocol: string): (int, int) =
  var
    numStreamsIn = 0
    numStreamsOut = 0
  for peerId, muxers in pm.switch.connManager.getConnections():
    for peerConn in muxers:
      for stream in peerConn.getStreams():
        if stream.protocol == protocol:
          if stream.dir == Direction.In:
            numStreamsIn += 1
          elif stream.dir == Direction.Out:
            numStreamsOut += 1
  return (numStreamsIn, numStreamsOut)

type ObservedIp = tuple[ip, group: string]

const IdentifyProbeMaxBytes = 64 * 1024

func ipGroup(observed: MultiAddress): string =
  ## One IPv4 address or one IPv6 /56, because one host can hold a full /56.
  let ip = observed.getIp().valueOr:
    return observed.getHostname()
  return ip.networkGroup()

proc observedIps(pm: PeerManager, peerId: PeerId): seq[ObservedIp] =
  ## The IP address and network group of each connection to `peerId`.
  ## A relayed connection has none.
  var ips: seq[ObservedIp]
  for muxer in pm.switch.connManager.getConnections(peerId).valueOr(@[]):
    if muxer.connection.closed() or muxer in pm.closingInbound:
      continue
    let observed = muxer.connection.observedAddr.valueOr:
      continue
    ips.add((ip: observed.getHostname(), group: observed.ipGroup()))
  return ips

proc getPeerIp(pm: PeerManager, peerId: PeerId): Opt[ObservedIp] =
  let ips = pm.observedIps(peerId)
  if ips.len == 0:
    return Opt.none(ObservedIp)
  return Opt.some(ips[0])

#~~~~~~~~~~~~~~~~~#
# Event Handling  #
#~~~~~~~~~~~~~~~~~#

proc connsNewestFirst(pm: PeerManager, peerId: PeerId): seq[Muxer] =
  ## The connections to `peerId`, with the one that opened last at the front.
  proc byOpening(a, b: Muxer): int =
    cmp(a.connection.openedAt, b.connection.openedAt)

  return pm.switch.connManager.getConnections(peerId).valueOr(@[]).reversed().sorted(
      byOpening, SortOrder.Descending
    )

proc probeConn(
    pm: PeerManager, muxer: Muxer
) {.async: (raises: [CancelledError, LPError]).} =
  ## Reads Identify directly on `muxer` so AddressManager keeps the newer observation.
  let stream = await pm.switch.dialer.dialOn(muxer, @[IdentifyCodec])
  var answered = false
  try:
    let msg = await stream.readLp(IdentifyProbeMaxBytes)
    if msg.len == 0:
      raise newException(LPStreamEOFError, "empty identify response")
    answered = true
  finally:
    if answered:
      await noCancel stream.closeWithEofOrReset()
    else:
      await noCancel stream.reset()

proc carriesStoreRequest(pm: PeerManager, peerId: PeerId, muxer: Muxer): bool =
  ## A Store answer can fill a circuit for longer than `connProbeTimeout`.
  ## The Identify answer waits behind it, so a probe cannot show a dead connection.
  return muxer.connection.isRelayed() and pm.hasActiveStoreRequest(peerId)

proc closeDeadConns(pm: PeerManager, peerId: PeerId) {.async: (raises: []).} =
  ## Closes each older connection to `peerId` that does not answer Identify.
  ## A TCP connection can stay open for minutes after the peer changed its network.
  ## libp2p opens the streams of this node on the oldest connection.
  try:
    let conns = pm.connsNewestFirst(peerId)
    for i in 1 ..< conns.len:
      let muxer = conns[i]
      if pm.carriesStoreRequest(peerId, muxer):
        continue
      let probe = pm.probeConn(muxer)
      try:
        let finished = await probe.join().withTimeout(pm.connProbeTimeout)
        if finished and probe.completed():
          continue
        # The newer connection can be gone, because an AutoNAT dial-back is short.
        # A Store request can start during the probe.
        if pm.connsNewestFirst(peerId).find(muxer) > 0 and
            not pm.carriesStoreRequest(peerId, muxer):
          debug "Closing an older connection that does not answer",
            peerId = shortLog(peerId)
          # A full socket buffer also delays probe exit, so close the connection first.
          await muxer.connection.close()
      finally:
        if not probe.finished():
          await noCancel probe.cancelAndWait()
  except CancelledError:
    return

proc scheduleCloseDeadConns(pm: PeerManager, peerId: PeerId) =
  if pm.switch.isStopping() or peerId in pm.connProbes:
    return
  if pm.switch.connManager.getConnections(peerId).valueOr(@[]).len <= 1:
    return
  let probe = pm.closeDeadConns(peerId)
  if not probe.finished():
    pm.connProbes[peerId] = probe
    probe.addCallback(
      proc(_: pointer) {.gcsafe, raises: [].} =
        if pm.connProbes.getOrDefault(peerId) == probe:
          pm.connProbes.del(peerId)
    )
  asyncSpawn probe

proc requestMetadata(
    pm: PeerManager, peerId: PeerId
): Future[Result[WakuMetadataResponse, string]] {.async: (raises: [CancelledError]).} =
  ## Asks on the newest connection first, because an older one can be dead.
  ## Asks on the next one when that fails, because an AutoNAT dial-back closes early.
  var reason = "no connection to the peer"
  for muxer in pm.connsNewestFirst(peerId):
    let stream =
      try:
        await pm.switch.dialer.dialOn(muxer, @[WakuMetadataCodec])
      except CancelledError as e:
        raise e
      except DialFailedError as e:
        reason = "dial failed: " & e.msg
        continue
    let response = await pm.wakuMetadata.request(stream)
    if response.isOk():
      return response
    reason = "waku metadata request failed: " & response.error
  return err(reason)

proc refreshPeerMetadata(
    pm: PeerManager, peerId: PeerId
): Future[bool] {.async: (raises: [CancelledError]).} =
  let response = await pm.requestMetadata(peerId)

  var reason: string
  block guardClauses:
    let metadata = response.valueOr:
      reason = error
      break guardClauses

    let clusterId = metadata.clusterId.valueOr:
      reason = "empty cluster-id reported"
      break guardClauses

    if pm.wakuMetadata.clusterId != clusterId:
      reason =
        "different clusterId reported: " & $pm.wakuMetadata.clusterId & " vs " &
        $clusterId
      break guardClauses

    # Store the shard information from metadata in the peer store
    if pm.switch.peerStore.peerExists(peerId):
      let shards = metadata.shards.mapIt(it.uint16)
      pm.switch.peerStore.setShardInfo(peerId, shards)

    # TODO: should only trigger an event if metadata actually changed
    #       should include the shard subscription delta in the event when
    #         it is a MetadataUpdated event
    WakuPeerEvent.emit(pm.brokerCtx, peerId, WakuPeerEventKind.EventMetadataUpdated)
    return true

  debug "Disconnecting from peer", peerId = peerId, reason = reason
  asyncSpawn(pm.switch.disconnect(peerId))
  pm.switch.peerStore.delete(peerId)
  return false

const BaseLibp2pProtocols = @[
  IdentifyCodec,
  IdentifyPushCodec,
  PingCodec,
  AutonatCodec,
  $AutonatV2Codec.DialRequest,
  $AutonatV2Codec.DialBack,
  DcutrCodec,
]
  ## Control-plane libp2p protocols ignored when checking active non-relay work.
  ## Excludes HOP and STOP so open forwarded circuits keep a connection alive.

const ConnectivityOnlyProtocols =
  BaseLibp2pProtocols &
  @[RelayV1Codec, RelayV2StopCodec, RelayV2HopCodec]
    ## Protocols that carry no Waku app capability for inbound metadata filtering.

proc sharesAppProtocol(pm: PeerManager, peerId: PeerId): bool =
  ## Whether both sides mount a protocol that is not in `ConnectivityOnlyProtocols`.
  for proto in pm.switch.peerStore[ProtoBook][peerId]:
    if proto in ConnectivityOnlyProtocols:
      continue
    for holder in pm.switch.ms.handlers:
      if proto in holder.protos or (not holder.match.isNil() and holder.match(proto)):
        return true
  return false

proc hasOutboundConnection(pm: PeerManager, peerId: PeerId): bool =
  ## A peer we dialled was chosen for a protocol we may only consume as a client
  ## (e.g. circuit relay hop), which none of our handlers would match.
  for muxer in pm.switch.connManager.getConnections().getOrDefault(peerId):
    if muxer.connection.transportDir == Direction.Out:
      return true
  return false

proc onPeerIdentified(pm: PeerManager, peerId: PeerId): Future[bool] {.async.} =
  ## Peers that advertise waku metadata are checked for cluster membership.
  ## Any other peer is kept while it speaks a protocol we also run (e.g.
  ## kademlia service discovery, mix) or we dialled it. An inbound peer that
  ## shares nothing would only hold a connection slot, and nothing else ever
  ## prunes it.
  if pm.wakuMetadata.isNil():
    return true
  if WakuMetadataCodec in pm.switch.peerStore[ProtoBook][peerId]:
    return await pm.refreshPeerMetadata(peerId)
  if pm.sharesAppProtocol(peerId) or pm.hasOutboundConnection(peerId):
    return true
  debug "Disconnecting from peer",
    peerId = peerId,
    reason = "no protocol in common",
    protocols = pm.switch.peerStore[ProtoBook][peerId]
  asyncSpawn(pm.switch.disconnect(peerId))
  pm.switch.peerStore.delete(peerId)
  return false

proc reportColocationLimitExceeded(
    pm: PeerManager, ip: string, peersBehindIp: int, prunedPeers: seq[PeerId]
) =
  EventNodeError.emit(
    pm.brokerCtx,
    NodeErrorKind.IpColocationLimitExceeded,
    "more peers share an IP than the ip colocation limit allows: " & ip,
    @[
      ("ip", ip),
      ("peersBehindIp", $peersBehindIp),
      ("colocationLimit", $pm.colocationLimit),
      ("prunedPeers", prunedPeers.mapIt($it).join(",")),
    ],
  )

func recordedIpFor(pm: PeerManager, peerId: PeerId): Opt[string] =
  for ip, peerIds in pm.ipTable.pairs:
    if peerId in peerIds:
      return Opt.some(ip)
  return Opt.none(string)

proc removeRecordedIp(pm: PeerManager, peerId: PeerId) =
  let ip = pm.recordedIpFor(peerId).valueOr:
    return
  var empty = false
  pm.ipTable.withValue(ip, peerIds):
    peerIds[] = peerIds[].filterIt(it != peerId)
    empty = peerIds[].len == 0
  if empty:
    pm.ipTable.del(ip)

proc disconnectColocatedPeer(pm: PeerManager, peerId: PeerId) {.async: (raises: []).} =
  ## Unconditionally disconnects an excess newcomer that cannot be skipped for Store.
  try:
    await pm.switch.disconnect(peerId)
  except CancelledError:
    return

proc recordPeerIp(pm: PeerManager, peerId: PeerId) =
  # Reconcile IP colocation once per peer, including relayed to direct upgrades.
  if pm.recordedIpFor(peerId).isSome():
    return
  let observed = pm.getPeerIp(peerId).valueOr:
    return
  pm.ipTable.mgetOrPut(observed.group, newSeq[PeerId]()).add(peerId)

  # in theory this should always be one, but just in case
  let peersBehindIp = pm.ipTable.getOrDefault(observed.group)

  # The limit also applies to a peer that holds a circuit relay reservation.
  # Otherwise one IP address could hold all the reservations.
  # pm.colocationLimit == 0 disables the ip colocation limit
  if pm.colocationLimit != 0 and peersBehindIp.len > pm.colocationLimit:
    # A reservation ends with its connection, so the relays go last.
    let excess = peersBehindIp.len - pm.colocationLimit
    let evictable = peersBehindIp.filterIt(not pm.hasActiveStoreRequest(it))
    let candidates =
      evictable.filterIt(not pm.isCircuitRelayProtected(it)) &
      evictable.filterIt(pm.isCircuitRelayProtected(it))
    var prunedPeers = candidates[0 ..< min(excess, candidates.len)]
    for prunedPeerId in prunedPeers:
      debug "Pruning connection due to ip colocation",
        peerId = shortLog(prunedPeerId), ip = observed.ip, group = observed.group
      asyncSpawn(pm.evictPeer(prunedPeerId))
      pm.switch.peerStore.delete(prunedPeerId)
    if prunedPeers.len < excess and peerId notin prunedPeers:
      # Never let active-Store streams bypass colocationLimit on a single IP.
      debug "Disconnecting excess peer due to ip colocation",
        peerId = shortLog(peerId), ip = observed.ip, group = observed.group
      prunedPeers.add(peerId)
      asyncSpawn(pm.disconnectColocatedPeer(peerId))
      pm.switch.peerStore.delete(peerId)
    if prunedPeers.len > 0:
      pm.reportColocationLimitExceeded(observed.group, peersBehindIp.len, prunedPeers)

proc reconcilePeerIp(pm: PeerManager, peerId: PeerId) =
  ## Drops a stale recorded IP when one of a peer's connections closes.
  if not pm.switch.isConnected(peerId):
    return
  let recorded = pm.recordedIpFor(peerId).valueOr:
    pm.recordPeerIp(peerId)
    return
  if recorded in pm.observedIps(peerId).mapIt(it.group):
    return
  pm.removeRecordedIp(peerId)
  pm.recordPeerIp(peerId)

proc resetClosedMuxerStreams(muxer: Muxer) {.async: (raises: []).} =
  ## Resets streams opened on a closed Yamux muxer by post-storeMuxer Identify.
  for _ in 0 ..< 8:
    await noCancel stepsAsync(1)
    for stream in muxer.getStreams():
      await noCancel stream.reset()

proc hasStoredPeerRecord(peerStore: PeerStore, peerId: PeerId): bool =
  return
    peerStore.peerExists(peerId) or peerStore[LastSeenOutboundBook][peerId].isSome() or
    peerId in peerStore[ENRBook].book or peerId in peerStore[ProtoBook].book or
    peerId in peerStore[KeyBook].book or peerId in peerStore[SourceBook].book or
    peerId in peerStore[MixRecordSeqBook].book or
    peerId in peerStore[ServiceRecordSeqBook].book

proc enforceInboundHeadroom(
    pm: PeerManager, peerId: PeerId
) {.async: (raises: [CancelledError]).} =
  ## Keeps `outboundReserve` slots free for outbound dials and AutoNAT on 2.5.2.
  # TODO: workaround until nim-libp2p adds `outboundReserve` to `ConnectionLimits`.
  let reserve = outboundReserve(pm.maxConnections)
  if reserve == 0 or pm.isProtected(peerId) or pm.hasOutboundConnection(peerId):
    return
  # Close only the newest incoming connection of this peer.
  # Established peers, hop reservation holders, and upgrades stay untouched.
  let conns = pm.connsNewestFirst(peerId)
  if conns.len == 0:
    return
  let newest = conns[0]
  if newest.connection.transportDir != Direction.In or newest.connection.closed() or
      newest in pm.closingInbound:
    return
  # Allow direct DCUtR upgrade from a peer that already holds a relayed connection.
  if not newest.connection.isRelayed() and conns.len > 1 and
      conns[1 .. ^1].anyIt(it.connection.isRelayed() and not it.connection.closed()):
    return
  let inboundLimit = pm.maxConnections - reserve
  let minFreeSlots = min(reserve, MinAutoNatHeadroom)
  var inboundCount = 0
  for p, muxers in pm.switch.connManager.getConnections():
    if pm.hasOutboundConnection(p):
      continue
    for muxer in muxers:
      if muxer.connection.transportDir == Direction.In and not muxer.connection.closed() and
          muxer notin pm.closingInbound:
        inboundCount.inc()
  let freeSlots = pm.switch.connManager.availableSlots(Direction.In)
  if inboundCount <= inboundLimit and freeSlots >= minFreeSlots:
    return
  debug "Closing incoming connection: outbound slot reserve reached",
    peerId = shortLog(peerId),
    inboundCount = inboundCount,
    inboundLimit = inboundLimit,
    freeSlots = freeSlots
  pm.closingInbound.add(newest)
  defer:
    let idx = pm.closingInbound.find(newest)
    if idx >= 0:
      pm.closingInbound.delete(idx)
  let knownInStore = pm.switch.peerStore.hasStoredPeerRecord(peerId)
  await newest.connection.close()
  # Synchronous QUIC closes only queue ConnManager.onClose, so yield until removed.
  for _ in 0 ..< 8:
    if newest notin pm.switch.connManager:
      break
    await stepsAsync(1)
  if not knownInStore and not pm.switch.isConnected(peerId):
    # Drop unknown newcomers from peerStore.toClean so floods keep known peers.
    pm.switch.peerStore.delete(peerId)
  asyncSpawn resetClosedMuxerStreams(newest)

# called when a peer i) first connects to us ii) disconnects all connections from us
proc onPeerEvent(pm: PeerManager, peerId: PeerId, event: PeerEvent) {.async.} =
  var peerStore = pm.switch.peerStore
  var direction: PeerDirection
  var connectedness: Connectedness
  var recordIp = true

  case event.kind
  of PeerEventKind.Joined:
    direction = if event.initiator: Outbound else: Inbound
    connectedness = Connected
    pm.joinedAt[peerId] = Moment.now()

    WakuPeerEvent.emit(pm.brokerCtx, peerId, WakuPeerEventKind.EventConnected)

    if not pm.onConnectionChange.isNil():
      # we don't want to await for the callback to finish
      asyncSpawn pm.onConnectionChange(peerId, Joined)
  of PeerEventKind.Left:
    direction = UnknownDirection
    connectedness = CanConnect
    pm.joinedAt.del(peerId)

    # note we cant access the peerId ip here as the connection was already closed
    pm.removeRecordedIp(peerId)

    WakuPeerEvent.emit(pm.brokerCtx, peerId, WakuPeerEventKind.EventDisconnected)

    if not pm.onConnectionChange.isNil():
      # we don't want to await for the callback to finish
      asyncSpawn pm.onConnectionChange(peerId, Left)
  of PeerEventKind.Identified:
    debug "Event identified", peerId = shortLog(peerId)

    WakuPeerEvent.emit(pm.brokerCtx, peerId, WakuPeerEventKind.EventIdentified)

    pm.scheduleCloseDeadConns(peerId)
    recordIp = await pm.onPeerIdentified(peerId)

  if event.kind != PeerEventKind.Identified:
    # Identified changes the protocol book only.
    peerStore[ConnectionBook][peerId] = connectedness
    peerStore[DirectionBook][peerId] = direction

  if not pm.storage.isNil:
    var remotePeerInfo = peerStore.getPeer(peerId)

    if event.kind == PeerEventKind.Left:
      remotePeerInfo.disconnectTime = getTime().toUnix

    pm.storage.insertOrReplace(remotePeerInfo)

  if recordIp and event.kind in {PeerEventKind.Joined, PeerEventKind.Identified}:
    # The colocation limit can close a peer here, and `Left` then runs in this call.
    # Relayed peers gain an observed IP only after a direct upgrade triggers Identified.
    # So this comes after the state, events, and storage of the peer.
    pm.recordPeerIp(peerId)

#~~~~~~~~~~~~~~~~~#
# Metrics Logging #
#~~~~~~~~~~~~~~~~~#

proc logAndMetrics(pm: PeerManager) {.async.} =
  heartbeat "Scheduling log and metrics run", LogAndMetricsInterval:
    var peerStore = pm.switch.peerStore
    # log metrics
    let (inRelayPeers, outRelayPeers) = pm.connectedPeers(WakuRelayCodec)
    let notConnectedPeers =
      peerStore.getDisconnectedPeers().mapIt(RemotePeerInfo.init(it.peerId, it.addrs))
    let outsideBackoffPeers = notConnectedPeers.filterIt(pm.canBeConnected(it.peerId))
    let connections = pm.switch.connManager.getConnections()
    let totalConnections = sum(toSeq(connections.values).mapIt(it.len))

    info "Relay peer connections",
      inRelayConns = $inRelayPeers.len & "/" & $pm.inRelayPeersTarget,
      outRelayConns = $outRelayPeers.len & "/" & $pm.outRelayPeersTarget,
      totalConnections = $totalConnections & "/" & $pm.maxConnections,
      notConnectedPeers = notConnectedPeers.len,
      outsideBackoffPeers = outsideBackoffPeers.len

    # update prometheus metrics
    for proto in peerStore.getWakuProtos():
      let (protoConnsIn, protoConnsOut) = pm.connectedPeers(proto)
      let (protoStreamsIn, protoStreamsOut) = pm.getNumStreams(proto)
      logos_delivery_connected_peers.set(
        protoConnsIn.len.float64,
        labelValues = [enumLabel(Direction.In), codecLabel(proto)],
      )
      logos_delivery_connected_peers.set(
        protoConnsOut.len.float64,
        labelValues = [enumLabel(Direction.Out), codecLabel(proto)],
      )
      logos_delivery_streams_peers.set(
        protoStreamsIn.float64,
        labelValues = [enumLabel(Direction.In), codecLabel(proto)],
      )
      logos_delivery_streams_peers.set(
        protoStreamsOut.float64,
        labelValues = [enumLabel(Direction.Out), codecLabel(proto)],
      )

    var agentCounts = initTable[string, int]()
    var connectedPeerIds: HashSet[PeerId]
    for peerId, muxers in connections:
      connectedPeerIds.incl(peerId)
      if peerStore[AgentBook].contains(peerId):
        let agent = agentLabel(peerStore[AgentBook][peerId])
        agentCounts[agent] = agentCounts.getOrDefault(agent, 0) + 1
    for agent, count in agentCounts:
      logos_delivery_connected_peers_per_agent.set(
        count.float64, labelValues = [agentLabel(agent)]
      )

    for shard in pm.getShards().items:
      # peers known for this shard
      let shardPeers =
        peerStore.getPeersByShard(uint16(pm.wakuMetadata.clusterId), shard)

      # keep only those that are physically connected right now
      let connectedInShard = shardPeers.filterIt(connectedPeerIds.contains(it.peerId))

      logos_delivery_connected_peers_per_shard.set(
        connectedInShard.len.float64,
        labelValues = [pm.metricTopics.shardIdLabel(shard)],
      )

proc getOnlineStateObserver*(pm: PeerManager): OnOnlineStateChange =
  return proc(online: bool) {.gcsafe, raises: [].} =
    pm.online = online

#~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~#
# Pruning and Maintenance (Stale Peers Management)    #
#~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~#

proc localRelayShards(pm: PeerManager): Opt[RelayShards] =
  if pm.getShards.isNil() or pm.wakuMetadata.isNil() or
      pm.wakuMetadata.clusterId > high(uint16).uint32:
    return Opt.none(RelayShards)
  let shardIds = pm.getShards().deduplicate()
  if shardIds.len == 0:
    return Opt.none(RelayShards)
  Opt.some(
    RelayShards(clusterId: uint16(pm.wakuMetadata.clusterId), shardIds: shardIds)
  )

type
  RelayCandidate = object
    ## Disconnected relay peer and the local shard indices it can serve.
    peerId: PeerId
    shardIndices: seq[int] ## Indices into `OutboundRelayPlan.shardCounts`.

  OutboundRelayPlan = object
    ## Pre-prune snapshot of per-shard outbound counts and relay candidates.
    shardShare: int
      ## Equal outbound target per shard (`outRelayPeersTarget div shards`).
    shardCounts: seq[int] ## Connected outbound relay peers per shuffled local shard.
    shardCandidates: seq[seq[int]]
      ## Indices into `candidates` for each shuffled local shard.
    candidates: seq[RelayCandidate]
      ## Unique disconnected relay peers serving at least one local shard.

proc matchShardIndices(
    typedEnr: Opt[TypedRecord],
    known: openArray[uint16],
    clusterId: uint16,
    shardToIdx: Table[uint16, int],
): seq[int] =
  ## Maps a peer's decoded ENR and stored shard books to local shard indices.
  var matched: seq[int]
  # Collect unique local shard indices from the ENR first, then stored shard books.
  if typedEnr.isSome():
    let rs = typedEnr.get().relaySharding()
    if rs.isSome() and rs.get().clusterId == clusterId:
      for shard in rs.get().shardIds:
        # Match `containsShard` by ignoring out-of-range ENR shard ids.
        if shard <= MaxShardIndex:
          let idx = shardToIdx.getOrDefault(shard, -1)
          if idx >= 0 and idx notin matched:
            matched.add(idx)
  for shard in known:
    let idx = shardToIdx.getOrDefault(shard, -1)
    if idx >= 0 and idx notin matched:
      matched.add(idx)
  return matched

proc addCandidate(plan: var OutboundRelayPlan, peerId: PeerId, shardIndices: seq[int]) =
  ## Indexes the peer under each local shard it serves; ignores it if there is none.
  if shardIndices.len == 0:
    return
  let candIdx = plan.candidates.len
  plan.candidates.add(RelayCandidate(peerId: peerId, shardIndices: shardIndices))
  for idx in shardIndices:
    plan.shardCandidates[idx].add(candIdx)

proc isDialable(pm: PeerManager, peerId: PeerId): bool =
  ## Whether the peer is another node, not connected and out of backoff.
  ## It must also have a direct address, as `connectDirectly` needs.
  return
    peerId != pm.switch.peerInfo.peerId and not pm.switch.isConnected(peerId) and
    pm.canBeConnected(peerId) and pm.switch.peerStore.hasDirectAddress(peerId)

proc collectOutboundCandidates(
    pm: PeerManager, local: RelayShards, outRelayPeers: openArray[PeerId]
): Opt[OutboundRelayPlan] =
  ## Counts outbound peers per shard and scans `ENRBook` and `ProtoBook` once each
  ## for dialable relay peers.
  let
    peerStore = pm.switch.peerStore
    clusterId = local.clusterId
  var shuffledShards = local.shardIds
  # Shuffle shard order so equal-count ties do not favor lower shard ids.
  shuffle(shuffledShards)

  # Map each shard id to its shuffled slot index for O(1) lookup per peer.
  var shardToIdx = initTable[uint16, int](shuffledShards.len)
  for i, shard in shuffledShards:
    shardToIdx[shard] = i

  var plan = OutboundRelayPlan(
    shardShare: pm.outRelayPeersTarget div shuffledShards.len,
    shardCounts: newSeq[int](shuffledShards.len),
    shardCandidates: newSeq[seq[int]](shuffledShards.len),
  )

  # Count connected outbound peers across all local shards in one pass per peer.
  for peerId in outRelayPeers:
    var typedEnr = Opt.none(TypedRecord)
    peerStore[ENRBook].book.withValue(peerId, rec):
      typedEnr = rec[].toTyped().optValue()
    for idx in matchShardIndices(
      typedEnr, peerStore.knownShards(peerId), clusterId, shardToIdx
    ):
      plan.shardCounts[idx].inc()

  # Skip candidate scan when at target and every local shard meets its share.
  if outRelayPeers.len >= pm.outRelayPeersTarget and
      plan.shardCounts.allIt(it >= plan.shardShare):
    return Opt.none(OutboundRelayPlan)

  # Peers with an ENR: its capabilities tell whether they relay.
  for peerId, enrRecord in peerStore[ENRBook].book.pairs:
    if not pm.isDialable(peerId):
      continue
    let typedEnr = enrRecord.toTyped().optValue().valueOr:
        continue
    let caps = typedEnr.waku2().valueOr:
      continue
    if not caps.supportsCapability(Relay):
      continue
    plan.addCandidate(
      peerId,
      matchShardIndices(
        Opt.some(typedEnr), peerStore.knownShards(peerId), clusterId, shardToIdx
      ),
    )

  # Peers without an ENR, such as Kademlia ones: their delivery advert, or an earlier
  # connection, gives the codecs and shards.
  for peerId, protocols in peerStore[ProtoBook].book.pairs:
    if peerStore[ENRBook].contains(peerId) or WakuRelayCodec notin protocols or
        not pm.isDialable(peerId):
      continue
    plan.addCandidate(
      peerId,
      matchShardIndices(
        Opt.none(TypedRecord), peerStore.knownShards(peerId), clusterId, shardToIdx
      ),
    )

  # Shuffle each shard's candidate list to avoid peer-store iteration bias.
  for i, shard in shuffledShards:
    shuffle(plan.shardCandidates[i])
    trace "Sharded peer management shard state",
      shard = shard,
      relayConnectable = plan.shardCandidates[i].len,
      shardOutbound = plan.shardCounts[i]

  return Opt.some(plan)

func selectOutboundPeers(
    plan: OutboundRelayPlan, outCapacity, freeRelaySlots: int
): seq[PeerId] =
  ## Picks unique candidates from the least-covered shards up to `freeRelaySlots`.
  ## Fills under-share shards even at target and reserves slots for empty shards.
  let limit = freeRelaySlots
  if limit <= 0 or plan.shardCandidates.len == 0:
    return @[]

  var
    counts = plan.shardCounts
    picked = newSeq[bool](plan.candidates.len)
    # Per-shard cursor into `shardCandidates` so each entry is scanned once.
    nextIdx = newSeq[int](plan.shardCandidates.len)
    selected = newSeqOfCap[PeerId](limit)

  while selected.len < limit:
    var
      bestShard = -1
      reserved = 0

    # Skip picked candidates, tally reserved slots, and find the least-covered shard.
    for i in 0 ..< plan.shardCandidates.len:
      while nextIdx[i] < plan.shardCandidates[i].len and
          picked[plan.shardCandidates[i][nextIdx[i]]]:
        nextIdx[i].inc()
      if nextIdx[i] >= plan.shardCandidates[i].len:
        # Shards with no candidates left reserve slots up to their equal share.
        if counts[i] < plan.shardShare:
          reserved.inc(plan.shardShare - counts[i])
        continue
      if bestShard < 0 or counts[i] < counts[bestShard]:
        bestShard = i

    if bestShard < 0:
      break
    # Stop once bestShard meets its share and remaining target slots are covered.
    if counts[bestShard] >= plan.shardShare and
        selected.len + reserved >= max(outCapacity, 0):
      break

    let candIdx = plan.shardCandidates[bestShard][nextIdx[bestShard]]
    nextIdx[bestShard].inc()
    picked[candIdx] = true
    selected.add(plan.candidates[candIdx].peerId)
    # Credit the pick on every subscribed shard this peer serves.
    for shardIdx in plan.candidates[candIdx].shardIndices:
      counts[shardIdx].inc()

  return selected

proc dialOutboundBatches(pm: PeerManager, peersToConnect: seq[PeerId]) {.async.} =
  ## Dials candidates in `MaxParallelDials` batches while re-checking live state.
  ## Checks peer eligibility per batch, plus online state and slots on later batches.
  let peerStore = pm.switch.peerStore
  var idx = 0
  while idx < peersToConnect.len:
    var batchLimit = min(MaxParallelDials, peersToConnect.len - idx)
    # Follow-up batches re-check online state and live relay cap headroom.
    if idx > 0:
      if not pm.online:
        break
      let remaining =
        pm.maxRelayPeers - pm.connectedPeers(WakuRelayCodec).uniquePeersCount()
      if remaining <= 0:
        break
      batchLimit = min(batchLimit, remaining)

    # Skip peers that connected, lost addresses, or entered backoff since selection.
    var batch = newSeqOfCap[RemotePeerInfo](batchLimit)
    while idx < peersToConnect.len and batch.len < batchLimit:
      let peerId = peersToConnect[idx]
      idx.inc()
      if not pm.switch.isConnected(peerId) and peerStore.hasDirectAddress(peerId) and
          pm.canBeConnected(peerId):
        batch.add(peerStore.getPeer(peerId))

    # Every remaining peer was skipped, so no further batches can run.
    if batch.len == 0:
      break
    trace "Connecting to Peers", peerIds = $batch
    await pm.connectDirectly(batch)

proc manageRelayPeers*(pm: PeerManager) {.async.} =
  if not pm.online:
    debug "manageRelayPeers: won't attempt new connections - node is offline"
    return

  let
    (inRelayPeers, outRelayPeers) = pm.connectedPeers(WakuRelayCodec)
    totalRelayPeers = (inRelayPeers, outRelayPeers).uniquePeersCount()
    local = pm.localRelayShards()

  # Collect disconnected candidates before pruning so evicted peers are not redialed.
  let plan =
    if local.isSome():
      pm.collectOutboundCandidates(local.get(), outRelayPeers)
    else:
      Opt.none(OutboundRelayPlan)

  # Prune against the global inbound target because peers can serve multiple shards.
  let evicted = await pm.pruneInRelayConns(inRelayPeers.len - pm.inRelayPeersTarget)

  # Slots under the relay peer limit, with the ones that pruning frees.
  let
    outCapacity = pm.outRelayPeersTarget - outRelayPeers.len
    freeRelaySlots = pm.maxRelayPeers - totalRelayPeers + evicted

  let peersToConnect =
    if plan.isSome() and freeRelaySlots > 0:
      selectOutboundPeers(plan.get(), outCapacity, freeRelaySlots)
    else:
      @[]

  # Log one summary line whenever this pass prunes or collects candidates.
  if inRelayPeers.len > pm.inRelayPeersTarget or plan.isSome():
    debug "Sharded Peer Management",
      shards =
        if local.isSome():
          local.get().shardIds.len
        else:
          0,
      inRelayConns = $inRelayPeers.len & "/" & $pm.inRelayPeersTarget,
      outRelayConns = $outRelayPeers.len & "/" & $pm.outRelayPeersTarget,
      evicted = evicted,
      freeRelaySlots = freeRelaySlots,
      neededOut =
        if plan.isSome():
          let p = plan.get()
          let deficit = p.shardCounts.foldl(a + max(p.shardShare - b, 0), 0)
          min(max(outCapacity, deficit), max(freeRelaySlots, 0))
        else:
          0,
      uniqueCandidates =
        if plan.isSome():
          plan.get().candidates.len
        else:
          0,
      selected = peersToConnect.len

  if peersToConnect.len == 0:
    return

  await pm.dialOutboundBatches(peersToConnect)

proc prunePeerStore*(pm: PeerManager) =
  let peerStore = pm.switch.peerStore
  let numPeers = peerStore[AddressBook].book.len
  let capacity = peerStore.getCapacity()
  if numPeers <= capacity:
    return

  trace "Peer store capacity exceeded", numPeers = numPeers, capacity = capacity
  let pruningCount = numPeers - capacity
  var peersToPrune: HashSet[PeerId]

  # prune failed connections
  for peerId, count in peerStore[NumberFailedConnBook].book.pairs:
    if count < pm.maxFailedAttempts:
      continue

    if peersToPrune.len >= pruningCount:
      break

    peersToPrune.incl(peerId)

  var notConnected = peerStore.getDisconnectedPeers().mapIt(it.peerId)
  # Protected peers stay through the disconnected passes; only failed dials prune them.
  notConnected.keepItIf(not pm.isProtected(it))

  # Always pick random non-connected peers
  shuffle(notConnected)

  var shardlessPeers: seq[PeerId]
  var peersByShard = initTable[uint16, seq[PeerId]]()

  for peer in notConnected:
    if not peerStore[ENRBook].contains(peer):
      shardlessPeers.add(peer)
      continue

    let record = peerStore[ENRBook][peer]

    let rec = record.toTyped().valueOr:
      shardlessPeers.add(peer)
      continue

    let rs = rec.relaySharding().valueOr:
      shardlessPeers.add(peer)
      continue

    for shard in rs.shardIds:
      peersByShard.mgetOrPut(shard, @[]).add(peer)

  # prune not connected peers without shard
  for peer in shardlessPeers:
    if peersToPrune.len >= pruningCount:
      break

    peersToPrune.incl(peer)

  # calculate the avg peers per shard
  let total = sum(toSeq(peersByShard.values).mapIt(it.len))
  let avg = min(1, total div max(1, peersByShard.len))

  # prune peers from shard with higher than avg count
  for shard, peers in peersByShard.pairs:
    let count = max(peers.len - avg, 0)
    for peer in peers[0 .. count]:
      if peersToPrune.len >= pruningCount:
        break

      peersToPrune.incl(peer)

  for peer in peersToPrune:
    peerStore.delete(peer)

  let afterNumPeers = peerStore[AddressBook].book.len

  trace "Finished pruning peer store",
    beforeNumPeers = numPeers,
    afterNumPeers = afterNumPeers,
    capacity = capacity,
    pruned = peersToPrune.len

# Prunes peers from peerstore to remove old/stale ones
proc prunePeerStoreLoop(pm: PeerManager) {.async.} =
  trace "Starting prune peerstore loop"
  while pm.started:
    pm.prunePeerStore()
    let prunedEnrs = pm.switch.peerStore.pruneStaleEnrs()
    if prunedEnrs > 0:
      debug "pruned stale ENRs", count = prunedEnrs
    await sleepAsync(PrunePeerStoreInterval)

proc hasStreamOtherThan*(pm: PeerManager, peerId: PeerId, protocol: string): bool =
  ## Returns whether the peer holds an open stream of a protocol other than
  ## `protocol` and libp2p's base protocols.
  for muxer in pm.switch.connManager.getConnections().getOrDefault(peerId):
    for stream in muxer.getStreams():
      if stream.protocol.len > 0 and stream.protocol != protocol and
          stream.protocol notin BaseLibp2pProtocols and not stream.isClosed:
        return true
  return false

proc holdsCircuitRelayReservation(pm: PeerManager, peerId: PeerId): bool =
  ## Whether the peer has a reservation on this node, or this node has one on the peer.
  if pm.isCircuitRelayProtected(peerId):
    return true
  return
    not pm.isCircuitRelayReservationHolder.isNil() and
    pm.isCircuitRelayReservationHolder(peerId)

proc isEvictable(pm: PeerManager, peerId: PeerId, protocol: string): bool =
  ## Returns whether pruning the peers of `protocol` may evict the peer.
  ## The peer must have joined more than `evictionGrace` ago.
  ## It must hold no stream of another protocol and no circuit relay reservation.
  let joined = pm.connectedSince(peerId).valueOr:
    # A peer whose join is not recorded yet has only just connected
    return false
  return
    Moment.now() - joined >= pm.evictionGrace and
    not pm.hasStreamOtherThan(peerId, protocol) and
    not pm.holdsCircuitRelayReservation(peerId)

proc mounts(pm: PeerManager, protocol: string): bool =
  pm.switch.ms.handlers.anyIt(protocol in it.protos)

proc pruneIdleConns*(pm: PeerManager, protocol: string) {.async.} =
  ## Closes the connection to each peer that supports `protocol`, joined more than
  ## `idleConnTimeout` ago and holds no stream, neither of `protocol` nor of another
  ## protocol.
  ## Keeps a peer that holds a circuit relay reservation.
  if not pm.mounts(protocol):
    # A node that does not mount `protocol` reaches these peers only through other
    # protocols
    return

  let (inPeers, outPeers) = pm.connectedPeers(protocol)
  let streamPeers = (inPeers & outPeers).toHashSet()
  let now = Moment.now()

  for peerId in toSeq(pm.switch.connManager.getConnections().keys):
    if peerId in streamPeers or not pm.switch.peerStore.hasPeer(peerId, protocol):
      continue
    let joined = pm.connectedSince(peerId).valueOr:
      continue
    if now - joined < pm.idleConnTimeout or pm.hasStreamOtherThan(peerId, protocol) or
        pm.holdsCircuitRelayReservation(peerId):
      continue
    debug "Disconnecting peer that holds no stream",
      peerId = peerId, protocol = protocol
    asyncSpawn(pm.evictPeer(peerId))

# Ensures a healthy amount of connected relay peers
proc relayConnectivityLoop*(pm: PeerManager) {.async.} =
  trace "Starting relay connectivity loop"
  while pm.started:
    await pm.pruneIdleConns(WakuRelayCodec)
    if pm.shardedPeerManagement:
      await pm.manageRelayPeers()
    else:
      await pm.connectToRelayPeers()
    let
      (inRelayPeers, outRelayPeers) = pm.connectedPeers(WakuRelayCodec)
      excessInConns = max(inRelayPeers.len - pm.inRelayPeersTarget, 0)

      # One minus the percentage of excess connections relative to the target, limited to 100%
      # We calculate one minus this percentage because we want the factor to be inversely proportional to the number of excess peers
      inFactor = 1 - min(excessInConns / pm.inRelayPeersTarget, 1)
      # Percentage of out relay peers relative to the target
      outFactor = min(outRelayPeers.len / pm.outRelayPeersTarget, 1)
      factor = min(outFactor, inFactor)
      dynamicSleepInterval =
        chronos.seconds(int(float(ConnectivityLoopInterval.seconds()) * factor))

    # Shorten the connectivity loop interval dynamically based on percentage of peers to fill or connections to prune
    await sleepAsync(max(dynamicSleepInterval, chronos.seconds(1)))

proc pruneInRelayConns(pm: PeerManager, amount: int): Future[int] {.async.} =
  ## Evicts at most `amount` inbound relay peers and returns how many it evicts.
  ## Keeps a peer that also holds an outbound relay connection.
  if amount <= 0:
    return 0

  let (inRelayPeers, outRelayPeers) = pm.connectedPeers(WakuRelayCodec)
  let evictable =
    inRelayPeers.filterIt(it notin outRelayPeers and pm.isEvictable(it, WakuRelayCodec))
  let connsToPrune = min(amount, evictable.len)

  for p in evictable[0 ..< connsToPrune]:
    trace "Pruning Peer", Peer = $p
    asyncSpawn(pm.evictPeer(p))

  return connsToPrune

proc addExtPeerEventHandler*(
    pm: PeerManager, eventHandler: PeerEventHandler, eventKind: PeerEventKind
) =
  pm.switch.addPeerEventHandler(eventHandler, eventKind)

#~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~#
# Initialization and Constructor #
#~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~#

proc setShardGetter*(pm: PeerManager, c: GetShards) =
  pm.getShards = c

proc start*(pm: PeerManager) =
  pm.started = true
  asyncSpawn pm.relayConnectivityLoop()
  asyncSpawn pm.prunePeerStoreLoop()
  asyncSpawn pm.logAndMetrics()

const StaticProtectionTag = "static"

proc clearStaticPeers(pm: PeerManager) =
  if not pm.staticRedialLoopHandle.isNil():
    pm.staticRedialLoopHandle.cancelSoon()
    pm.staticRedialLoopHandle = nil
  var staticIds: seq[PeerId]
  for peerId, tags in pm.protectedPeers:
    if StaticProtectionTag in tags:
      staticIds.add(peerId)
  for peerId in staticIds:
    pm.unprotect(peerId, StaticProtectionTag)

proc redialStaticPeersLoop(pm: PeerManager, peers: seq[RemotePeerInfo]) {.async.} =
  while true:
    await sleepAsync(
      min(ConnectivityLoopInterval, chronos.seconds(max(pm.initialBackoffInSec, 1)))
    )
    let toDial = peers.filterIt(not pm.switch.isConnected(it.peerId))
    if toDial.len > 0:
      await pm.connectToNodes(toDial, source = "static")

proc startStaticPeersRedial*(pm: PeerManager, peers: seq[string]) =
  ## For every node with static peers, beside the relay connectivity loop when
  ## that one runs: dial again the static peers that were down. It retries every interval and
  ## ignores maxFailedAttempts: a static node has no discovery to replace it.
  ## Protects parsed static peers from disconnected pruning under `"static"`.
  pm.clearStaticPeers()
  var parsed: seq[RemotePeerInfo]
  for peer in peers:
    let info = parsePeerInfo(peer).valueOr:
      continue
    if info.peerId == pm.switch.peerInfo.peerId:
      continue
    parsed.add(info)
    pm.protect(info.peerId, StaticProtectionTag)
  if parsed.len > 0:
    pm.staticRedialLoopHandle = pm.redialStaticPeersLoop(parsed)

proc stop*(pm: PeerManager) =
  pm.started = false
  for probe in pm.connProbes.values():
    probe.cancelSoon()
  pm.connProbes.clear()
  pm.clearStaticPeers()

proc new*(
    T: type PeerManager,
    switch: Switch,
    wakuMetadata: WakuMetadata = nil,
    maxRelayPeers: Opt[int] = Opt.none(int),
    maxServicePeers: Opt[int] = Opt.none(int),
    relayServiceRatio: string = "50:50",
    storage: PeerStorage = nil,
    initialBackoffInSec = InitialBackoffInSec,
    backoffFactor = BackoffFactor,
    maxFailedAttempts = MaxFailedAttempts,
    colocationLimit = DefaultColocationLimit,
    shardedPeerManagement = false,
    maxConnections: int = MaxConnections,
): PeerManager {.gcsafe.} =
  let capacity = switch.peerStore.capacity
  if maxConnections > capacity:
    error "Max number of connections can't be greater than PeerManager capacity",
      capacity = capacity, maxConnections = maxConnections
    raise newException(
      Defect, "Max number of connections can't be greater than PeerManager capacity"
    )

  var relayRatio: float64
  var serviceRatio: float64
  (relayRatio, serviceRatio) = parseRelayServiceRatio(relayServiceRatio).get()

  let relayPeers = maxRelayPeers.valueOr:
    int(ceil(float(maxConnections) * relayRatio))
  let servicePeers = maxServicePeers.valueOr:
    int(floor(float(maxConnections) * serviceRatio))

  let minRelayPeers = WakuRelay.getDHigh()

  if relayPeers < minRelayPeers:
    let errorMsg =
      fmt"""Doesn't fulfill minimum criteria for relay (which increases the chance of the node becoming isolated.)
    relayPeers: {relayPeers}, should be greater or equal than minRelayPeers: {minRelayPeers}
    relayServiceRatio: {relayServiceRatio}
    maxConnections: {maxConnections}"""
    error "Wrong relay peers config", error = errorMsg
    return

  let outRelayPeersTarget = relayPeers div 3
  let inRelayPeersTarget = relayPeers - outRelayPeersTarget

  # attempt to calculate max backoff to prevent potential overflows or unreasonably high values
  let backoff = calculateBackoff(initialBackoffInSec, backoffFactor, maxFailedAttempts)
  if backoff.weeks() > 1:
    error "Max backoff time can't be over 1 week", maxBackoff = backoff
    raise newException(Defect, "Max backoff time can't be over 1 week")

  let brokerCtx = globalBrokerContext()

  let pm = PeerManager(
    switch: switch,
    brokerCtx: brokerCtx,
    wakuMetadata: wakuMetadata,
    storage: storage,
    initialBackoffInSec: initialBackoffInSec,
    backoffFactor: backoffFactor,
    maxRelayPeers: relayPeers,
    maxServicePeers: servicePeers,
    outRelayPeersTarget: outRelayPeersTarget,
    inRelayPeersTarget: inRelayPeersTarget,
    maxFailedAttempts: maxFailedAttempts,
    colocationLimit: colocationLimit,
    shardedPeerManagement: shardedPeerManagement,
    online: true,
    maxConnections: maxConnections,
    # A peer that dials us for a service opens its stream within its own dial timeout.
    evictionGrace: DefaultDialTimeout,
    # libp2p retries a refused relay stream at least once every 16 s, so a waiting
    # peer gets several chances at a slot that frees up.
    idleConnTimeout: IdleConnTimeout,
    connProbeTimeout: ConnProbeTimeout,
  )

  proc peerHook(
      peerId: PeerId, event: PeerEvent
  ): Future[void] {.gcsafe, async: (raises: [CancelledError]).} =
    try:
      await onPeerEvent(pm, peerId, event)
    except CancelledError as e:
      raise e
    except CatchableError:
      error "exception in onPeerEvent", error = getCurrentExceptionMsg()

  var peerStore = pm.switch.peerStore

  proc peerStoreChanged(peerId: PeerId) {.gcsafe.} =
    logos_delivery_peer_store_size.set(
      toSeq(peerStore[AddressBook].book.keys).len.int64
    )

  proc connHook(
      peerId: PeerId, event: ConnEvent
  ): Future[void] {.gcsafe, async: (raises: [CancelledError]).} =
    case event.kind
    of ConnEventKind.Connected:
      if event.incoming:
        # Runs before Joined so rejected newcomers skip peer events and colocation.
        await pm.enforceInboundHeadroom(peerId)
    of ConnEventKind.Disconnected:
      pm.reconcilePeerIp(peerId)

  pm.switch.addPeerEventHandler(peerHook, PeerEventKind.Joined)
  pm.switch.addPeerEventHandler(peerHook, PeerEventKind.Left)
  # identify writes the protocol book, then libp2p emits `Identified`
  pm.switch.addPeerEventHandler(peerHook, PeerEventKind.Identified)
  pm.switch.addConnEventHandler(connHook, ConnEventKind.Connected)
  pm.switch.addConnEventHandler(connHook, ConnEventKind.Disconnected)

  # called every time the peerstore is updated
  peerStore[AddressBook].addHandler(peerStoreChanged)

  pm.serviceSlots = initTable[string, RemotePeerInfo]()
  pm.ipTable = initTable[string, seq[PeerId]]()
  pm.activeStoreRequests = initTable[PeerId, int]()
  pm.joinedAt = initTable[PeerId, Moment]()
  pm.protectedPeers = initTable[PeerId, HashSet[string]]()

  if not storage.isNil():
    trace "found persistent peer storage"
    pm.loadFromStorage() # Load previously managed peers.
  else:
    trace "no peer storage found"

  return pm
