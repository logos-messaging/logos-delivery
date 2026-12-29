{.push raises: [].}

import
  std/[tables, sequtils, os, net, random, sets],
  chronos,
  chronicles,
  metrics,
  results,
  eth/common/keys,
  nimcrypto,
  bearssl/rand,
  stew/byteutils,
  eth/p2p/discoveryv5/enr,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p/[multiaddress, multicodec, peerinfo, wire, address_manager],
  libp2p/nameresolving/nameresolver,
  libp2p/protocols/ping,
  libp2p/protocols/connectivity/autonat/types as autonat_types,
  libp2p/protocols/pubsub/gossipsub,
  libp2p/protocols/pubsub/rpc/messages,
  libp2p/builders,
  libp2p/transports/tcptransport,
  libp2p/transports/wstransport,
  libp2p_mix,
  libp2p_mix/mix_protocol,
  libp2p_mix/spam_protection,
  mix_rln_spam_protection/module_api,
  brokers/broker_context,
  brokers/request_broker

import
  logos_delivery/waku/[
    waku_core,
    waku_core/topics/sharding,
    waku_relay,
    waku_archive,
    waku_store/protocol as store,
    waku_store/client as store_client,
    waku_store/common as store_common,
    waku_store/resume,
    waku_store_sync,
    waku_filter_v2,
    waku_filter_v2/client as filter_client,
    waku_metadata,
    waku_rendezvous/protocol,
    waku_rendezvous/client as rendezvous_client,
    waku_rendezvous/waku_peer_record,
    waku_lightpush_legacy/client as legacy_ligntpuhs_client,
    waku_lightpush_legacy as legacy_lightpush_protocol,
    waku_lightpush/client as ligntpuhs_client,
    waku_lightpush as lightpush_protocol,
    waku_enr,
    waku_peer_exchange,
    rln/rln_plugin,
    rln/types,
    common/rate_limit/setting,
    common/callbacks,
    common/nimchronos,
    waku_mix,
    requests/node_requests,
    requests/health_requests,
    api/events/health_events,
    api/events/peer_events,
    api/events/discovery_events,
  ],
  logos_delivery/api/events/kernel_events, # MessageSeenEvent
  logos_delivery/waku/discovery/peer_discovery_interface,
  logos_delivery/waku/discovery/self_advertisement,
  logos_delivery/waku/discovery/waku_kademlia,
  logos_delivery/waku/net/[bound_ports, net_config, relay_route],
  ./circuit_relay_client,
  ./delivery_dialer,
  ./enr_addresses,
  ./mix_relay_routes,
  ./peer_manager,
  ./relay_reservations,
  ./relay_routes,
  ./health_monitor/health_status,
  ./health_monitor/topic_health,
  ./node_telemetry,
  ./shard_subscription,
  ./edge_filter_sub_state

export shard_subscription, edge_filter_sub_state

logScope:
  topics = "waku node"

# randomize initializes sdt/random's random number generator
# if not called, the outcome of randomization procedures will be the same in every run
randomize()

# TODO: Move to application instance (e.g., the node app)
# Git version in git describe format (defined compile time)
const git_version* {.strdefine.} = "n/a"

# Default clientId
const clientId* = "Nimbus Waku v2 node"

const WakuNodeVersionString* = "version / git commit hash: " & git_version

const MixNodeResolveTimeout = chronos.seconds(10)
  ## The time the background lookup may spend on all mix node names at once.
  ## `DnsResolver` gives each query 5 s per name server and a node given two
  ## servers tries both, so one name can take 10 s. The host resolver, the
  ## default, is bounded by libc's own retry schedule, which is of the same
  ## order (glibc: 5 s times 2 attempts per server).

const DefaultRelaySearchTime = 1.minutes
  ## The time that AutoRelay has to find a relay before this node warns.

type
  MixNodeName = tuple[entry: MixNodePubInfo, address: MultiAddress]

  # TODO: Move to application instance (e.g., the node app)
  WakuInfo* = object # NOTE One for simplicity, can extend later as needed
    listenAddresses*: seq[string]
    enrUri*: string #multiaddrStrings*: seq[string]
    mixPubKey*: Opt[string]

  MixReplyFallback {.pure.} = enum
    ## Why the Mix replies of a node go to a fallback or missing address.
    NoAddress
    NoRelayClient
    NoRelayRoute
    UnusableRelayRoute

  # NOTE based on Eth2Node in NBC eth2_network.nim
  WakuNode* = ref object
    peerManager*: PeerManager
    switch*: Switch
    wakuRelay*: WakuRelay
    wakuArchive*: waku_archive.WakuArchive
    wakuStore*: store.WakuStore
    wakuStoreClient*: store_client.WakuStoreClient
    wakuStoreResume*: StoreResume
    wakuStoreReconciliation*: SyncReconciliation
    wakuStoreTransfer*: SyncTransfer
    wakuFilter*: waku_filter_v2.WakuFilter
    wakuFilterClient*: filter_client.WakuFilterClient
    rlnPlugin*: Opt[RlnPlugin]
    wakuLegacyLightPush*: WakuLegacyLightPush
    wakuLegacyLightpushClient*: WakuLegacyLightPushClient
    wakuLightPush*: WakuLightPush
    wakuLightpushClient*: WakuLightPushClient
    wakuPeerExchange*: WakuPeerExchange
    wakuPeerExchangeClient*: WakuPeerExchangeClient
    wakuMetadata*: WakuMetadata
    wakuAutoSharding*: Opt[Sharding]
    enr*: enr.Record
    libp2pPing*: Ping
    rng*: crypto.Rng
    brokerCtx*: BrokerContext
    advertCtx*: BrokerContext
      ## Where the parts of this node's advertised record meet. A context of
      ## this node alone: `brokerCtx` is shared by every node of a thread that
      ## did not set its own, and a node must not collect another node's parts.
    wakuRendezvous*: WakuRendezVous
    wakuRendezvousClient*: rendezvous_client.WakuRendezVousClient
    announcedAddresses*: seq[MultiAddress]
      ## Copy of peerInfo.addrs. Holds the configured addresses until the first start.
    lastDiscoveryAddresses: seq[MultiAddress]
      ## The last `discoveryAddresses` that `refreshPublishedAddresses` saw.
    configuredAnnounced: seq[MultiAddress]
      ## Operator-configured addresses. Input of the base mapper.
    baseMapper: AddressMapper
      ## First mapper in the AddressManager. NAT and relay mappers run after it.
    baseAnnounced: Opt[seq[MultiAddress]]
      ## The last result of the base mapper.
      ## It has the configured addresses with the hosts and ports of the bind.
      ## None until a start knows each listen port, and again after a stop.
    explicitAnnounced: seq[MultiAddress]
      ## The configured addresses with a host the operator chose. A base
      ## entry that is not here stands in for a wildcard bind host.
    enrHost: Opt[IpAddress]
    enrPort: Opt[Port]
      ## What the configuration gives the ENR scalars. None for a wildcard
      ## host or a port the kernel picks.
    enrLearnedEndpoint*: Opt[DiscoveryEndpoint]
      ## The endpoint discv5 last learned from its peers. Only a discv5 write
      ## sets it: the record's own host is not evidence of anything, and
      ## reading it back would pin the first host the node ever advertised.
    onCommittedAddresses*: proc() {.gcsafe, raises: [].}
      ## Runs after every copy of the committed addresses.
      ## Runs also after a change of the reachability.
      ## waku.nim uses it to refresh the ENR.
    started*: bool # Indicates that node has started listening
    switchStarted: bool # Tracks whether `switch.start` ran since the last `switch.stop`
    rlnPluginStopped: bool
      # Tracks whether `rlnPlugin.stop` already succeeded since `start`
    rateLimitSettings*: ProtocolRateLimitSettings
    legacyAppHandlers*: Table[PubsubTopic, WakuRelayHandler]
      ## Kernel API Relay appHandlers (if any)
    subscriptionManager*: SubscriptionManager
    wakuMixRln*: ModuleRlnProtection
    wakuMixRlnListener*: Opt[MessageSeenEventListener]
    mixMembershipUsable*: bool
      ## The last known answer to "does this node hold a usable membership in
      ## the Mix registry". Meaningful only with `wakuMixRln` set.
    mixMembershipUnknownState*: Opt[string]
      ## The last membership state the RLN module answered that this node does
      ## not know, so that it is warned about once. None after a known state.
    mixMembershipLoop*: Future[void].Raising([CancelledError])
      ## Re-reads the Mix membership while Mix RLN runs; `nil` otherwise.
    hasExternalAddress*: bool
      ## Whether the operator set an explicit external address.
      ## `Waku` sets it, because such a node takes no reservation on a relay.
    relayReservations*: RelayReservations
      ## The reservations of this node on its relays.
      ## `Waku` sets it, and it is `nil` without the relay client.
    nodeReachability*: NetworkReachability
      ## The last AutoNAT verdict on this node.
      ## It is `Unknown` until the first verdict, and after a stop.
    mixNeedsReachability: bool
      ## Whether this node advertises its mix key only while AutoNAT reports
      ## it reachable. Set by `mountMix`: false with `allowAllAddresses`.
    mixFallbacksWarned: set[MixReplyFallback]
      ## The reasons that this node warned about since Mix last used a relay route.
    relaySearchTime: Duration
      ## How long this node waits for a relay route before it warns.
    relaySearchVersion: uint64
      ## Bumped on each wait or stop so a stale timer cannot clear or warn.
    relaySearch: Future[void].Raising([])
      ## Runs while this node waits for a relay route for its Mix replies.
      ## `nil` otherwise.
    stopping: bool
      ## True while `stop()` tears down the node so late switch observers are ignored.
    advertListener: Opt[AdvertChangedEventListener]
      ## Advertises this node's record again when a part of it changed. Held
      ## from `startRecordAdvertising` until `stop`.
    advertProviders: seq[GetSelfAdvertProviderHandle]
      ## The parts of this node's record given with `keepAdvertProvider`.
    mixAdvertProvider: Opt[GetSelfAdvertProviderHandle]
      ## Provides the mix key while this node can act as a mix node.
    advertHold: Future[void].Raising([])
      ## Runs while a mix node holds its first advert back for its Mix RLN
      ## membership; `nil` otherwise. See `startRecordAdvertising`.
    wakuMix*: WakuMix
    mixNodeResolution*: Future[void].Raising([CancelledError])
      ## The background lookup of the `dns4` mix node names; `nil` when none.
    mixNodeNames: seq[MixNodeName]
      ## The names without an answer yet; `start` resumes them after a stop.
    recordAdvertisement: Future[void].Raising([])
      ## The newest advertisement of this node's record; `nil` before the first.
    recordVersion: int
      ## Counts the advertisements of this node's record, so that one in
      ## progress can tell that a newer one replaced it.
    wakuKademlia*: WakuKademlia
    discoveries*: seq[IPeerDiscovery]
      ## Attached IPeerDiscovery backends; started after the node is up,
      ## stopped on node teardown.
    ports*: BoundPorts
    relayReconnectFut*: Future[void]
    storeNodesConnectFut*: Future[void]
      ## The background dial of the configured store nodes, or `nil`.

  SubscriptionManager* = ref object of RootObj
    node*: WakuNode
    shards*: Table[PubsubTopic, ShardSubscription]
    extraListenShards*: seq[PubsubTopic]
      ## Shards every content topic is also subscribed on, receive-only.
      ## Deprecated: removed once Status's shard migration ends, see
      ## https://github.com/status-im/status-go/issues/7498.
    edgeFilterSubStates*: Table[PubsubTopic, EdgeFilterSubState]
    edgeFilterWakeup*: AsyncEvent
    edgeFilterSubLoopFut*: Future[void]
    edgeFilterConnectionLoopFut*: Future[void]
    edgeFilterLoopInterval*: Duration
    edgeFilterSubLoopDebounce*: Duration
    edgeFilterFailedPeerTtl*: Duration
    peerEventListener*: WakuPeerEventListener
    ownsEdgeShardHealthProvider*: bool
    ownsEdgeFilterPeerCountProvider*: bool

import ./subscription_manager
import ../waku_mix/protocol_metrics

proc deduceRelayShard*(
    node: WakuNode,
    contentTopic: ContentTopic,
    pubsubTopicOp: Opt[PubsubTopic] = Opt.none(PubsubTopic),
): Result[RelayShard, string] =
  let pubsubTopic = pubsubTopicOp.valueOr:
    if node.wakuAutoSharding.isNone():
      return err("Pubsub topic must be specified when static sharding is enabled.")
    let shard = node.wakuAutoSharding.get().getShard(contentTopic).valueOr:
        let msg = "Deducing shard failed: " & error
        return err(msg)
    return ok(shard)

  let shard = RelayShard.parse(pubsubTopic).valueOr:
    return err("Invalid topic:" & pubsubTopic & " " & $error)
  return ok(shard)

proc getShardsGetter*(node: WakuNode, configuredShards: seq[uint16]): GetShards =
  return proc(): seq[uint16] {.closure, gcsafe, raises: [].} =
    # fetch pubsubTopics subscribed to relay and convert them to shards
    if node.wakuRelay.isNil():
      # If relay is not mounted, return configured shards
      return configuredShards

    let subscribedTopics = node.wakuRelay.subscribedTopics()

    # If relay hasn't subscribed to any topics yet, return configured shards
    if subscribedTopics.len == 0:
      return configuredShards

    let relayShards = topicsToRelayShards(subscribedTopics).valueOr:
      debug "could not convert relay topics to shards",
        error = $error, topics = subscribedTopics
      # Fall back to configured shards on error
      return configuredShards
    if relayShards.isSome():
      let shards = relayShards.get().shardIds
      return shards
    return configuredShards

proc getCapabilitiesGetter(node: WakuNode): GetCapabilities =
  return proc(): seq[Capabilities] {.closure, gcsafe, raises: [].} =
    if node.wakuRelay.isNil():
      return @[]
    return node.enr.getCapabilities()

func mixAdvertReady*(node: WakuNode): bool =
  ## False while this node mounts mix but cannot prove Mix messages: with Mix
  ## RLN, while it holds no usable Mix membership.
  node.wakuMixRln.isNil() or node.mixMembershipUsable

func mixReachable*(node: WakuNode): bool =
  ## Whether AutoNAT lets this node be a hop, or the node does not wait for it
  ## (`mountMix` with `allowAllAddresses`).
  if not node.mixNeedsReachability:
    return true
  case node.nodeReachability
  of NetworkReachability.Reachable:
    true
  of NetworkReachability.NotReachable:
    false
  of NetworkReachability.Unknown:
    # No verdict is no proof of NAT. A busy node may never get one: AutoNAT
    # asks only outbound peers, and only while 2 inbound slots are free, and
    # needs all 3 answers to agree. The hop address policy already keeps a
    # node with only private addresses off mix paths.
    true

func mixHopReady*(node: WakuNode): bool =
  ## Whether this node can act as a mix node for others, and so advertises its
  ## mix key: it mounts mix and relay, can prove Mix messages
  ## (`mixAdvertReady`), and is reachable (`mixReachable`). A node without
  ## relay (Edge) mounts mix to send through it and is no hop for others. A
  ## node that is not reachable only sends.
  not node.wakuMix.isNil() and not node.wakuRelay.isNil() and node.mixAdvertReady() and
    node.mixReachable()

proc advertisedMixKey*(node: WakuNode): Opt[Curve25519Key] =
  ## The mix key this node advertises: its current one, or none without mix,
  ## while mix holds no key, and while the node cannot act as a mix node
  ## (`mixHopReady`).
  if not node.mixHopReady():
    return Opt.none(Curve25519Key)
  return node.wakuMix.currentMixPubKey()

proc rendezvousMixKey*(node: WakuNode): string =
  ## The mix key of this node's Rendezvous record: empty while the node
  ## advertises none, so that no peer routes through it.
  let key = node.advertisedMixKey().valueOr:
    return ""
  return key.to0xHex()

proc mixPubKeyHex*(node: WakuNode): Opt[string] =
  ## This node's current mix public key in hex, or none without mix or while mix
  ## holds no key.
  if node.wakuMix.isNil():
    return Opt.none(string)
  let key = node.wakuMix.currentMixPubKey().valueOr:
    return Opt.none(string)
  return Opt.some(key.to0xHex())

func prefersRelayRoutes(node: WakuNode): bool =
  ## True while AutoNAT reports that no peer can dial this node directly.
  ## A node with an explicit external address takes no reservation on a relay.
  ## AutoNAT can report such a node as not reachable although it is healthy.
  return
    not node.hasExternalAddress and
    node.nodeReachability == NetworkReachability.NotReachable

proc relayRoutes(node: WakuNode): seq[MultiAddress] =
  ## The relay routes to publish.
  ## The operator chose the configured ones.
  ## The other ones come from relays, so they pass `selectRelayRoutes`.
  let relayed = node.announcedAddresses.filterIt(it.isCircuitRelayMA())
  let configured = relayed.filterIt(it in node.explicitAnnounced)
  let supplied = relayed.filterIt(it notin node.explicitAnnounced)
  let connectedRelays = node.switch.connectedHopRelays(supplied)
  let activeRelays =
    if not node.relayReservations.isNil():
      let reserved = node.relayReservations.relays()
      connectedRelays.filterIt(it in reserved)
    else:
      connectedRelays
  var relays: Table[PeerId, seq[MultiAddress]]
  for relay in activeRelays:
    relays[relay] = node.switch.peerStore[AddressBook][relay]
  let selected =
    if not node.relayReservations.isNil():
      selectRelayRoutes(supplied, relays, node.relayReservations.maxRelays)
    else:
      selectRelayRoutes(supplied, relays)
  return configured & selected

proc discoveryAddresses*(node: WakuNode): seq[MultiAddress] =
  ## The addresses for the records of this node, except the ENR (`enrAddresses`).
  ## A node that is not reachable publishes only its relay routes, if it has some.
  if node.baseAnnounced.isNone():
    return node.announcedAddresses
  let routes = node.relayRoutes()
  if routes.len > 0 and node.prefersRelayRoutes():
    return routes
  return routes & node.announcedAddresses.filterIt(it.isDirectAddress())

proc getWakuPeerRecordGetter(node: WakuNode, clusterId: uint16): GetWakuPeerRecord =
  return proc(): WakuPeerRecord {.closure, gcsafe, raises: [].} =
    var
      mixKey = node.rendezvousMixKey()
      caps = byte(CapabilitiesBitfield.init(node.enr.getCapabilities()))
    if mixKey.len == 0:
      caps = caps and not byte(1'u8 shl ord(Capabilities.Mix))
    elif not CapabilitiesBitfield(caps).supportsCapability(Capabilities.Relay) or
        not CapabilitiesBitfield(caps).supportsCapability(Capabilities.Mix):
      # Never pair a Mix key with an advert that disclaims Mix.
      mixKey = ""
    var record = WakuPeerRecord.init(
      peerId = node.switch.peerInfo.peerId,
      addresses = node.discoveryAddresses(),
      mixKey = mixKey,
    )
    # Rendezvous advertises the cluster and capability flags without shards.
    record.deliveryAdvert = encodeDeliveryAdvert(clusterId, CapabilitiesBitfield(caps))
    return record

proc onLearnedHost(node: WakuNode, ma: MultiAddress): Opt[MultiAddress] =
  ## A stand-in for the wildcard bind host, moved onto the host discv5
  ## confirmed from outside. Each entry keeps its own transport port: the
  ## port discv5 learned is discv5's own, and the scalars already pair that
  ## host with the bound TCP port on the same assumption.
  let learned = node.enrLearnedEndpoint.valueOr:
    return Opt.none(MultiAddress)
  if not ma.isConcreteEndpoint():
    return Opt.none(MultiAddress)
  return ma.replaceIp(learned.ip).optValue()

proc enrAddresses*(node: WakuNode): seq[MultiAddress] =
  ## The announced addresses known from outside: what the operator
  ## configured, what a mapper added (a NAT grant, a relay route), and, once
  ## discv5 confirms a host, the bound endpoints moved onto it. The primary
  ## interface on its own is not carried: the node knows it only from the
  ## inside.
  let base = node.baseAnnounced.valueOr:
    return node.announcedAddresses
  var addrs = node.relayRoutes()
  for ma in node.announcedAddresses:
    if not ma.isDirectAddress():
      continue
    if ma in node.explicitAnnounced or ma notin base:
      addrs.add(ma)
      continue
    node.onLearnedHost(ma).ifValue(moved):
      if moved notin addrs:
        addrs.add(moved)
  return addrs

proc enrBaseline*(node: WakuNode): EnrBaseline =
  ## What the scalars say when nothing else decides them. A configured
  ## external port stays beside its host when the local port differs.
  if node.enrPort.isSome():
    return (ip: node.enrHost, tcp: node.enrPort)
  let ports = getPorts(node.switch.peerInfo.listenAddrs).valueOr:
    return (ip: node.enrHost, tcp: Opt.none(Port))
  let bound =
    if ports.tcpPort.isSome() and ports.tcpPort.get() != Port(0):
      ports.tcpPort
    else:
      Opt.none(Port)
  return (ip: node.enrHost, tcp: bound)

proc mixRelayRoutes(node: WakuNode): seq[MultiAddress] =
  ## The relay routes that Mix can use, the best one first.
  ## Only relays with an active reservation can deliver inbound STOP circuits.
  if node.relayReservations.isNil():
    return @[]
  let allowPrivate = not node.mixNeedsReachability
  let activeRelays = toSeq(node.relayReservations.relays())
  let relayed = node.announcedAddresses.filterIt(it.isCircuitRelayMA())
  let reserved = relayed.routesOver(activeRelays)
  let configured = node.explicitAnnounced.routesOver(activeRelays)
  # Preserve operator order for configured routes after dialed routes.
  let ordered = configured & reserved.filterIt(it notin configured)
  return node.switch.selectMixRoutes(ordered, allowPrivate = allowPrivate)

proc mixReplyHop(node: WakuNode): Opt[MultiAddress] =
  ## The address where the Mix replies to this node end, or none without one.
  if node.wakuMix.selfHopMissing():
    return Opt.none(MultiAddress)
  return node.wakuMix.selfHop()

proc mixReplyFallback(node: WakuNode, hop: Opt[MultiAddress]): Opt[MixReplyFallback] =
  ## Why the Mix replies to this node can fail when they go to `hop`.
  ## None for a relay route, and for a reachable node with a usable direct hop.
  let needsRelay = node.prefersRelayRoutes()
  if hop.isSome() and (hop.get().isCircuitRelayMA() or not needsRelay):
    return Opt.none(MixReplyFallback)
  if not needsRelay:
    if not node.hasExternalAddress and
        node.nodeReachability == NetworkReachability.Unknown:
      # AutoNAT did not report yet if this node needs a relay.
      return Opt.none(MixReplyFallback)
    return Opt.some(MixReplyFallback.NoAddress)
  if node.relayReservations.isNil():
    return Opt.some(MixReplyFallback.NoRelayClient)
  let activeRelays = toSeq(node.relayReservations.relays())
  if node.relayRoutes().routesOver(activeRelays).len > 0:
    return Opt.some(MixReplyFallback.UnusableRelayRoute)
  return Opt.some(MixReplyFallback.NoRelayRoute)

func canEndSoon(node: WakuNode, fallback: MixReplyFallback): bool =
  ## True for a problem that a healthy node can also have briefly.
  case fallback
  of MixReplyFallback.NoRelayRoute:
    true
  of MixReplyFallback.NoAddress:
    not node.hasExternalAddress
  else:
    false

func hopText(hop: Opt[MultiAddress]): string =
  if hop.isNone():
    return "none"
  return $hop.get()

proc warnMixReplyFallback(
    node: WakuNode, fallback: MixReplyFallback, hop: Opt[MultiAddress]
) =
  ## Warns one time for each reason, until Mix uses a relay route.
  if fallback in node.mixFallbacksWarned:
    debug "Mix still uses a fallback address for its replies",
      reason = $fallback, hop = hopText(hop)
    return
  node.mixFallbacksWarned.incl(fallback)
  case fallback
  of MixReplyFallback.NoAddress:
    warn "No announced address can carry mix replies, so this node's mixed sends fail. " &
      "Announce an IPv4 TCP or QUIC-v1 address that peers can reach",
      announced = $node.announcedAddresses
  of MixReplyFallback.NoRelayClient:
    warn "Mix has no relay route for its replies, so they can fail behind NAT. " &
      "Enable circuit-relay-client, and connect to a node that runs the hop server",
      hop = hopText(hop)
  of MixReplyFallback.NoRelayRoute:
    warn "Mix has no relay route for its replies, so they can fail behind NAT. " &
      "Connect to a node that runs the hop server", hop = hopText(hop)
  of MixReplyFallback.UnusableRelayRoute:
    let routes = node.relayRoutes()
    warn "Mix cannot use a relay route for its replies, so they can fail behind NAT. " &
      "Use a relay with a public IPv4 TCP or QUIC-v1 address and a secp256k1 peer ID",
      hop = hopText(hop), routes = $routes

proc warnAfterRelaySearch(
    node: WakuNode, searchVersion: uint64
) {.async: (raises: []).} =
  try:
    await sleepAsync(node.relaySearchTime)
  except CancelledError:
    return
  if node.stopping or node.baseAnnounced.isNone() or
      node.relaySearchVersion != searchVersion:
    return
  node.relaySearch = nil
  # The addresses of the node can change during the wait.
  let hop = node.mixReplyHop()
  let fallback = node.mixReplyFallback(hop).valueOr:
    return
  # The node can get a relay route at the moment when the wait ends.
  if node.canEndSoon(fallback):
    node.warnMixReplyFallback(fallback, hop)

proc endRelaySearch(node: WakuNode) =
  node.relaySearchVersion.inc()
  if node.relaySearch.isNil():
    return
  node.relaySearch.cancelSoon()
  node.relaySearch = nil

proc reportMixSelfHopFallback(node: WakuNode, hop: Opt[MultiAddress]) =
  ## Warns while the Mix replies to this node can fail.
  ## A problem that can end soon gives a warning only after `relaySearchTime`.
  if hop.isSome():
    node.mixFallbacksWarned.excl(MixReplyFallback.NoAddress)
    if hop.get().isCircuitRelayMA():
      node.mixFallbacksWarned = {}
  let fallback = node.mixReplyFallback(hop).valueOr:
    node.endRelaySearch()
    return
  if not node.canEndSoon(fallback) or fallback in node.mixFallbacksWarned:
    node.endRelaySearch()
    node.warnMixReplyFallback(fallback, hop)
  elif node.relaySearch.isNil():
    debug "Waiting for a relay route for the Mix replies",
      hop = hopText(hop), atMost = node.relaySearchTime
    node.relaySearchVersion.inc()
    node.relaySearch = node.warnAfterRelaySearch(node.relaySearchVersion)

proc updateMixSelfHop(node: WakuNode) =
  ## Sets mix's own hop, which closes every reply path, to the first address mix
  ## can encode, in this order: a direct address known from outside, the ENR
  ## endpoint, a relay route, then the direct addresses of the announced set.
  ## The relay routes come first while no peer can dial this node directly.
  if node.wakuMix.isNil() or node.stopping:
    return
  # The hop from before only feeds the log below. Mix has no record to read
  # while it has no mix key, and the hop must still be set then.
  let before = node.wakuMix.selfHop()
  let wasUsable = node.wakuMix.selfHopUsable()
  let wasMissing = node.wakuMix.selfHopMissing()
  let outside = node.enrAddresses()
  var direct = outside.filterIt(it.isDirectAddress())
  let baseline = node.enrBaseline()
  if baseline.ip.isSome() and baseline.tcp.isSome():
    let endpoint =
      MultiAddress.init(initTAddress(baseline.ip.get(), baseline.tcp.get()))
    if endpoint.isOk() and endpoint.get() notin outside:
      direct.add(endpoint.get())
  let relayed = node.mixRelayRoutes()
  let preferred =
    if node.prefersRelayRoutes():
      relayed & direct
    else:
      direct & relayed
  # Relays choose their routes, so no route enters without the checks above.
  let announced = node.announcedAddresses.filterIt(it.isDirectAddress())
  let chosen = node.wakuMix.updateSelfHop(preferred, announced)
  let usable = node.wakuMix.selfHopUsable()
  if usable != wasUsable:
    # The Mix health reads the hop, and no other event tells the health loop.
    MixSelfHopChangedEvent.emit(node.brokerCtx, MixSelfHopChangedEvent(usable: usable))
  node.reportMixSelfHopFallback(chosen)
  if chosen.isNone():
    return
  if chosen != before or wasMissing:
    let beforeText =
      if before.isSome():
        $before.get()
      else:
        "unknown"
    info "Mix self hop set", hop = $chosen.get(), before = beforeText

proc updateEnrConfiguredEndpoint*(node: WakuNode, netConfig: NetConfig) =
  ## A dns4 name can answer differently at start, so the scalars follow that
  ## resolution rather than the one from construction.
  node.enrHost = netConfig.enrIp
  node.enrPort = netConfig.enrPort
  # The hop follows the scalars once start has resolved the addresses.
  if node.baseAnnounced.isSome():
    node.updateMixSelfHop()

proc writeEnrAddresses*(
    node: WakuNode, record: var enr.Record, key: crypto.PrivateKey
): Result[void, string] =
  ## Writes the addresses of this node into `record`.
  ## It is the ENR of this node, or the live record of discv5.
  return record.updateEnrAddresses(
    key,
    node.enrAddresses(),
    node.enrBaseline(),
    node.enrLearnedEndpoint,
    preferRelayOnly = node.prefersRelayRoutes(),
  )

proc refreshEnr(node: WakuNode) =
  ## A `Waku` installs its own refresh, which also keeps the live discv5 record.
  if not node.onCommittedAddresses.isNil():
    node.onCommittedAddresses()
    return
  node.writeEnrAddresses(node.enr, node.switch.peerInfo.privateKey).isOkOr:
    error "failed to refresh the ENR addresses", error = error

proc refreshPublishedAddresses(node: WakuNode): bool =
  ## Refreshes mix's own hop and the ENR, once the base mapper resolved the addresses.
  ## True when this node must advertise its record again.
  if node.stopping or node.baseAnnounced.isNone():
    return false
  node.updateMixSelfHop()
  node.refreshEnr()
  let addresses = node.discoveryAddresses()
  let changed = addresses != node.lastDiscoveryAddresses
  node.lastDiscoveryAddresses = addresses
  return changed

proc copyCommittedAddresses*(node: WakuNode) =
  ## Copy the committed peerInfo addresses into announcedAddresses, update mix's
  ## own hop, and refresh the ENR, once the base mapper has resolved the addresses.
  ## Changed addresses change this node's advertised record too.
  if node.stopping or node.baseAnnounced.isNone():
    return
  node.announcedAddresses = node.switch.peerInfo.addrs
  if node.refreshPublishedAddresses():
    AdvertChangedEvent.emit(node.advertCtx, AdvertChangedEvent(reason: "addresses"))

proc withConfiguredAddresses(
    node: WakuNode, addrs: openArray[MultiAddress]
): seq[MultiAddress] =
  ## Adds the configured addresses that libp2p dropped after the ones that it keeps.
  ## A dead address can use the full dial time of a peer, so these come last.
  # TODO: workaround until nim-libp2p `AddressManager` keeps the configured addresses.
  # It drops a public address that an AutoNAT v2 peer could not dial.
  # It also drops a relay route when a peer confirmed a direct address.
  # A private address that is not in `addrs` has a NAT mapping in its place.
  let dropped = node.explicitAnnounced.filterIt(
    it notin addrs and (it.isPublicMA() or it.isCircuitRelayMA())
  )
  return @addrs & dropped

proc new*(
    T: type WakuNode,
    netConfig: NetConfig,
    enr: enr.Record,
    switch: Switch,
    peerManager: PeerManager,
    rateLimitSettings: ProtocolRateLimitSettings = DefaultProtocolRateLimit,
    # TODO: make this argument required after tests are updated
    rng: crypto.Rng = crypto.newRng(),
): T {.raises: [Defect, LPError, IOError, TLSStreamProtocolError].} =
  ## Creates a Waku Node instance.

  info "Initializing networking", addrs = $netConfig.announcedAddresses

  let brokerCtx = globalBrokerContext()

  let node = WakuNode(
    peerManager: peerManager,
    switch: switch,
    rng: rng,
    brokerCtx: brokerCtx,
    advertCtx: NewBrokerContext(),
    enr: enr,
    announcedAddresses: netConfig.announcedAddresses,
    configuredAnnounced: netConfig.announcedAddresses,
    enrHost: netConfig.enrIp,
    enrPort: netConfig.enrPort,
    rateLimitSettings: rateLimitSettings,
    relaySearchTime: DefaultRelaySearchTime,
    ports: BoundPorts.init(),
  )

  if netConfig.extMultiAddrsOnly:
    ## libp2p announces this list as is. NetConfig.init guarantees concrete entries.
    switch.peerInfo.announcedAddrs = netConfig.announcedAddresses

  ## Resolves the configured addresses against the listen addresses libp2p
  ## passes in. After the bind, this gives the announced base. The entries
  ## with a host the operator chose are kept apart for the ENR.
  node.baseMapper = proc(
      listenAddrs: seq[MultiAddress]
  ): Future[seq[MultiAddress]] {.gcsafe, async: (raises: [CancelledError]).} =
    let base = resolveAnnouncedAddresses(node.configuredAnnounced, listenAddrs)
    node.explicitAnnounced = resolveAnnouncedAddresses(
      node.configuredAnnounced.filterIt(not it.isWildcardHost()), listenAddrs
    )
    # A service can run this before the bind, while listenAddrs is empty or port is 0.
    node.baseAnnounced =
      if listenAddrs.len == 0 or listenAddrs.anyIt(it.hasZeroPort()):
        Opt.none(seq[MultiAddress])
      else:
        Opt.some(base)
    return base

  ## The AddressManager puts its mapper first and removes only that one when it stops.
  ## So this mapper runs after the AddressManager, also after a restart.
  switch.peerInfo.addressMappers.add(
    proc(
        addrs: seq[MultiAddress]
    ): Future[seq[MultiAddress]] {.gcsafe, async: (raises: [CancelledError]).} =
      return node.withConfiguredAddresses(addrs)
  )

  # `peerInfo.addrs` at the last change, which is empty before the first commit.
  var lastCommitted = switch.peerInfo.addrs
  switch.peerInfo.addObserver(
    proc(p: PeerInfo) {.gcsafe, raises: [].} =
      # A protocol change also calls this, and it commits no addresses.
      if p.addrs == lastCommitted:
        return
      lastCommitted = p.addrs
      node.copyCommittedAddresses()
  )

  peerManager.setShardGetter(node.getShardsGetter(@[]))

  node.subscriptionManager = SubscriptionManager.new(node)

  return node

proc peerInfo*(node: WakuNode): PeerInfo =
  node.switch.peerInfo

proc peerId*(node: WakuNode): PeerId =
  node.peerInfo.peerId

# TODO: Move to application instance (e.g., the node app)
# TODO: Extend with more relevant info: topics, peers, memory usage, online time, etc
proc info*(node: WakuNode): WakuInfo =
  ## Returns information about the Node, such as what multiaddress it can be reached at.

  let peerInfo = node.switch.peerInfo

  var listenStr: seq[string]
  for address in node.announcedAddresses:
    var fulladdr = $address & "/p2p/" & $peerInfo.peerId
    listenStr &= fulladdr
  let enrUri = node.enr.toUri()
  let wakuInfo =
    WakuInfo(listenAddresses: listenStr, enrUri: enrUri, mixPubKey: node.mixPubKeyHex())
  info "node info", wakuInfo
  return wakuInfo

proc connectToNodes*(
    node: WakuNode, nodes: seq[RemotePeerInfo] | seq[string], source = "api"
) {.async.} =
  ## `source` indicates source of node addrs (static config, api call, discovery, etc)
  # NOTE Connects to the node without a give protocol, which automatically creates streams for relay
  await peer_manager.connectToNodes(node.peerManager, nodes, source = source)

proc disconnectNode*(node: WakuNode, remotePeer: RemotePeerInfo) {.async.} =
  await peer_manager.disconnectNode(node.peerManager, remotePeer)

proc mountMetadata*(
    node: WakuNode, clusterId: uint32, shards: seq[uint16]
): Result[void, string] =
  if not node.wakuMetadata.isNil():
    return err("Waku metadata already mounted, skipping")

  let relayShards = node.getShardsGetter(shards)
  let advertisedShards: GetShards = proc(): seq[uint16] {.closure, gcsafe, raises: [].} =
    ## The metadata spec says edge nodes do not advertise shards: it would
    ## leak their interests. Service nodes do, so edges can pick them by shard.
    let servesShards =
      not node.wakuRelay.isNil() or not node.wakuStore.isNil() or
      not node.wakuFilter.isNil() or not node.wakuLightPush.isNil() or
      not node.wakuLegacyLightPush.isNil()
    if not servesShards:
      return @[]
    return relayShards()
  let metadata = WakuMetadata.new(clusterId, advertisedShards)

  node.wakuMetadata = metadata
  node.peerManager.wakuMetadata = metadata

  let catchRes = catch:
    node.switch.mount(node.wakuMetadata)
  catchRes.isOkOr:
    return err(error.msg)

  return ok()

## Waku AutoSharding
proc mountAutoSharding*(
    node: WakuNode, clusterId: uint16, shards: ShardIds
): Result[void, string] =
  if shards.len == 0:
    return err("could not mount auto sharding: no shards")

  info "Mounting auto sharding", clusterId = clusterId, shards = $shards
  node.wakuAutoSharding = Opt.some(Sharding.init(clusterId, shards))

  return ok()

proc mountAutoSharding*(
    node: WakuNode, clusterId: uint16, shards: seq[uint16]
): Result[void, string] =
  node.mountAutoSharding(clusterId, ShardIds.init(shards))

proc mountAutoSharding*(
    node: WakuNode, clusterId: uint16, shardCount: uint32
): Result[void, string] =
  if shardCount > MaxShardIdCount:
    return err(
      "could not mount auto sharding: " & $shardCount & " shards, the maximum is " &
        $MaxShardIdCount
    )
  node.mountAutoSharding(clusterId, ShardIds.init(shardCount))

proc getMixNodePoolSize*(node: WakuNode): int =
  ## The number of mix pool members a path can use; zero when mix is not mounted.
  if node.wakuMix.isNil():
    return 0
  return node.wakuMix.poolSize()

proc splitMixNodes(
    node: WakuNode, mixnodes: seq[MixNodePubInfo]
): tuple[literals: seq[MixNodePubInfo], names: seq[MixNodeName], dropped: int] =
  ## Splits a mix node list into literal entries, which the pool takes as they
  ## are, and `dns4` names to resolve. Drops a bad multiaddress, and a name when
  ## the node has no resolver.
  var
    literals: seq[MixNodePubInfo]
    names: seq[MixNodeName]
    dropped = 0
  for mixnode in mixnodes:
    let address = MultiAddress.init(mixnode.multiAddr).valueOr:
      debug "Skipping a mix node with an invalid multiaddress",
        multiAddr = mixnode.multiAddr, error = error
      logos_delivery_mix_bootnode_resolve_failures.inc()
      dropped.inc()
      continue
    if not DNS.matchPartial(address):
      literals.add(mixnode)
    elif node.switch.nameResolver.isNil():
      debug "Skipping a mix node given by name: the node has no name resolver",
        multiAddr = mixnode.multiAddr
      logos_delivery_mix_bootnode_resolve_failures.inc()
      dropped.inc()
    else:
      names.add((entry: mixnode, address: address))
  return (literals, names, dropped)

proc literalMixNodes(
    mixnode: MixNodePubInfo, addresses: seq[MultiAddress]
): seq[MixNodePubInfo] =
  ## The pool entries for the addresses one name resolved to. They belong to one
  ## peer and make one member. An answer that is still a name, as a `dnsaddr`
  ## record can return, is skipped: the pool holds literals only.
  var entries: seq[MixNodePubInfo]
  for address in addresses:
    if DNS.matchPartial(address):
      debug "A mix node name resolved to another name, skipping that address",
        multiAddr = mixnode.multiAddr, resolved = $address
      continue
    entries.add(MixNodePubInfo(multiAddr: $address, pubKey: mixnode.pubKey))
  return entries

proc resolveMixNodeName(
    node: WakuNode, name: MixNodeName
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## Resolves one mix node name and adds the node to the pool as soon as it
  ## answers. `false` when the lookup failed or gave no literal address.
  let addresses =
    try:
      await node.switch.nameResolver.resolveMAddress(name.address)
    except CancelledError as exc:
      raise exc
    except CatchableError as exc:
      debug "Failed to resolve a mix node name, skipping it",
        multiAddr = name.entry.multiAddr, error = exc.msg
      return false
  let entries = literalMixNodes(name.entry, addresses)
  if entries.len == 0:
    debug "A mix node name resolved to no literal address, skipping it",
      multiAddr = name.entry.multiAddr
    return false
  if not node.wakuMix.isNil():
    node.wakuMix.addBootNodes(entries)
  return true

proc resolveMixNodeNames(node: WakuNode) {.async: (raises: [CancelledError]).} =
  ## Resolves `mixNodeNames` in the background. Each node joins the pool when its
  ## own name answers, and all lookups share one `MixNodeResolveTimeout`.
  let names = node.mixNodeNames
  let lookups = names.mapIt(node.resolveMixNodeName(it))
  var timedOut = false

  # `allFutures(...).withTimeout` does not cancel its children, so cancel every
  # pending lookup here, also when node stop cancels this task. Keep the names
  # still pending first, so `start` can resume them.
  try:
    timedOut = not (
      await allFutures(lookups.mapIt(FutureBase(it))).withTimeout(MixNodeResolveTimeout)
    )
  finally:
    var pending: seq[MixNodeName]
    for i, lookup in lookups:
      if not lookup.finished():
        pending.add(names[i])
    node.mixNodeNames = pending
    for lookup in lookups:
      if not lookup.finished():
        await lookup.cancelAndWait()

  var resolved = 0
  for i, lookup in lookups:
    if lookup.completed() and lookup.value():
      resolved.inc()
    elif lookup.cancelled():
      debug "Gave up resolving a mix node name, skipping it",
        multiAddr = names[i].entry.multiAddr
  let dropped = names.len - resolved
  if dropped > 0:
    logos_delivery_mix_bootnode_resolve_failures.inc(dropped.int64)
    warn "Dropped mix node names that could not be resolved",
      dropped = dropped,
      resolved = resolved,
      timedOut = timedOut,
      timeout = MixNodeResolveTimeout

proc mixNodesResolved*(node: WakuNode) {.async: (raises: [CancelledError]).} =
  ## Waits until the background lookup of the mix node names has finished.
  if not node.mixNodeResolution.isNil():
    await node.mixNodeResolution.join()

proc mountMix*(
    node: WakuNode,
    clusterId: uint16,
    mixPrivKey: Curve25519Key,
    mixnodes: seq[MixNodePubInfo],
    spamProtection: Opt[SpamProtection] = Opt.none(SpamProtection),
    allowAllAddresses: bool = false,
    keyRotation: bool = false,
): Future[Result[void, string]] {.async.} =
  ## With `allowAllAddresses`, a path can use a mix node at a private, a loopback or
  ## a circuit relay address. With `keyRotation`, mix rotates this node's mix key,
  ## and `mixnodes` is ignored: their configured keys are not the keys rotating
  ## nodes hold, so mix keys come from discovery only. See `WakuMix.new`.
  info "Mounting mix protocol", nodeId = node.info #TODO log the config used

  if node.announcedAddresses.len == 0:
    return err("Trying to mount mix without having announced addresses")

  let localaddrStr = node.announcedAddresses[0].toString().valueOr:
    return err("Failed to convert multiaddress to string.")
  info "local addr", localaddr = localaddrStr

  if keyRotation and mixnodes.len > 0:
    warn "Ignoring configured mix nodes: with mix key rotation, mix keys come from discovery",
      ignored = mixnodes.len
  let configured =
    if keyRotation:
      newSeq[MixNodePubInfo]()
    else:
      mixnodes
  let (literals, names, dropped) = node.splitMixNodes(configured)

  node.wakuMix = WakuMix.new(
    localaddrStr, node.peerManager, clusterId, mixPrivKey, literals, spamProtection,
    allowAllAddresses, keyRotation,
  ).valueOr:
    return err("Waku Mix protocol initialization failed: " & error)
  # A node of a local simulation, a test or a private network may have no
  # AutoNAT peers to ask, so with `allowAllAddresses` it does not wait for them.
  node.mixNeedsReachability = not allowAllAddresses
  #TODO: should we do the below only for exit node? Also, what if multiple protocols use mix?
  node.wakuMix.registerDestReadBehavior(
    WakuLightPushCodec, readLp(lightpush_protocol.DefaultMaxPushResponseSize)
  )
  let catchRes = catch:
    node.switch.mount(node.wakuMix)
  catchRes.isOkOr:
    return err(error.msg)

  if dropped > 0:
    warn "Dropped mix nodes that cannot be resolved", dropped = dropped

  # In the background, so a slow or dead DNS server does not hold the start.
  if names.len > 0:
    node.mixNodeNames = names
    node.mixNodeResolution = node.resolveMixNodeNames()
  return ok()

proc advertiseRecordAfter(
    node: WakuNode, previous: Future[void].Raising([]), version: int
) {.async: (raises: []).} =
  ## Advertises this node's record once the previous advertisement has stopped,
  ## so the newest record is the last one published. Cancelling ends the step
  ## the previous advertisement is in, and its version check stops the rest.
  ## See: https://lip.logos.co/anoncomms/raw/mix-key-rotation.html#4-key-publication
  if not previous.isNil():
    await previous.cancelAndWait()
  if node.recordVersion != version:
    return
  # A record that cannot be put together is not advertised: the one that is
  # advertised stays.
  let parts = (await GetSelfAdvert.request(node.advertCtx)).valueOr:
    error "Failed to collect this node's record; the advertised one stays",
      error = error
    return
  let advert = assembleAdvert(parts).valueOr:
    error "Failed to put this node's record together; the advertised one stays",
      error = error
    return
  await advertiseSelf(
    node.discoveries,
    advert,
    proc(): bool {.gcsafe, raises: [].} =
      node.recordVersion == version,
  )

proc readvertise(node: WakuNode) =
  ## Advertises this node's record in the background, in place of the
  ## advertisement in progress.
  node.recordVersion.inc()
  node.recordAdvertisement =
    node.advertiseRecordAfter(node.recordAdvertisement, node.recordVersion)

proc keepAdvertProvider*(node: WakuNode, provider: GetSelfAdvertProviderHandle) =
  ## Keeps a part of this node's record, provided with `GetSelfAdvert.provideIt`
  ## on `node.advertCtx`, until `stop` removes it. The provider is asked for
  ## the part each time the record is advertised.
  node.advertProviders.add(provider)

proc syncMixAdvertProvider(node: WakuNode) =
  ## Provides this node's mix key as a part of its record while the node can
  ## act as a mix node (`mixHopReady`).
  let wanted = node.advertListener.isSome() and node.mixHopReady()
  let provided = node.mixAdvertProvider.isSome()
  if wanted == provided:
    return
  if not wanted:
    GetSelfAdvert.removeProvider(node.advertCtx, node.mixAdvertProvider.get())
    node.mixAdvertProvider = Opt.none(GetSelfAdvertProviderHandle)
    return
  let registered = GetSelfAdvert.provideIt(node.advertCtx):
    let key = node.wakuMix.currentMixPubKey().valueOr:
      return err("mix holds no key for this node")
    return ok(mixAdvertPart(key))
  let handle = registered.valueOr:
    error "Failed to provide this node's mix key for its record", error = error
    return
  node.mixAdvertProvider = Opt.some(handle)

proc mixAdvertChanged*(node: WakuNode, reason: string) =
  ## Reports that this node's mix part of the record changed: its mix key, or
  ## whether the node can act as a mix node.
  node.syncMixAdvertProvider()
  AdvertChangedEvent.emit(node.advertCtx, AdvertChangedEvent(reason: reason))

proc recordReachability(node: WakuNode, reachability: NetworkReachability) =
  ## Keeps the verdict, and shows it in the gauge.
  node.nodeReachability = reachability
  for state in NetworkReachability:
    logos_delivery_node_reachability.set(
      (state == reachability).int64, labelValues = [enumLabel(state)]
    )

proc setNodeReachability*(node: WakuNode, reachability: NetworkReachability) =
  ## Takes AutoNAT's verdict on this node. A change decides again whether the
  ## node advertises its mix key: a node that is not reachable is no hop for
  ## others. The record changes only when that decision does, or when the first
  ## advert waits for the verdict.
  ## A node that is not reachable also publishes other addresses.
  ## A change of these addresses changes the record too.
  if reachability == node.nodeReachability:
    return
  let before = node.nodeReachability
  let wasHop = node.mixHopReady()
  node.recordReachability(reachability)
  info "Reachability changed", before = $before, now = $reachability
  let addressesChanged = node.refreshPublishedAddresses()
  if node.mixHopReady() != wasHop or not node.advertHold.isNil():
    node.mixAdvertChanged("reachability")
  elif addressesChanged:
    AdvertChangedEvent.emit(node.advertCtx, AdvertChangedEvent(reason: "reachability"))

const MixMembershipAdvertHold* = 2.minutes
  ## How long a mix node holds its first advert back for its Mix RLN membership
  ## and the first AutoNAT verdict.

func mixHopSettled(node: WakuNode): bool =
  ## Whether a mix node knows if it can be a hop: it can prove Mix messages
  ## (`mixAdvertReady`), and AutoNAT gave its first verdict, or the node does
  ## not wait for one.
  node.mixAdvertReady() and (
    not node.mixNeedsReachability or node.nodeReachability != NetworkReachability.Unknown
  )

proc holdsFirstAdvert(node: WakuNode): bool =
  ## Whether the first advert still waits for the Mix RLN membership or the
  ## first AutoNAT verdict. The hold ends here once both are known.
  if node.advertHold.isNil():
    return false
  if not node.mixHopSettled():
    return true
  node.advertHold.cancelSoon()
  node.advertHold = nil
  return false

proc endAdvertHoldAfter(node: WakuNode, hold: Duration) {.async: (raises: []).} =
  try:
    await sleepAsync(hold)
  except CancelledError:
    return
  if node.mixHopReady():
    info "No AutoNAT verdict yet; advertising this node as a mix node", waited = hold
  else:
    notice "This node cannot act as a mix node yet; advertising it without mix",
      waited = hold,
      membershipUsable = node.mixAdvertReady(),
      reachability = $node.nodeReachability
  node.advertHold = nil
  node.readvertise()

proc startRecordAdvertising*(
    node: WakuNode, mixMembershipHold = MixMembershipAdvertHold
) {.async: (raises: []).} =
  ## Advertises this node's record and returns once it is advertised. From then
  ## until `stop`, the record is advertised again in the background each time a
  ## part of it changed, in place of the advertisement in progress.
  ##
  ## With mix key rotation it returns at once, and the first advertisement runs
  ## in the background too.
  ##
  ## A mix node whose Mix RLN membership is not usable yet, or that has no
  ## AutoNAT verdict yet, holds its first advert back until both are known, for
  ## `mixMembershipHold` at most, and this returns at once. A registrar makes a second advert from the same address wait for
  ## up to the advert expiry, so a first advert without the mix key keeps the
  ## node out of the mix pools for that long. The node registers its interest
  ## in the delivery network meanwhile, so it finds peers.
  if node.advertListener.isNone():
    let listening = AdvertChangedEvent.listenIt(node.advertCtx):
      if node.holdsFirstAdvert():
        debug "Holding this node's first advert until it knows if it is a mix node",
          reason = it.reason
        return
      debug "Advertising this node's record again", reason = it.reason
      node.readvertise()
    let listener = listening.valueOr:
      error "Failed to listen for changes of this node's record", error = error
      return
    node.advertListener = Opt.some(listener)
  node.syncMixAdvertProvider()

  if not node.wakuMix.isNil() and not node.wakuRelay.isNil() and not node.mixHopSettled():
    info "Holding this node's first advert until it knows if it is a mix node",
      atMost = mixMembershipHold,
      membershipUsable = node.mixAdvertReady(),
      reachability = $node.nodeReachability
    node.advertHold = node.endAdvertHoldAfter(mixMembershipHold)
    node.recordVersion.inc()
    node.recordAdvertisement = advertiseSelf(node.discoveries, SelfAdvert())

  if not node.wakuMix.isNil() and node.wakuMix.keyRing().isSome():
    # The handler receives the current key at once, if mix holds one.
    node.wakuMix.keyRing().get().setKeyHandler(
      proc(key: Curve25519Key) {.gcsafe, raises: [].} =
        node.mixAdvertChanged("mix key")
    )
    if node.wakuMix.currentMixPubKey().isNone() and node.advertHold.isNil():
      node.readvertise()
    return
  if not node.advertHold.isNil():
    return
  node.readvertise()
  await node.recordAdvertisement

proc stopRecordAdvertising(node: WakuNode) {.async: (raises: []).} =
  ## Ends the advertisement in progress, advertises no further record, and
  ## withdraws the advertised one: with key rotation the stop destroys the mix
  ## key in it, and a backend would publish the record again at the next start.
  if node.advertListener.isNone():
    return
  if not node.wakuMix.isNil() and node.wakuMix.keyRing().isSome():
    node.wakuMix.keyRing().get().setKeyHandler(nil)
  await AdvertChangedEvent.dropListener(node.advertCtx, node.advertListener.get())
  node.advertListener = Opt.none(AdvertChangedEventListener)
  if not node.advertHold.isNil():
    await node.advertHold.cancelAndWait()
    node.advertHold = nil
  node.syncMixAdvertProvider()
  for provider in node.advertProviders:
    GetSelfAdvert.removeProvider(node.advertCtx, provider)
  node.advertProviders = @[]
  node.recordVersion.inc()
  if not node.recordAdvertisement.isNil():
    await node.recordAdvertisement.cancelAndWait()
    node.recordAdvertisement = nil
  await withdrawSelf(node.discoveries)

proc mountKademlia*(
    node: WakuNode, config: KademliaDiscoveryConf
): Result[void, string] =
  if not node.wakuKademlia.isNil():
    return err("WakuKademlia already mounted, skipping")

  let getDiscoveryAddresses: GetDiscoveryAddresses = proc(): seq[MultiAddress] {.
      gcsafe, raises: []
  .} =
    node.discoveryAddresses()
  let wk = WakuKademlia.new(
    node.switch, node.peerManager, config.clusterId, config.bootstrapNodes,
    config.servicesToAdvertise, config.servicesToDiscover, config.randomLookupInterval,
    config.serviceLookupInterval, node.rng, config.kadDhtConfig, config.discoConfig,
    config.clientMode, config.xprPublishing, getDiscoveryAddresses,
  ).valueOr:
    return err("failed to create service discovery: " & error)

  node.wakuKademlia = wk

  let mountRes = catch:
    node.switch.mount(wk.protocol)
  mountRes.isOkOr:
    return err("failed to mount service discovery: " & error.msg)

  return ok()

proc attachDiscovery*(node: WakuNode, discovery: IPeerDiscovery) =
  ## Attach an IPeerDiscovery backend: started after the node is up
  ## (node.start or explicitly by the owner), stopped in node.stop.
  node.discoveries.add(discovery)

## Waku Sync

proc validatePushedMessage(
    node: WakuNode, message: WakuMessage
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Tells whether store sync may archive a message that a peer has pushed; an
  ## error is the reason for a refusal.
  ## A node whose RLN backend validates historic proofs archives only a message
  ## with a `Valid` verdict. Every other node archives each pushed message.
  ## RLN is mounted after store sync, so the plugin is read at each push.
  let plugin = node.rlnPlugin.valueOr:
    return ok()
  if plugin.validateHistoricProof.isNil():
    return ok()

  try:
    let validation = (await plugin.validateHistoricProof(message)).valueOr:
      return err("no RLN verdict: " & $error)
    if validation.verdict != ProofVerdict.Valid:
      return err("RLN verdict is " & $validation.verdict)
    return ok()
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    return err("RLN validation failed: " & exc.msg)

proc mountStoreSync*(
    node: WakuNode,
    cluster: uint16,
    shards: seq[uint16],
    storeSyncRange: uint32,
    storeSyncInterval: uint32,
    storeSyncRelayJitter: uint32,
    maxMessageSize: int,
): Future[Result[void, string]] {.async.} =
  let idsChannel = newAsyncQueue[(SyncID, PubsubTopic, PeerId)](0)
  let wantsChannel = newAsyncQueue[(PeerId)](0)
  let needsChannel = newAsyncQueue[(PeerId, SyncID)](0)

  let recon = ?await SyncReconciliation.new(
    cluster, shards, node.peerManager, node.wakuArchive, storeSyncRange.seconds,
    storeSyncInterval.seconds, storeSyncRelayJitter.seconds, idsChannel, wantsChannel,
    needsChannel,
  )

  node.wakuStoreReconciliation = recon

  let reconMountRes = catch:
    node.switch.mount(node.wakuStoreReconciliation)
  reconMountRes.isOkOr:
    return err(error.msg)

  let transfer = SyncTransfer.new(
    node.peerManager,
    node.wakuArchive,
    idsChannel,
    wantsChannel,
    needsChannel,
    maxMessageSize,
    recon.getEffectiveSyncRange(),
    proc(id: SyncID): PushCheck {.gcsafe, raises: [].} =
      recon.checkPush(id),
    proc(
        message: WakuMessage
    ): Future[Result[void, string]] {.async: (raises: [CancelledError]), gcsafe.} =
      return await node.validatePushedMessage(message),
  )

  node.wakuStoreTransfer = transfer

  let transMountRes = catch:
    node.switch.mount(node.wakuStoreTransfer)
  transMountRes.isOkOr:
    return err(error.msg)

  return ok()

proc reconnectRelayPeers*(node: WakuNode) {.async.} =
  ## Reconnect to previously-seen WakuRelay peers.
  if node.wakuRelay.isNil():
    return
  if not node.peerManager.switch.peerStore.hasPeers(WakuRelayCodec):
    return
  info "Found previous WakuRelay peers. Reconnecting."
  let backoffPeriod =
    node.wakuRelay.parameters.pruneBackoff + chronos.seconds(BackoffSlackTime)
  await node.peerManager.reconnectPeers(WakuRelayCodec, backoffPeriod)

proc selectRandomPeers*(peers: seq[PeerId], numRandomPeers: int): seq[PeerId] =
  var randomPeers = peers
  shuffle(randomPeers)
  return randomPeers[0 ..< min(len(randomPeers), numRandomPeers)]

proc mountRendezvousClient*(node: WakuNode, clusterId: uint16) {.async: (raises: []).} =
  info "Mounting rendezvous client"

  node.wakuRendezvousClient = rendezvous_client.WakuRendezVousClient.new(
    node.switch, node.peerManager, clusterId
  ).valueOr:
    error "Initializing waku rendezvous client failed", error = error
    return

  if node.started:
    await node.wakuRendezvousClient.start()

proc mountRendezvous*(
    node: WakuNode, clusterId: uint16, shards: seq[RelayShard] = @[]
) {.async: (raises: []).} =
  info "Mounting rendezvous discovery protocol"

  let configuredShards = shards.mapIt(it.shardId)

  node.wakuRendezvous = WakuRendezVous.new(
    node.switch,
    node.peerManager,
    clusterId,
    node.getShardsGetter(configuredShards),
    node.getCapabilitiesGetter(),
    node.getWakuPeerRecordGetter(clusterId),
  ).valueOr:
    error "Initializing waku rendezvous failed", error = error
    return

  if node.started:
    try:
      await node.wakuRendezvous.start()
    except CancelledError as exc:
      error "Failed to start wakuRendezvous", error = exc.msg

  try:
    node.switch.mount(node.wakuRendezvous)
  except LPError:
    error "Failed to mount wakuRendezvous", error = getCurrentExceptionMsg()

proc startProvidersAndListeners*(node: WakuNode) =
  RequestRelayShard.setProvider(
    node.brokerCtx,
    proc(
        pubsubTopic: Opt[PubsubTopic], contentTopic: ContentTopic
    ): Result[RequestRelayShard, string] =
      let shard = node.deduceRelayShard(contentTopic, pubsubTopic).valueOr:
        return err($error)
      return ok(RequestRelayShard(relayShard: shard)),
  ).isOkOr:
    error "Can't set provider for RequestRelayShard", error = error

  RequestShardTopicsHealth.setProvider(
    node.brokerCtx,
    proc(topics: seq[PubsubTopic]): Result[RequestShardTopicsHealth, string] =
      var response: RequestShardTopicsHealth

      for shard in topics:
        # Health resolution order:
        # 1. Relay topicsHealth (computed from gossipsub mesh state)
        # 2. If relay is active but topicsHealth hasn't computed yet, UNHEALTHY
        # 3. Otherwise, ask edge filter (via broker; no-op if no provider set)
        var healthStatus = TopicHealth.NOT_SUBSCRIBED

        if not node.wakuRelay.isNil:
          healthStatus =
            node.wakuRelay.topicsHealth.getOrDefault(shard, TopicHealth.NOT_SUBSCRIBED)

        if healthStatus == TopicHealth.NOT_SUBSCRIBED:
          if not node.wakuRelay.isNil and node.wakuRelay.isSubscribed(shard):
            healthStatus = TopicHealth.UNHEALTHY
          else:
            let edgeRes = RequestEdgeShardHealth.request(node.brokerCtx, shard)
            if edgeRes.isOk():
              healthStatus = edgeRes.get().health

        response.topicHealth.add((shard, healthStatus))

      return ok(response),
  ).isOkOr:
    error "Can't set provider for RequestShardTopicsHealth", error = error

  RequestContentTopicsHealth.setProvider(
    node.brokerCtx,
    proc(topics: seq[ContentTopic]): Result[RequestContentTopicsHealth, string] =
      var response: RequestContentTopicsHealth

      for contentTopic in topics:
        var topicHealth = TopicHealth.NOT_SUBSCRIBED

        let shardResult = node.deduceRelayShard(contentTopic, Opt.none(PubsubTopic))

        if shardResult.isOk():
          let shardObj = shardResult.get()
          let pubsubTopic = $shardObj
          if not isNil(node.wakuRelay):
            topicHealth = node.wakuRelay.topicsHealth.getOrDefault(
              pubsubTopic, TopicHealth.NOT_SUBSCRIBED
            )

          if topicHealth == TopicHealth.NOT_SUBSCRIBED:
            let edgeRes = RequestEdgeShardHealth.request(node.brokerCtx, pubsubTopic)
            if edgeRes.isOk():
              topicHealth = edgeRes.get().health

        response.contentTopicHealth.add((topic: contentTopic, health: topicHealth))

      return ok(response),
  ).isOkOr:
    error "Can't set provider for RequestContentTopicsHealth", error = error

  if not node.wakuKademlia.isNil():
    ServicePeersRequest.setProvider(
      node.brokerCtx,
      proc(serviceId: string): Future[Result[ServicePeersRequest, string]] {.async.} =
        let peers = (await node.wakuKademlia.lookupServicePeers(serviceId)).valueOr:
          return err("failed call to lookupServicePeers: " & error)
        return ok(ServicePeersRequest(serviceId: serviceId, peers: peers)),
    ).isOkOr:
      error "Can't set provider for ServicePeersRequest", error = error

proc stopProvidersAndListeners*(node: WakuNode) =
  RequestRelayShard.clearProvider(node.brokerCtx)
  RequestContentTopicsHealth.clearProvider(node.brokerCtx)
  RequestShardTopicsHealth.clearProvider(node.brokerCtx)
  ServicePeersRequest.clearProvider(node.brokerCtx)

proc start*(node: WakuNode) {.async.} =
  ## Starts a created Waku Node and
  ## all its mounted protocols.
  node.stopping = false

  logos_delivery_version.set(1, labelValues = [git_version])
  info "Starting Waku node", version = git_version

  if not node.wakuStoreResume.isNil():
    await node.wakuStoreResume.start()

  if not node.wakuRendezvousClient.isNil():
    await node.wakuRendezvousClient.start()

  node.switch.resumeDials()

  node.recordReachability(NetworkReachability.Unknown)

  ## The AddressManager drops its mappers on stop. Add ours before the services do.
  node.switch.addressManager.removeMapper(node.baseMapper)
  node.switch.addressManager.addMapper(node.baseMapper, AddrSource.Listen)

  ## Binds the transports, resolves peerInfo.addrs, then starts the protocols.
  ## NOTE: This will dispatch gossipsub start to the WakuRelay.start method override
  node.rlnPluginStopped = false
  node.switchStarted = true
  try:
    await node.switch.start()
  except CatchableError as exc:
    ## `started` stays false, so no `stop` follows: stop the loops started above.
    if not node.wakuStoreResume.isNil():
      await node.wakuStoreResume.stopWait()
    if not node.wakuRendezvousClient.isNil():
      await node.wakuRendezvousClient.stopWait()
    node.endRelaySearch()
    raise exc

  ## Copy again: the observer skips an unchanged restart.
  node.copyCommittedAddresses()
  info "Announced addresses resolved", addrs = $node.announcedAddresses

  # Reconnect to known relay peers in the background; it waits a prune backoff
  # and must not block startup.
  node.relayReconnectFut = node.reconnectRelayPeers()

  # Resume the mix node names that a stop left without an answer.
  if not node.mixNodeResolution.isNil() and node.mixNodeResolution.cancelled():
    node.mixNodeResolution = node.resolveMixNodeNames()

  node.started = true

  for discovery in node.discoveries:
    (await discovery.startDiscovery()).isOkOr:
      error "failed to start discovery backend", error = error

  if not node.wakuFilterClient.isNil():
    node.wakuFilterClient.registerPushHandler(
      proc(pubsubTopic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
        MessageSeenEvent.emit(node.brokerCtx, pubsubTopic, msg)
    )

  node.startProvidersAndListeners()

  node.subscriptionManager.start().isOkOr:
    error "failed to start subscription manager", error = error

  info "Node started successfully"

proc stop*(node: WakuNode) {.async.} =
  ## By stopping the switch we are stopping all the underlying mounted protocols
  node.stopping = true
  node.onCommittedAddresses = nil
  node.endRelaySearch()
  defer:
    node.stopping = false

  # Cancel the background relay reconnection (may still be in its backoff wait).
  if not node.relayReconnectFut.isNil():
    await node.relayReconnectFut.cancelAndWait()

  # Cancel the background dial of the configured store nodes.
  if not node.storeNodesConnectFut.isNil():
    await node.storeNodesConnectFut.cancelAndWait()

  # Cancel a mix node name lookup that is still pending.
  if not node.mixNodeResolution.isNil():
    await node.mixNodeResolution.cancelAndWait()

  await node.stopRecordAdvertising()

  await node.subscriptionManager.stop()

  node.stopProvidersAndListeners()

  for discovery in node.discoveries:
    (await discovery.stopDiscovery()).isOkOr:
      error "failed to stop discovery backend", error = error

  ## Protocols stop before the connections close, and one that waits for a dial
  ## to a stalled peer would hold the whole switch stop.
  node.switch.abortDials()

  # TODO: workaround until nim-libp2p-mix snapshots ms.handlers in ExitLayer.runHandler.
  # Stop mix before switch.stop() unmounts service protocols from switch.ms.handlers.
  # Then drop this call and let switch.stop() stop wakuMix via s.ms.stop().
  if not node.wakuMix.isNil():
    await node.wakuMix.stop()

  ## NOTE: This will dispatch gossipsub stop to the WakuRelay.stop method override
  if node.switchStarted:
    await node.switch.stop()
    node.switchStarted = false

  node.peerManager.stop()

  if not node.wakuArchive.isNil():
    await node.wakuArchive.stopWait()

  if not node.wakuStoreResume.isNil():
    await node.wakuStoreResume.stopWait()

  if not node.wakuPeerExchangeClient.isNil() and
      not node.wakuPeerExchangeClient.pxLoopHandle.isNil():
    await node.wakuPeerExchangeClient.pxLoopHandle.cancelAndWait()

  if not node.wakuRendezvousClient.isNil():
    await node.wakuRendezvousClient.stopWait()

  # Stopped last so a failing RLN stop still drains archive and protocol loops.
  if node.rlnPlugin.isSome() and not node.rlnPluginStopped and
      not node.rlnPlugin.get().stop.isNil():
    await node.rlnPlugin.get().stop()
    node.rlnPluginStopped = true

  node.started = false
  node.recordReachability(NetworkReachability.Unknown)
  node.mixFallbacksWarned = {}
  node.baseAnnounced = Opt.none(seq[MultiAddress])
  node.explicitAnnounced = @[]
  node.enrLearnedEndpoint = Opt.none(DiscoveryEndpoint)

proc isReady*(node: WakuNode): Future[bool] {.async: (raises: [CancelledError]).} =
  let plugin = node.rlnPlugin.valueOr:
    return true
  if plugin.isReady.isNil():
    return true
  return await plugin.isReady()
  ## TODO: add other protocol `isReady` checks
