{.push raises: [].}

import
  std/[importutils, tables, sequtils, os, net, random, sets],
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
  libp2p/protocols/connectivity/relay/relay as circuit_relay,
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
  logos_delivery/waku/net/[bound_ports, net_config],
  ./delivery_dialer,
  ./enr_addresses,
  ./peer_manager,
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

type
  MixNodeName = tuple[entry: MixNodePubInfo, address: MultiAddress]

  # TODO: Move to application instance (e.g., the node app)
  WakuInfo* = object # NOTE One for simplicity, can extend later as needed
    listenAddresses*: seq[string]
    enrUri*: string #multiaddrStrings*: seq[string]
    mixPubKey*: Opt[string]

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
    configuredListenAddrs: seq[MultiAddress]
      ## Listen addresses kept before the first start so restarts rebind Port(0).
    configuredAnnounced: seq[MultiAddress]
      ## Operator-configured addresses. Input of the base mapper.
    baseMapper: AddressMapper
      ## First mapper in the AddressManager. NAT and relay mappers run after it.
    baseAnnounced: Opt[seq[MultiAddress]]
      ## What the base mapper last resolved: the configured addresses made
      ## concrete against the bound listen addresses. None until the first
      ## mapper run of a start, and again after a stop.
    explicitAnnounced: seq[MultiAddress]
      ## The configured addresses with a host the operator chose. A base
      ## entry that is not here stands in for a wildcard bind host.
    enrHost: Opt[IpAddress]
    enrPort: Opt[Port]
      ## What the configuration gives the ENR scalars.
      ## None for a wildcard host or a port the kernel picks.
    filterPushHandlerRegistered: bool
      ## True once `start` installed the node's `MessageSeenEvent` filter push handler.
    providersStarted: bool
      ## True while `startProvidersAndListeners` providers are registered.
    transportActive: bool
      ## True while `start` has transport resources up so `stopTransport` runs once.
    rlnStartupHookRan*: bool
      ## True once `rlnPlugin.onNodeStarted` ran for this node instance.
    rlnMountedFromConf*: bool
      ## True when `mountConfiguredRln` created `rlnPlugin` and `stop` frees it.
    rlnValidatorRegistered*: bool
      ## True once the single dynamic RLN relay validator is registered.
    rlnSpamHandler*: Opt[SpamHandler]
      ## Active spam handler read by the RLN relay validator.
    enrLearnedEndpoint*: Opt[DiscoveryEndpoint]
      ## The endpoint discv5 last learned from its peers. Only a discv5 write
      ## sets it: the record's own host is not evidence of anything, and
      ## reading it back would pin the first host the node ever advertised.
    onCommittedAddresses*: proc() {.gcsafe, raises: [].}
      ## Runs after every copy of the committed addresses.
      ## waku.nim uses it to refresh the ENR.
    started*: bool # Indicates that node has started listening
    switchStarted: bool # Tracks whether `switch.start` ran since the last `switch.stop`
    rlnPluginStopped*: bool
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
    mixReachability*: NetworkReachability
      ## The last AutoNAT verdict on this node: `Unknown` until the first.
    mixNeedsReachability: bool
      ## Whether this node advertises its mix key only while AutoNAT reports
      ## it reachable. Set by `mountMix`: false with `allowAllAddresses`.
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
    bootstrapConnectFut*: Future[void]
      ## The background dial of configured bootstrap and static nodes, or `nil`.
    storeNodesConnectFut*: Future[void]
      ## The background dial of the configured store nodes, or `nil`.
    relayReservationStopped: bool

  SubscriptionManager* = ref object of RootObj
    node*: WakuNode
    shards*: Table[PubsubTopic, ShardSubscription]
    extraListenShards*: seq[PubsubTopic]
      ## Shards every content topic is also subscribed on, receive-only.
      ## Deprecated: removed once Status's shard migration ends, see
      ## https://github.com/status-im/status-go/issues/7498.
    edgeFilterSubStates*: Table[PubsubTopic, EdgeFilterSubState]
    lastSyncedFilterTopics*: Table[PubsubTopic, HashSet[ContentTopic]]
    pendingFilterOps*: seq[Future[void]]
      ## In-flight filter delta and unsubscribe RPCs, separate from peer-add tasks.
    edgeFilterWakeup*: AsyncEvent
    edgeFilterImmediateWake*: AsyncEvent
    edgeFilterPassesStarted*: int
    edgeFilterPassesEnded*: int
    edgeFilterPassEnd*: AsyncEvent
    pausedPingLock*: AsyncLock
    activePausedPingFut*: Future[void]
    activePausedFloor*: Opt[Moment]
    lastPausedEvictedPeers*: HashSet[PeerId]
    pausedDialedPeers*: HashSet[PeerId]
    edgeFilterSubLoopFut*: Future[void]
    edgeFilterConnectionLoopFut*: Future[void]
    edgeFilterPausedPingLoopFut*: Future[void]
    edgeFilterLoopInterval*: Duration
    edgeFilterPausedPingInterval*: Duration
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
  case node.mixReachability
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
      addresses = node.announcedAddresses,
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
  var addrs = newSeq[MultiAddress](0)
  for ma in node.announcedAddresses:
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

proc updateMixSelfHop(node: WakuNode) =
  ## Sets mix's own hop, which closes every reply path, to the first address mix
  ## can encode, in this order: a direct address known from outside, the ENR
  ## endpoint, a relay route known from outside, then the announced set.
  if node.wakuMix.isNil():
    return
  # The hop from before only feeds the log below. Mix has no record to read
  # while it has no mix key, and the hop must still be set then.
  let beforeInfo = node.wakuMix.localMixPubInfo()
  let before =
    if beforeInfo.isOk():
      Opt.some(beforeInfo.get().multiAddr)
    else:
      Opt.none(MultiAddress)
  let wasMissing = node.wakuMix.selfHopMissing()
  let outside = node.enrAddresses()
  var preferred = outside.filterIt(not it.isCircuitRelayMA())
  let baseline = node.enrBaseline()
  if baseline.ip.isSome() and baseline.tcp.isSome():
    let endpoint =
      MultiAddress.init(initTAddress(baseline.ip.get(), baseline.tcp.get()))
    if endpoint.isOk() and endpoint.get() notin outside:
      preferred.add(endpoint.get())
  preferred.add(outside.filterIt(it.isCircuitRelayMA()))
  let chosen = node.wakuMix.updateSelfHop(preferred, node.announcedAddresses)
  if chosen.isNone():
    # Warn once, when the hop goes missing; later commits log at debug.
    if wasMissing:
      debug "Still no announced address can carry mix replies",
        announced = $node.announcedAddresses
    else:
      warn "No announced address can carry mix replies, so this node's mixed sends fail. " &
        "Announce an IPv4 TCP or QUIC-v1 address that peers can reach",
        announced = $node.announcedAddresses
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

proc copyCommittedAddresses*(node: WakuNode) =
  ## Copy the committed peerInfo addresses into announcedAddresses, update mix's
  ## own hop, and refresh the ENR, once the base mapper has resolved the addresses.
  ## A `Waku` installs its own refresh, which also keeps the live discv5 record.
  ## Changed addresses change this node's advertised record too.
  if node.baseAnnounced.isNone():
    return
  let changed = node.announcedAddresses != node.switch.peerInfo.addrs
  node.announcedAddresses = node.switch.peerInfo.addrs
  node.updateMixSelfHop()
  if not node.onCommittedAddresses.isNil():
    node.onCommittedAddresses()
  else:
    node.enr.updateEnrAddresses(
      node.switch.peerInfo.privateKey, node.enrAddresses(), node.enrBaseline()
    ).isOkOr:
      error "failed to refresh the ENR addresses", error = error
  if changed:
    AdvertChangedEvent.emit(node.advertCtx, AdvertChangedEvent(reason: "addresses"))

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
    node.baseAnnounced = Opt.some(base)
    return base
  switch.peerInfo.addObserver(
    proc(p: PeerInfo) {.gcsafe, raises: [].} =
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

proc setMixReachability*(node: WakuNode, reachability: NetworkReachability) =
  ## Takes AutoNAT's verdict on this node. A change decides again whether the
  ## node advertises its mix key: a node that is not reachable is no hop for
  ## others. The record changes only when that decision does, or when the first
  ## advert waits for the verdict.
  if reachability == node.mixReachability:
    return
  let before = node.mixReachability
  let wasHop = node.mixHopReady()
  node.mixReachability = reachability
  if not node.wakuMix.isNil():
    info "Reachability changed", before = $before, now = $reachability
    if node.mixHopReady() != wasHop or not node.advertHold.isNil():
      node.mixAdvertChanged("reachability")

const MixMembershipAdvertHold* = 2.minutes
  ## How long a mix node holds its first advert back for its Mix RLN membership
  ## and the first AutoNAT verdict.

func mixHopSettled(node: WakuNode): bool =
  ## Whether a mix node knows if it can be a hop: it can prove Mix messages
  ## (`mixAdvertReady`), and AutoNAT gave its first verdict, or the node does
  ## not wait for one.
  node.mixAdvertReady() and (
    not node.mixNeedsReachability or node.mixReachability != NetworkReachability.Unknown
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
      reachability = $node.mixReachability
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
      reachability = $node.mixReachability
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

  let wk = WakuKademlia.new(
    node.switch, node.peerManager, config.clusterId, config.bootstrapNodes,
    config.servicesToAdvertise, config.servicesToDiscover, config.randomLookupInterval,
    config.serviceLookupInterval, node.rng, config.kadDhtConfig, config.discoConfig,
    config.clientMode, config.xprPublishing,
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
  if node.providersStarted:
    return
  node.providersStarted = true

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
        if not node.started:
          return err("node is not started")
        let peers = (await node.wakuKademlia.lookupServicePeers(serviceId)).valueOr:
          return err("failed call to lookupServicePeers: " & error)
        return ok(ServicePeersRequest(serviceId: serviceId, peers: peers)),
    ).isOkOr:
      error "Can't set provider for ServicePeersRequest", error = error

proc stopProvidersAndListeners*(node: WakuNode) =
  if not node.providersStarted:
    return
  node.providersStarted = false
  RequestRelayShard.clearProvider(node.brokerCtx)
  RequestContentTopicsHealth.clearProvider(node.brokerCtx)
  RequestShardTopicsHealth.clearProvider(node.brokerCtx)
  ServicePeersRequest.clearProvider(node.brokerCtx)

proc stopTransport*(node: WakuNode) {.async.}

proc quiesceSwitchPeriodicLoops(node: WakuNode) {.async: (raises: []).} =
  for service in node.switch.services:
    await noCancel service.stop(node.switch)

  for holder in node.switch.ms.handlers:
    if holder.protocol of circuit_relay.Relay and holder.protocol.started:
      await noCancel holder.protocol.stop()
      node.relayReservationStopped = true

  privateAccess(AddressManager)
  if not node.switch.addressManager.verifyFut.isNil():
    await noCancel node.switch.addressManager.verifyFut.cancelAndWait()
    node.switch.addressManager.verifyFut = nil

  node.switch.peerStore.close()

proc start*(node: WakuNode, periodicLoops = true) {.async.} =
  ## Starts a created Waku Node and all its mounted protocols.
  ## `periodicLoops` is true by default.

  logos_delivery_version.set(1, labelValues = [git_version])
  info "Starting Waku node", version = git_version

  let alreadyRunning = node.started
  node.transportActive = true
  var startComplete = false
  defer:
    if not startComplete:
      # TODO: workaround nim-libp2p Switch.start skips cleanup on CancelledError.
      await noCancel node.stopTransport()

  node.switch.resumeDials()
  if periodicLoops:
    node.switch.disableQuicDials(false)

  if periodicLoops and not node.wakuStoreResume.isNil():
    await node.wakuStoreResume.start()

  if periodicLoops and not node.wakuRendezvousClient.isNil():
    await node.wakuRendezvousClient.start()

  if not node.wakuArchive.isNil():
    node.wakuArchive.start()

  ## The AddressManager drops its mappers on stop. Add ours before the services do.
  node.switch.addressManager.removeMapper(node.baseMapper)
  node.switch.addressManager.addMapper(node.baseMapper, AddrSource.Listen)

  ## Keep the initial listenAddrs so a restart can fall back to Port(0) if needed.
  if node.configuredListenAddrs.len == 0:
    node.configuredListenAddrs = node.switch.peerInfo.listenAddrs

  ## Binds the transports, resolves peerInfo.addrs, then starts the protocols.
  ## NOTE: This will dispatch gossipsub start to the WakuRelay.start method override
  node.rlnPluginStopped = false
  node.switchStarted = true
  var switchStartFut = node.switch.start()
  try:
    await switchStartFut.join()
  except CancelledError as exc:
    # TODO: workaround nim-libp2p Switch.start orphans startFuts on CancelledError.
    # Shield switch.start via join(), let it settle, then defer calls stopTransport.
    node.switch.abortDials()
    await noCancel switchStartFut.join()
    raise exc
  if switchStartFut.failed() and
      node.switch.peerInfo.listenAddrs != node.configuredListenAddrs:
    ## Rebinding a prior ephemeral port failed; fall back to the configured Port(0).
    node.switch.peerInfo.listenAddrs = node.configuredListenAddrs
    node.switch.addressManager.removeMapper(node.baseMapper)
    node.switch.addressManager.addMapper(node.baseMapper, AddrSource.Listen)
    switchStartFut = node.switch.start()
    try:
      await switchStartFut.join()
    except CancelledError as exc:
      node.switch.abortDials()
      await noCancel switchStartFut.join()
      raise exc
  if switchStartFut.failed():
    raise switchStartFut.error()
  if switchStartFut.cancelled():
    raise newException(CancelledError, "switch start cancelled")

  ## Copy again: the observer skips an unchanged restart.
  node.copyCommittedAddresses()
  info "Announced addresses resolved", addrs = $node.announcedAddresses

  if periodicLoops:
    # Reconnect to known relay peers in the background without blocking startup.
    if node.relayReconnectFut.isNil() or node.relayReconnectFut.finished():
      node.relayReconnectFut = node.reconnectRelayPeers()

    # Resume the mix node names that a stop left without an answer.
    if not node.mixNodeResolution.isNil() and node.mixNodeResolution.cancelled():
      node.mixNodeResolution = node.resolveMixNodeNames()
  else:
    await noCancel node.quiesceSwitchPeriodicLoops()
    if not node.wakuKademlia.isNil() and node.wakuKademlia.protocol.started:
      await noCancel node.wakuKademlia.protocol.stop()
    if not node.wakuMix.isNil() and node.wakuMix.started:
      await noCancel node.wakuMix.stop()

  node.started = true

  if periodicLoops:
    for discovery in node.discoveries:
      (await discovery.startDiscoveryCancellable()).isOkOr:
        error "Failed to start discovery backend", error = error

  if not node.wakuFilterClient.isNil() and not node.filterPushHandlerRegistered:
    node.wakuFilterClient.registerPushHandler(
      proc(pubsubTopic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
        MessageSeenEvent.emit(node.brokerCtx, pubsubTopic, msg)
    )
    node.filterPushHandlerRegistered = true

  node.startProvidersAndListeners()

  node.subscriptionManager.start(periodicLoops = periodicLoops).isOkOr:
    error "Failed to start subscription manager", error = error

  if not alreadyRunning and periodicLoops and node.rlnPlugin.isSome() and
      not node.rlnPlugin.get().resume.isNil():
    node.rlnPlugin.get().resume()

  startComplete = true
  info "Node started successfully"

proc stopTransportInternal(node: WakuNode) {.async.} =
  ## Stops network I/O, discovery, background loops, and RLN RPC.
  ## Keeps `node.started` untouched so `stop()` can clear it only after full teardown.
  let wasTransportActive = node.transportActive

  ## Refuse new dials first so loops stopping below do not start fresh dials.
  node.switch.abortDials()

  # Cancel the background relay reconnection (may still be in its backoff wait).
  if not node.relayReconnectFut.isNil():
    await node.relayReconnectFut.cancelAndWait()
    node.relayReconnectFut = nil

  # Cancel the background dial of configured bootstrap and static nodes.
  if not node.bootstrapConnectFut.isNil():
    await node.bootstrapConnectFut.cancelAndWait()
    node.bootstrapConnectFut = nil

  # Cancel the background dial of the configured store nodes.
  if not node.storeNodesConnectFut.isNil():
    await node.storeNodesConnectFut.cancelAndWait()
    node.storeNodesConnectFut = nil

  await node.peerManager.stopStaticPeersRedial()

  # Cancel a mix node name lookup that is still pending.
  if not node.mixNodeResolution.isNil():
    await node.mixNodeResolution.cancelAndWait()

  await node.stopRecordAdvertising()

  await node.subscriptionManager.stopEdgeFilterLoops()

  if wasTransportActive:
    # TODO: workaround nim-libp2p Switch.stop stops services before ms and conns last.
    # Stopping addressManager stops forgetObserver from running NAT mapping.
    # Closing conns first unblocks stalled Kademlia RPCs and avoids 5 s Mix drains.
    # Stopping wakuMix first prevents ExitLayer from racing HPService unmount.
    node.switch.addressManager.stop()
    await node.switch.connManager.stop()

  for discovery in node.discoveries:
    (await discovery.stopDiscovery()).isOkOr:
      error "Failed to stop discovery backend", error = error

  if wasTransportActive and node.rlnPlugin.isSome() and
      not node.rlnPlugin.get().pause.isNil():
    await node.rlnPlugin.get().pause()

  if not node.wakuMix.isNil() and node.wakuMix.started:
    await node.wakuMix.stop()

  await node.switch.waitAbortedDials()

  if node.relayReservationStopped:
    # TODO: workaround nim-libp2p Relay.stop logs WARN when already stopped.
    privateAccess(circuit_relay.Relay)
    for holder in node.switch.ms.handlers:
      if holder.protocol of circuit_relay.Relay and not holder.protocol.started:
        let doneFut = newFuture[void]("waku.relayReservationStopped")
        doneFut.complete()
        circuit_relay.Relay(holder.protocol).reservationLoop = doneFut
    node.relayReservationStopped = false

  ## NOTE: This will dispatch gossipsub stop to the WakuRelay.stop method override
  if node.switchStarted:
    await node.switch.stop()
    # TODO: workaround nim-libp2p Switch.stop leaves finished futures in acceptFuts.
    privateAccess(Switch)
    node.switch.acceptFuts.setLen(0)
    node.switchStarted = false

  node.peerManager.stop()

  if not node.wakuPeerExchangeClient.isNil() and
      not node.wakuPeerExchangeClient.pxLoopHandle.isNil():
    await node.wakuPeerExchangeClient.pxLoopHandle.cancelAndWait()
    node.wakuPeerExchangeClient.pxLoopHandle = nil

  if not node.wakuRendezvousClient.isNil():
    await node.wakuRendezvousClient.stopWait()

  if not node.wakuStoreResume.isNil():
    await node.wakuStoreResume.stopLoop()

  if not node.wakuArchive.isNil():
    await node.wakuArchive.stopWait()

  node.transportActive = false
  node.baseAnnounced = Opt.none(seq[MultiAddress])
  node.explicitAnnounced = @[]
  node.enrLearnedEndpoint = Opt.none(DiscoveryEndpoint)

proc pauseBackgroundLoops*(node: WakuNode) {.async: (raises: []).} =
  ## Stops periodic background loops, discovery, RLN sync, Mix, and Switch services.
  ## Keeps Switch sockets and active filter subscriptions running.
  node.switch.disableQuicDials(true)
  await node.subscriptionManager.stopEdgeFilterPings()
  node.switch.abortDials()

  if not node.relayReconnectFut.isNil():
    await noCancel node.relayReconnectFut.cancelAndWait()
    node.relayReconnectFut = nil

  if not node.bootstrapConnectFut.isNil():
    await noCancel node.bootstrapConnectFut.cancelAndWait()
    node.bootstrapConnectFut = nil

  if not node.storeNodesConnectFut.isNil():
    await noCancel node.storeNodesConnectFut.cancelAndWait()
    node.storeNodesConnectFut = nil

  await node.peerManager.stopStaticPeersRedial()

  if not node.mixNodeResolution.isNil():
    await noCancel node.mixNodeResolution.cancelAndWait()

  await node.stopRecordAdvertising()

  await node.subscriptionManager.disconnectPausedConnections(
    migrateQuicFilterPeers = false
  )

  for discovery in node.discoveries:
    (await noCancel discovery.stopDiscovery()).isOkOr:
      error "Failed to stop discovery backend", error = error

  if node.rlnPlugin.isSome() and not node.rlnPlugin.get().pause.isNil():
    await noCancel node.rlnPlugin.get().pause()

  if not node.wakuMix.isNil() and node.wakuMix.started:
    await noCancel node.wakuMix.stop()

  await node.quiesceSwitchPeriodicLoops()

  await node.peerManager.pauseLoops()

  if not node.wakuPeerExchangeClient.isNil() and
      not node.wakuPeerExchangeClient.pxLoopHandle.isNil():
    await noCancel node.wakuPeerExchangeClient.pxLoopHandle.cancelAndWait()
    node.wakuPeerExchangeClient.pxLoopHandle = nil

  if not node.wakuRendezvousClient.isNil():
    await noCancel node.wakuRendezvousClient.stopWait()

  await node.switch.waitAbortedDials()
  node.switch.resumeDials()
  node.switch.disableQuicDials(true)

  try:
    await noCancel node.subscriptionManager.enterKeepReceivingEdgeFilter()
  except CatchableError as exc:
    error "Failed to enter keepReceiving filter state", error = exc.msg

proc resumeBackgroundLoops*(
    node: WakuNode
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Restarts the node-level services and loops stopped by `pauseBackgroundLoops`.
  node.switch.uncapConnections()
  node.switch.disableQuicDials(false)
  node.switch.peerStore.startAddressPruning()

  privateAccess(AddressManager)
  if node.switch.addressManager.started and node.switch.addressManager.verifyFut.isNil():
    node.switch.addressManager.triggerVerification()

  for holder in node.switch.ms.handlers:
    if holder.protocol of circuit_relay.Relay and not holder.protocol.started:
      await holder.protocol.start()
  node.relayReservationStopped = false

  for service in node.switch.services:
    try:
      await service.start(node.switch)
    except CancelledError as exc:
      raise exc
    except CatchableError as exc:
      return err("failed to restart switch service: " & exc.msg)

  if not node.wakuMix.isNil() and not node.wakuMix.started:
    await node.wakuMix.start()

  if not node.wakuRendezvousClient.isNil():
    await node.wakuRendezvousClient.start()

  if not node.mixNodeResolution.isNil() and node.mixNodeResolution.cancelled():
    node.mixNodeResolution = node.resolveMixNodeNames()

  for discovery in node.discoveries:
    (await discovery.startDiscoveryCancellable()).isOkOr:
      return err("failed to restart discovery backend: " & error)

  (await noCancel node.subscriptionManager.resumeEdgeFilterAsync()).isOkOr:
    return err("failed to resume edge filter loops: " & error)

  if node.rlnPlugin.isSome() and not node.rlnPlugin.get().resume.isNil():
    node.rlnPlugin.get().resume()

  return ok()

proc stopTransport*(node: WakuNode) {.async.} =
  ## Stops network I/O, discovery, background loops, and RLN RPC.
  ## Keeps broker providers, subscriptions, and RLN credentials for restart.
  await node.stopTransportInternal()
  node.started = false

proc stop*(node: WakuNode) {.async.} =
  ## Stops the node, tears down providers and subscriptions, and frees RLN.
  await node.stopTransportInternal()
  await node.subscriptionManager.stop()
  node.stopProvidersAndListeners()

  if not node.wakuArchive.isNil():
    await node.wakuArchive.stopWait()

  if not node.wakuStoreResume.isNil():
    await node.wakuStoreResume.stopWait()

  # Stopped last so a failing RLN stop still drains archive and protocol loops.
  if node.rlnPlugin.isSome():
    let plugin = node.rlnPlugin.get()
    let alreadyStopped = node.rlnPluginStopped
    if node.rlnMountedFromConf:
      node.rlnPlugin = Opt.none(RlnPlugin)
      node.rlnMountedFromConf = false
    node.rlnStartupHookRan = false
    node.rlnPluginStopped = true
    if not alreadyStopped and not plugin.stop.isNil():
      await plugin.stop()

  node.started = false

proc isReady*(node: WakuNode): Future[bool] {.async: (raises: [CancelledError]).} =
  let plugin = node.rlnPlugin.valueOr:
    return true
  if plugin.isReady.isNil():
    return true
  return await plugin.isReady()
  ## TODO: add other protocol `isReady` checks
