import
  libp2p/crypto/crypto,
  libp2p/multiaddress,
  std/[net, sequtils],
  stint,
  chronicles,
  chronos,
  results

import
  logos_delivery/waku/[
    factory/waku_conf,
    factory/networks_config,
    common/logging,
    common/utils/parse_size_units,
    node/peer_manager,
    waku_core/message/default_values,
    waku_core/topics/pubsub_topic,
    waku_core/topics/sharding,
    waku_enr/capabilities,
    persistency/persistency,
    waku_mix,
  ],
  tools/confutils/entry_nodes

import
  ./filter_service_conf_builder,
  ./store_sync_conf_builder,
  ./store_service_conf_builder,
  ./rest_server_conf_builder,
  ./dns_discovery_conf_builder,
  ./discv5_conf_builder,
  ./web_socket_conf_builder,
  ./quic_conf_builder,
  ./metrics_server_conf_builder,
  ./rate_limit_conf_builder,
  ./rln_relay_conf_builder,
  ./mix_conf_builder,
  ./kademlia_discovery_conf_builder,
  ./external_discovery_conf_builder

logScope:
  topics = "waku conf builder"

# Picks up the same -d:git_version=... build flag that cli_args.nim defines.
const git_version {.strdefine.} = "(unknown)"

const
  DefaultMaxConnections = 150
  DefaultRelay: bool = false
    # historical confbuilder default; the node CLI deviates (true)
  DefaultLightPush: bool = false
  DefaultPeerExchange: bool = false
    # historical confbuilder default; the node CLI deviates (true)
  DefaultMix*: bool = false
  DefaultRelayPeerExchange: bool = false
  DefaultRlnDisableValidation: bool = false
  DefaultLogLevel: logging.LogLevel = logging.LogLevel.INFO
  DefaultLogFormat: logging.LogFormat = logging.LogFormat.TEXT
  DefaultLogOutput: string = "" # keep the process-wide destination
  DefaultNatStrategy: string = "none"
  DefaultP2pTcpPort: Port = Port(60000)
  DefaultP2pListenAddress: IpAddress = static parseIpAddress("0.0.0.0")
  DefaultPortsShift: uint16 = 0
  DefaultExtMultiAddrsOnly: bool = false
  DefaultPeerPersistence: bool = false
  DefaultAgentString*: string = "logos-delivery-" & git_version
  DefaultRelayShardedPeerManagement: bool = false
  DefaultRelayServiceRatio: string = "50:50"
  DefaultCircuitRelayClient: bool = false
  DefaultP2pReliability*: bool = true
  DefaultNumShardsInCluster: uint16 = 1
  DefaultShardingConfKind: ShardingConfKind = AutoSharding

type MaxMessageSizeKind* = enum
  mmskNone
  mmskStr
  mmskInt

type MaxMessageSize* = object
  case kind*: MaxMessageSizeKind
  of mmskNone:
    discard
  of mmskStr:
    str*: string
  of mmskInt:
    bytes*: uint64

## `WakuConfBuilder` is a convenient tool to accumulate
## Config parameters to build a `WakuConfig`.
## It provides some type conversion, as well as applying
## defaults in an agnostic manner (for any usage of Waku node)
#
# TODO: Sub protocol builder (eg `StoreServiceConfBuilder`
# is be better defined in the protocol module (eg store)
# and apply good defaults from this protocol PoV and make the
# decision when the dev must specify a value vs when a default
# is fine to have.
#
# TODO: Add default to most values so that when a developer uses
# the builder, it works out-of-the-box
type WakuConfBuilder* = object
  nodeKey: Opt[crypto.PrivateKey]

  clusterId: Opt[uint16]
  shardingConf: Opt[ShardingConfKind]
  numShardsInCluster: Opt[uint16]
  autoshardingShards: Opt[ShardIds]
  extraListenShards: Opt[seq[uint16]]
  subscribeShards: Opt[seq[uint16]]
  protectedShards: Opt[seq[ProtectedShard]]
  contentTopics: Opt[seq[string]]

  # Conf builders
  dnsDiscoveryConf*: DnsDiscoveryConfBuilder
  discv5Conf*: Discv5ConfBuilder
  filterServiceConf*: FilterServiceConfBuilder
  metricsServerConf*: MetricsServerConfBuilder
  restServerConf*: RestServerConfBuilder
  rlnRelayConf*: RlnConfBuilder
  rlnDisableValidation: Opt[bool]
  storeServiceConf*: StoreServiceConfBuilder
  mixConf*: MixConfBuilder
  webSocketConf*: WebSocketConfBuilder
  quicConf*: QuicConfBuilder
  rateLimitConf*: RateLimitConfBuilder
  kademliaDiscoveryConf*: KademliaDiscoveryConfBuilder
  externalDiscoveryConf*: ExternalDiscoveryConfBuilder
  # End conf builders
  relay: Opt[bool]
  lightPush: Opt[bool]
  peerExchange: Opt[bool]
  relayPeerExchange: Opt[bool]
  mix: Opt[bool]

  # TODO: move within a relayConf
  rendezvous: Opt[bool]

  networkPresetConf: Opt[NetworkPresetConf]

  staticNodes: seq[string]
  presetStoreNodes: seq[string]
  presetMix: bool
  configuredStoreNodesOnly: Opt[bool]

  remoteStoreNode: Opt[string]
  remoteLightPushNode: Opt[string]
  remoteFilterNode: Opt[string]
  remotePeerExchangeNode: Opt[string]

  maxMessageSize: MaxMessageSize

  logLevel: Opt[logging.LogLevel]
  logFormat: Opt[logging.LogFormat]
  logOutput: Opt[string]

  natStrategy: Opt[string]
  natDiscoveryTimeoutMs: Opt[uint32]

  p2pTcpPort: Opt[Port]
  p2pListenAddress: Opt[IpAddress]
  portsShift: Opt[uint16]
  dns4DomainName: Opt[string]
  extMultiAddrs: seq[string]
  extMultiAddrsOnly: Opt[bool]

  dnsAddrsNameServers: seq[IpAddress]

  peerPersistence: Opt[bool]
  peerStoreCapacity: Opt[int]
  maxConnections: Opt[int]
  colocationLimit: Opt[int]

  agentString: Opt[string]

  maxRelayPeers: Opt[int]
  relayShardedPeerManagement: Opt[bool]
  relayServiceRatio: Opt[string]
  circuitRelayClient: Opt[bool]

  localStoragePath: Opt[string]

proc init*(T: type WakuConfBuilder): WakuConfBuilder =
  WakuConfBuilder(
    dnsDiscoveryConf: DnsDiscoveryConfBuilder.init(),
    discv5Conf: Discv5ConfBuilder.init(),
    filterServiceConf: FilterServiceConfBuilder.init(),
    metricsServerConf: MetricsServerConfBuilder.init(),
    restServerConf: RestServerConfBuilder.init(),
    rlnRelayConf: RlnConfBuilder.init(),
    storeServiceConf: StoreServiceConfBuilder.init(),
    webSocketConf: WebSocketConfBuilder.init(),
    quicConf: QuicConfBuilder.init(),
    rateLimitConf: RateLimitConfBuilder.init(),
    kademliaDiscoveryConf: KademliaDiscoveryConfBuilder.init(),
    externalDiscoveryConf: ExternalDiscoveryConfBuilder.init(),
  )

proc withNetworkPresetConf*(
    b: var WakuConfBuilder, networkPresetConf: NetworkPresetConf
) =
  b.networkPresetConf = Opt.some(networkPresetConf)

proc withNodeKey*(b: var WakuConfBuilder, nodeKey: crypto.PrivateKey) =
  b.nodeKey = Opt.some(nodeKey)

proc withClusterId*(b: var WakuConfBuilder, clusterId: uint16) =
  b.clusterId = Opt.some(clusterId)

proc withShardingConf*(b: var WakuConfBuilder, shardingConf: ShardingConfKind) =
  b.shardingConf = Opt.some(shardingConf)

proc withNumShardsInCluster*(b: var WakuConfBuilder, numShardsInCluster: uint16) =
  b.numShardsInCluster = Opt.some(numShardsInCluster)

proc withAutoshardingShards*(b: var WakuConfBuilder, shards: seq[uint16]) =
  b.autoshardingShards = Opt.some(ShardIds.init(shards))

proc withExtraListenShards*(b: var WakuConfBuilder, shards: seq[uint16]) =
  b.extraListenShards = Opt.some(shards)

proc withSubscribeShards*(b: var WakuConfBuilder, shards: seq[uint16]) =
  b.subscribeShards = Opt.some(shards)

proc withProtectedShards*(
    b: var WakuConfBuilder, protectedShards: seq[ProtectedShard]
) =
  b.protectedShards = Opt.some(protectedShards)

proc withContentTopics*(b: var WakuConfBuilder, contentTopics: seq[string]) =
  b.contentTopics = Opt.some(contentTopics)

proc withRelay*(b: var WakuConfBuilder, relay: bool) =
  b.relay = Opt.some(relay)

proc withLightPush*(b: var WakuConfBuilder, lightPush: bool) =
  b.lightPush = Opt.some(lightPush)

proc withPeerExchange*(b: var WakuConfBuilder, peerExchange: bool) =
  b.peerExchange = Opt.some(peerExchange)

proc withRelayPeerExchange*(b: var WakuConfBuilder, relayPeerExchange: bool) =
  b.relayPeerExchange = Opt.some(relayPeerExchange)

proc withRendezvous*(b: var WakuConfBuilder, rendezvous: bool) =
  b.rendezvous = Opt.some(rendezvous)

proc withRlnDisableValidation*(b: var WakuConfBuilder, rlnDisableValidation: bool) =
  b.rlnDisableValidation = Opt.some(rlnDisableValidation)

proc withMix*(builder: var WakuConfBuilder, mix: bool) =
  builder.mix = Opt.some(mix)

proc withPresetStoreNodes*(b: var WakuConfBuilder, presetStoreNodes: seq[string]) =
  b.presetStoreNodes = presetStoreNodes

proc withConfiguredStoreNodesOnly*(b: var WakuConfBuilder, only: bool) =
  b.configuredStoreNodesOnly = Opt.some(only)

proc withRemoteStoreNode*(b: var WakuConfBuilder, remoteStoreNode: string) =
  b.remoteStoreNode = Opt.some(remoteStoreNode)

proc withRemoteLightPushNode*(b: var WakuConfBuilder, remoteLightPushNode: string) =
  b.remoteLightPushNode = Opt.some(remoteLightPushNode)

proc withRemoteFilterNode*(b: var WakuConfBuilder, remoteFilterNode: string) =
  b.remoteFilterNode = Opt.some(remoteFilterNode)

proc withRemotePeerExchangeNode*(
    b: var WakuConfBuilder, remotePeerExchangeNode: string
) =
  b.remotePeerExchangeNode = Opt.some(remotePeerExchangeNode)

proc withPeerPersistence*(b: var WakuConfBuilder, peerPersistence: bool) =
  b.peerPersistence = Opt.some(peerPersistence)

proc withPeerStoreCapacity*(b: var WakuConfBuilder, peerStoreCapacity: int) =
  b.peerStoreCapacity = Opt.some(peerStoreCapacity)

proc withMaxConnections*(b: var WakuConfBuilder, maxConnections: int) =
  b.maxConnections = Opt.some(maxConnections)

proc withDnsAddrsNameServers*(
    b: var WakuConfBuilder, dnsAddrsNameServers: seq[IpAddress]
) =
  b.dnsAddrsNameServers.insert(dnsAddrsNameServers)

proc withLogLevel*(b: var WakuConfBuilder, logLevel: logging.LogLevel) =
  b.logLevel = Opt.some(logLevel)

proc withLogFormat*(b: var WakuConfBuilder, logFormat: logging.LogFormat) =
  b.logFormat = Opt.some(logFormat)

proc withLogOutput*(b: var WakuConfBuilder, logOutput: string) =
  b.logOutput = Opt.some(logOutput)

proc withP2pTcpPort*(b: var WakuConfBuilder, p2pTcpPort: Port) =
  b.p2pTcpPort = Opt.some(p2pTcpPort)

proc withP2pTcpPort*(b: var WakuConfBuilder, p2pTcpPort: uint16) =
  b.p2pTcpPort = Opt.some(Port(p2pTcpPort))

proc withPortsShift*(b: var WakuConfBuilder, portsShift: uint16) =
  b.portsShift = Opt.some(portsShift)

proc withP2pListenAddress*(b: var WakuConfBuilder, p2pListenAddress: IpAddress) =
  b.p2pListenAddress = Opt.some(p2pListenAddress)

proc withExtMultiAddrsOnly*(b: var WakuConfBuilder, extMultiAddrsOnly: bool) =
  b.extMultiAddrsOnly = Opt.some(extMultiAddrsOnly)

proc withDns4DomainName*(b: var WakuConfBuilder, dns4DomainName: string) =
  b.dns4DomainName = Opt.some(dns4DomainName)

proc withNatStrategy*(b: var WakuConfBuilder, natStrategy: string) =
  b.natStrategy = Opt.some(natStrategy)

proc withNatDiscoveryTimeoutMs*(b: var WakuConfBuilder, timeoutMs: uint32) =
  b.natDiscoveryTimeoutMs = Opt.some(timeoutMs)

proc withAgentString*(b: var WakuConfBuilder, agentString: string) =
  b.agentString = Opt.some(agentString)

proc withColocationLimit*(b: var WakuConfBuilder, colocationLimit: int) =
  b.colocationLimit = Opt.some(colocationLimit)

proc withRelayServiceRatio*(b: var WakuConfBuilder, relayServiceRatio: string) =
  b.relayServiceRatio = Opt.some(relayServiceRatio)

proc withCircuitRelayClient*(b: var WakuConfBuilder, circuitRelayClient: bool) =
  b.circuitRelayClient = Opt.some(circuitRelayClient)

proc withRelayShardedPeerManagement*(
    b: var WakuConfBuilder, relayShardedPeerManagement: bool
) =
  b.relayShardedPeerManagement = Opt.some(relayShardedPeerManagement)

proc withLocalStoragePath*(b: var WakuConfBuilder, localStoragePath: string) =
  b.localStoragePath = Opt.some(localStoragePath)

proc withExtMultiAddrs*(builder: var WakuConfBuilder, extMultiAddrs: seq[string]) =
  builder.extMultiAddrs = concat(builder.extMultiAddrs, extMultiAddrs)

proc withMaxMessageSize*(builder: var WakuConfBuilder, maxMessageSizeBytes: uint64) =
  builder.maxMessageSize = MaxMessageSize(kind: mmskInt, bytes: maxMessageSizeBytes)

proc withMaxMessageSize*(builder: var WakuConfBuilder, maxMessageSize: string) =
  builder.maxMessageSize = MaxMessageSize(kind: mmskStr, str: maxMessageSize)

proc withStaticNodes*(builder: var WakuConfBuilder, staticNodes: seq[string]) =
  builder.staticNodes = concat(builder.staticNodes, staticNodes)

## Building

proc nodeKey(
    builder: WakuConfBuilder, rng: crypto.Rng
): Result[crypto.PrivateKey, string] =
  if builder.nodeKey.isSome():
    return ok(builder.nodeKey.get())
  else:
    notice "No node key provided, generated a new one; identity will not persist across restarts"
    let nodeKey = crypto.PrivateKey.random(Secp256k1, rng).valueOr:
      error "Failed to generate key", error = error
      return err("Failed to generate key: " & $error)
    return ok(nodeKey)

proc buildShardingConf(
    bShardingConfKind: Opt[ShardingConfKind],
    bNumShardsInCluster: Opt[uint16],
    bAutoshardingShards: Opt[ShardIds],
    bSubscribeShards: Opt[seq[uint16]],
): Result[(ShardingConf, seq[uint16]), string] =
  case bShardingConfKind.get(DefaultShardingConfKind)
  of StaticSharding:
    ok((ShardingConf(kind: StaticSharding), bSubscribeShards.get(@[])))
  of AutoSharding:
    let shardingConf =
      if bAutoshardingShards.isSome():
        let shards = bAutoshardingShards.get()
        if bNumShardsInCluster.isSome() and bNumShardsInCluster.get().int != shards.len:
          return err(
            "autosharding-shards must hold num-shards-in-network: (" &
              $bNumShardsInCluster.get() & ") values, got: " & $shards.len
          )
        if shards.hasDuplicates():
          return err("autosharding-shards must not repeat a shard: " & $shards)
        ShardingConf.autoSharding(shards)
      else:
        ShardingConf.autoSharding(bNumShardsInCluster.get(DefaultNumShardsInCluster))
    let subscribeShards = bSubscribeShards.valueOr:
      toSeq(shardingConf.shards)
    ok((shardingConf, subscribeShards))

proc resolveSubscribeShards(
    shardingConf: ShardingConf,
    clusterId: uint16,
    confShards: seq[uint16],
    contentTopics: seq[string],
): Result[seq[uint16], string] =
  ## With autosharding, add the shards derived from the content topics so that
  ## relay, metadata and the ENR all advertise the same shard set. Static
  ## sharding can't map content topics to shards, so they are ignored there.
  if shardingConf.kind != AutoSharding or shardingConf.shards.len == 0:
    return ok(confShards)

  let autoSharding = Sharding.init(clusterId, shardingConf.shards)
  var shards = confShards
  for contentTopic in contentTopics:
    let shard = autoSharding.getShard(contentTopic).valueOr:
      return
        err("Could not get autoshard for content topic " & contentTopic & ": " & error)
    if shard.shardId notin shards:
      shards.add(shard.shardId)
  return ok(shards)

template checkSetPresetValueToField[T](
    field: var Opt[T], presetVal: T, msg: static string
) =
  ## Set the field to the preset's value, unless the field is already set
  ## (explicit wins). Warn iff the field's existing value differs from the
  ## preset's. No-op if they agree.

  if field.isSome():
    if field.get() != presetVal:
      warn msg, used = field.get(), discarded = presetVal
  else:
    field = Opt.some(presetVal)

proc checkAddPresetValueToField[T](field: var seq[T], presetVals: seq[T]) =
  ## Append the preset's list values to the field's existing list. Lists
  ## concat rather than override; both the user's and the preset's entries
  ## end up in the final list.

  field = field & presetVals

proc applyNetworkPresetConf(builder: var WakuConfBuilder) =
  ## NetworkPresetConf = network presets.
  ## Cascade the chosen preset's values onto builder fields the user hasn't set.
  ## User-set fields stay; preset fills the gaps and warns on conflict (explicit wins).
  ## List fields concat (preset's nodes appended to user's).

  if builder.networkPresetConf.isNone():
    return # If there is no preset given, then nothing to do.

  let networkPresetConf = builder.networkPresetConf.get()

  checkSetPresetValueToField(
    builder.clusterId, networkPresetConf.clusterId,
    "Cluster id was provided alongside a network conf",
  )

  # Apply relay parameters
  if builder.relay.get(DefaultRelay) and networkPresetConf.rlnRelay:
    if networkPresetConf.rlnRelayEthContractAddress == "" and
        builder.rlnRelayConf.enabled == Opt.some(false):
      # The preset's RLN runs on a host's plugin; a node without one may relay
      # without RLN.
      notice "RLN relay is off on this node; the network preset runs it on a host's RLN plugin"
    else:
      checkSetPresetValueToField(
        builder.rlnRelayConf.enabled,
        networkPresetConf.rlnRelay, # true
        "RLN Relay was provided alongside a network conf",
      )
      checkSetPresetValueToField(
        builder.rlnRelayConf.ethContractAddress,
        networkPresetConf.rlnRelayEthContractAddress,
        "RLN Relay ETH Contract Address was provided alongside a network conf",
      )
      checkSetPresetValueToField(
        builder.rlnRelayConf.chainId, networkPresetConf.rlnRelayChainId,
        "RLN Relay Chain Id was provided alongside a network conf",
      )
      checkSetPresetValueToField(
        builder.rlnRelayConf.dynamic, networkPresetConf.rlnRelayDynamic,
        "RLN Relay Dynamic was provided alongside a network conf",
      )
      checkSetPresetValueToField(
        builder.rlnRelayConf.epochSizeSec, networkPresetConf.rlnEpochSizeSec,
        "RLN Epoch Size in Seconds was provided alongside a network conf",
      )
      checkSetPresetValueToField(
        builder.rlnRelayConf.userMessageLimit,
        networkPresetConf.rlnRelayUserMessageLimit,
        "RLN Relay User Message Limit was provided alongside a network conf",
      )
  # End Apply relay parameters

  case builder.maxMessageSize.kind
  of mmskNone:
    builder.withMaxMessageSize(parseCorrectMsgSize(networkPresetConf.maxMessageSize))
  of mmskStr, mmskInt:
    let usedBytes =
      case builder.maxMessageSize.kind
      of mmskInt:
        builder.maxMessageSize.bytes
      of mmskStr:
        parseCorrectMsgSize(builder.maxMessageSize.str)
      of mmskNone:
        0'u64
    if usedBytes != parseCorrectMsgSize(networkPresetConf.maxMessageSize):
      warn "Max Message Size was provided alongside a network conf",
        used = $builder.maxMessageSize, discarded = networkPresetConf.maxMessageSize

  checkSetPresetValueToField(
    builder.shardingConf, networkPresetConf.shardingConf.kind,
    "Sharding Conf was provided alongside a network conf",
  )
  case networkPresetConf.shardingConf.kind
  of AutoSharding:
    if builder.autoshardingShards.isSome():
      notice "autosharding-shards replaces the network preset's shards",
        preset = $networkPresetConf.shardingConf.shards,
        used = $builder.autoshardingShards.get()
    elif builder.numShardsInCluster.isSome():
      let numShards = builder.numShardsInCluster.get()
      if numShards.int != networkPresetConf.shardingConf.numShards:
        warn "Num Shards In Cluster overrides network conf preset",
          used = numShards, discarded = networkPresetConf.shardingConf.numShards
    else:
      builder.autoshardingShards = Opt.some(networkPresetConf.shardingConf.shards)
  of StaticSharding:
    discard

  if builder.extraListenShards.isNone() and networkPresetConf.extraListenShards.len > 0:
    builder.extraListenShards = Opt.some(networkPresetConf.extraListenShards)

  if builder.presetStoreNodes.len == 0:
    builder.presetStoreNodes = networkPresetConf.storeNodes

  checkSetPresetValueToField(
    builder.discv5Conf.enabled, networkPresetConf.discv5Discovery,
    "Discv5 Discovery was provided alongside a network conf",
  )
  checkAddPresetValueToField(
    builder.discv5Conf.bootstrapNodes, networkPresetConf.discv5BootstrapNodes
  )

  # A node's own setting of these wins without a warning: overriding them is a
  # node's choice, not a conflict with the network.
  if builder.rlnDisableValidation.isNone():
    builder.rlnDisableValidation = Opt.some(networkPresetConf.rlnDisableValidation)
  if builder.rendezvous.isNone() and networkPresetConf.rendezvous.isSome():
    builder.rendezvous = networkPresetConf.rendezvous
  if not builder.mixConf.keyRotationSet():
    builder.mixConf.withKeyRotation(networkPresetConf.mixKeyRotation)

  ## A preset may host kademlia on the plugin, but only for a node that named
  ## no kademlia host itself: either flag set keeps the in-process rules below.
  if networkPresetConf.pluginKadDiscovery and
      builder.externalDiscoveryConf.enabled.isNone() and
      builder.kademliaDiscoveryConf.enabled.isNone():
    builder.externalDiscoveryConf.withEnabled(true)

  ## A plugin request names the host, so the preset's in-process default
  ## yields to it instead of colliding (the messaging layer resolves the same
  ## way). An explicit --enable-kad-discovery still collides below.
  if builder.externalDiscoveryConf.enabled != Opt.some(true):
    checkSetPresetValueToField(
      builder.kademliaDiscoveryConf.enabled, networkPresetConf.enableKadDiscovery,
      "Kademlia Discovery was provided alongside a network conf",
    )
  checkAddPresetValueToField(
    builder.kademliaDiscoveryConf.bootstrapNodes, networkPresetConf.kadBootstrapNodes
  )

  # Mounting and the ENR bit read `mixConf`, so the preset's `mix` value only
  # feeds this `info` line and `presetMix`. The Messaging API turns mix on for
  # a preset that runs it (`presetAnonymityLevel`); the user's setting wins.
  builder.presetMix = networkPresetConf.mix
  if builder.mix.isSome() and builder.mix.get() != networkPresetConf.mix:
    info "Mix setting differs from the network conf, the user's setting wins",
      used = builder.mix.get(), preset = networkPresetConf.mix

  # The preset's mix nodes seed the pool after the mount, so a preset node can
  # build a path before discovery finds `MinMixPoolSize` peers with a mix key.
  # A node that rotates its mix key takes mix keys from discovery only, and the
  # preset's keys are not the keys rotating nodes hold, so it takes none.
  if not builder.mixConf.keyRotation():
    var presetMixNodes: seq[MixNodePubInfo]
    for entry in networkPresetConf.mixnodes:
      let mixNode = parseMixNode(entry).valueOr:
        # A preset entry is compiled in: a malformed one is the node's own fault.
        error "Skipping a malformed mix node in the network conf",
          entry = entry, error = error
        continue
      presetMixNodes.add(mixNode)
    builder.mixConf.withMixNodes(presetMixNodes)

  # Process entry nodes from network config - classify and distribute
  if networkPresetConf.entryNodes.len > 0:
    let processed = processEntryNodes(networkPresetConf.entryNodes)
    if processed.isOk():
      let (enrTreeUrls, bootstrapEnrs, staticNodesFromEntry) = processed.get()

      # Set ENRTree URLs for DNS discovery
      if enrTreeUrls.len > 0:
        for url in enrTreeUrls:
          builder.dnsDiscoveryConf.withEnrTreeUrl(url)

      # Set ENR records as bootstrap nodes for discv5
      if bootstrapEnrs.len > 0:
        builder.discv5Conf.withBootstrapNodes(bootstrapEnrs)

      # Add static nodes (multiaddrs and those extracted from ENR entries)
      if staticNodesFromEntry.len > 0:
        builder.withStaticNodes(staticNodesFromEntry)

      # Feed multiaddr entry nodes to the Kademlia bootstrap set as well:
      # kad accepts peerId+multiaddr entries, and on presets whose entry
      # nodes are plain multiaddrs it would otherwise start with empty
      # buckets (nothing bridges static connections into the DHT).
      if staticNodesFromEntry.len > 0:
        if builder.externalDiscoveryConf.enabled == Opt.some(true):
          builder.externalDiscoveryConf.bootstrapNodes.add(staticNodesFromEntry)
        elif networkPresetConf.enableKadDiscovery:
          builder.kademliaDiscoveryConf.bootstrapNodes.add(staticNodesFromEntry)
    else:
      warn "Failed to process entry nodes from network conf", error = processed.error()

proc rejectOverride[T](
    field: Opt[T], presetValue: T, msg: string
): Result[void, string] =
  ## Errors with `msg` if `field` is set to anything other than the preset's value.
  if field.isSome() and field.get() != presetValue:
    return err(msg)
  ok()

proc enforceSecurityConstraints(builder: WakuConfBuilder): Result[void, string] =
  ## Errors if the resolved config violates a security constraint.

  if builder.networkPresetConf.isSome():
    let preset = builder.networkPresetConf.get()
    let relayEnabled = builder.relay.get(DefaultRelay)
    let rlnRelayConf = builder.rlnRelayConf
    let rlnRelayEnabled = rlnRelayConf.enabled.get(DefaultRlnRelayEnabled)

    if relayEnabled and preset.rlnRelay:
      if not rlnRelayEnabled:
        if preset.rlnRelayEthContractAddress == "":
          # RLN on a host's plugin: a node without one relays without RLN.
          return ok()
        return
          err("network preset mandates RLN relay: cannot relay with rln-relay disabled")

      ?rejectOverride(
        rlnRelayConf.ethContractAddress, preset.rlnRelayEthContractAddress,
        "network preset mandates its RLN contract: cannot relay with a different rln-relay-eth-contract-address",
      )
      ?rejectOverride(
        rlnRelayConf.chainId, preset.rlnRelayChainId,
        "network preset mandates its RLN chain id: cannot relay with a different rln-relay-chain-id",
      )
      ?rejectOverride(
        rlnRelayConf.dynamic, preset.rlnRelayDynamic,
        "network preset mandates its RLN membership mode: cannot relay with a different rln-relay-dynamic",
      )
      ?rejectOverride(
        rlnRelayConf.epochSizeSec, preset.rlnEpochSizeSec,
        "network preset mandates its RLN epoch size: cannot relay with a different rln-relay-epoch-sec",
      )

  ok()

func resolvePortsShift(configured: Port, portsShift: uint16): Port =
  ## Fold portsShift into a configured port. Port(0) (auto-assign) is left as-is.
  if configured == Port(0):
    configured
  else:
    Port(configured.uint16 + portsShift)

proc build*(
    builder: var WakuConfBuilder, rng: crypto.Rng = crypto.newRng()
): Result[WakuConf, string] =
  ## Return a WakuConf that contains all mandatory parameters
  ## Applies some sane defaults that are applicable across any usage
  ## of libwaku. It aims to be agnostic so it does not apply a
  ## default when it is opinionated.

  applyNetworkPresetConf(builder)

  # We should not ignore any user-supplied config parameter: the user is
  # allowed to override any preset parameter with any explicit config
  # parameter. However, we do gate config building with an error if any
  # one of these preset overrides is considered a security concern.
  # This eliminates ambiguous behavior such as warning of an override and
  # then ignoring it: either fail-fast or accept the override.
  ?enforceSecurityConstraints(builder)

  let relay =
    if builder.relay.isSome():
      builder.relay.get()
    else:
      debug "Whether to mount relay is not specified, defaulting to not mounting"
      DefaultRelay

  let lightPush =
    if builder.lightPush.isSome():
      builder.lightPush.get()
    else:
      debug "Whether to mount lightPush is not specified, defaulting to not mounting"
      DefaultLightPush

  let peerExchange =
    if builder.peerExchange.isSome():
      builder.peerExchange.get()
    else:
      debug "Whether to mount peerExchange is not specified, defaulting to not mounting"
      DefaultPeerExchange

  let relayPeerExchange = builder.relayPeerExchange.get(DefaultRelayPeerExchange)

  let rlnDisableValidation =
    builder.rlnDisableValidation.get(DefaultRlnDisableValidation)

  let nodeKey = ?nodeKey(builder, rng)

  let clusterId =
    if builder.clusterId.isNone():
      # TODO: ClusterId should never be defaulted, instead, presets
      # should be defined and used
      info "Cluster Id was not specified, defaulting to 0"
      DefaultClusterId
    else:
      builder.clusterId.get().uint16

  let (shardingConf, confShards) = ?buildShardingConf(
    builder.shardingConf, builder.numShardsInCluster, builder.autoshardingShards,
    builder.subscribeShards,
  )
  let contentTopics = builder.contentTopics.get(@[])
  let subscribeShards =
    ?resolveSubscribeShards(shardingConf, clusterId, confShards, contentTopics)
  let protectedShards = builder.protectedShards.get(@[])

  info "Sharding configuration: ",
    shardingConf = $shardingConf, subscribeShards = $ShardIds.init(subscribeShards)

  let maxMessageSizeBytes =
    case builder.maxMessageSize.kind
    of mmskInt:
      builder.maxMessageSize.bytes
    of mmskStr:
      ?parseMsgSize(builder.maxMessageSize.str)
    else:
      debug "Max Message Size not specified, defaulting to DefaultMaxWakuMessageSize",
        default = DefaultMaxWakuMessageSizeStr
      DefaultMaxWakuMessageSize

  # Protocols read up to this size plus DefaultSafetyBufferProtocolOverhead as an int.
  if maxMessageSizeBytes > uint64(int.high - DefaultSafetyBufferProtocolOverhead):
    return err("max message size out of range: " & $maxMessageSizeBytes)

  # Build sub-configs
  var discv5Conf = builder.discv5Conf.build().valueOr:
    return err("Discv5 Conf building failed: " & $error)

  let dnsDiscoveryConf = builder.dnsDiscoveryConf.build().valueOr:
    return err("DNS Discovery Conf building failed: " & $error)

  let filterServiceConf = builder.filterServiceConf.build().valueOr:
    return err("Filter Service Conf building failed: " & $error)

  var metricsServerConf = builder.metricsServerConf.build().valueOr:
    return err("Metrics Server Conf building failed: " & $error)

  var restServerConf = builder.restServerConf.build().valueOr:
    return err("REST Server Conf building failed: " & $error)

  let rlnConfs = builder.rlnRelayConf.build().valueOr:
    return err("RLN Relay Conf building failed: " & $error)

  let storeServiceConf = builder.storeServiceConf.build().valueOr:
    return err("Store Conf building failed: " & $error)

  let mixConf = builder.mixConf.build().valueOr:
    return err("Mix Conf building failed: " & $error)

  var webSocketConf = builder.webSocketConf.build().valueOr:
    return err("WebSocket Conf building failed: " & $error)

  let rateLimit = builder.rateLimitConf.build().valueOr:
    return err("Rate limits Conf building failed: " & $error)

  ## Under a plugin request, kademlia bootstrap peers describe the plugin's
  ## DHT; they must not switch the in-process backend on by themselves.
  if builder.externalDiscoveryConf.enabled == Opt.some(true) and
      builder.kademliaDiscoveryConf.enabled.isNone():
    builder.kademliaDiscoveryConf.enabled = Opt.some(false)

  var kademliaDiscoveryConf = builder.kademliaDiscoveryConf.build(clusterId).valueOr:
    return err("Kademlia Discovery Conf building failed: " & $error)

  let externalDiscoveryConf = builder.externalDiscoveryConf.build(
    builder.kademliaDiscoveryConf.bootstrapNodes
  ).valueOr:
    return err("External Discovery Conf building failed: " & $error)

  ## Internal and external service discovery are the same libp2p protocol,
  ## one hosted in-process and one behind the plugin -- and the external
  ## provider brings its own switch and peer store. Running both would put
  ## this node into the same DHT twice under two identities, advertising the
  ## same services from each. Discv5 is unaffected: it is a different protocol
  ## over a different peer set and stays independent of both.
  ##
  ## Refused rather than silently resolved, because a network preset can turn
  ## kademlia on without the operator naming it, so picking a winner here
  ## would leave them with discovery they did not ask for.
  if kademliaDiscoveryConf.isSome() and externalDiscoveryConf.isSome():
    return err(
      "In-process and plugin-hosted kademlia discovery are mutually exclusive, " &
        "but both are enabled. Note a network preset may have enabled the " &
        "in-process one: pass --enable-kad-discovery=false alongside " &
        "--plugin-kad-discovery to run the plugin instead."
    )

  ## Rendezvous serves only Mix discovery here, and service discovery covers
  ## that, so unless it is set, Rendezvous runs only on a relay node without
  ## service discovery. `mountRendezvous` also mounts the server, which stores
  ## other peers' registrations, and a node without relay (Edge) serves none.
  let rendezvous =
    if builder.rendezvous.isSome():
      builder.rendezvous.get()
    else:
      relay and kademliaDiscoveryConf.isNone() and externalDiscoveryConf.isNone()

  # End - Build sub-configs

  let logLevel =
    if builder.logLevel.isSome():
      builder.logLevel.get()
    else:
      debug "Log Level not specified, defaulting to INFO"
      DefaultLogLevel

  let logFormat =
    if builder.logFormat.isSome():
      builder.logFormat.get()
    else:
      debug "Log Format not specified, defaulting to TEXT"
      DefaultLogFormat

  let logOutput = builder.logOutput.get(DefaultLogOutput)

  # The CLI defaults to "any". This embedded default stays "none",
  # so library nodes probe gateways only when configured to.
  let natStrategyString =
    if builder.natStrategy.isSome():
      builder.natStrategy.get()
    else:
      debug "Nat Strategy is not specified, defaulting to none"
      DefaultNatStrategy

  let natStrategy = parseNatStrategy(natStrategyString).valueOr:
    return err("Invalid NAT strategy: " & error)

  ## Zero is a config error. The NATService also rejects a zero timeout
  ## at switch build, but that error names no CLI flag.
  let natDiscoveryTimeoutMs =
    builder.natDiscoveryTimeoutMs.get(DefaultNatDiscoveryTimeoutMs)
  if natDiscoveryTimeoutMs == 0:
    return err("natDiscoveryTimeoutMs must be greater than 0")

  var p2pTcpPort = builder.p2pTcpPort.get(DefaultP2pTcpPort)

  var quicConf = builder.quicConf.build(p2pTcpPort).valueOr:
    return err("QUIC Conf building failed: " & $error)

  let p2pListenAddress =
    if builder.p2pListenAddress.isSome():
      builder.p2pListenAddress.get()
    else:
      debug "P2P listening address not specified, listening on 0.0.0.0"
      DefaultP2pListenAddress

  let portsShift =
    if builder.portsShift.isSome():
      builder.portsShift.get()
    else:
      debug "Ports Shift is not specified, defaulting to 0"
      DefaultPortsShift

  let dns4DomainName =
    if builder.dns4DomainName.isSome():
      let d = builder.dns4DomainName.get()
      if d.string != "":
        Opt.some(d)
      else:
        Opt.none(string)
    else:
      Opt.none(string)

  var extMultiAddrs: seq[MultiAddress] = @[]
  for s in builder.extMultiAddrs:
    let m = MultiAddress.init(s).valueOr:
      return err("Invalid multiaddress provided: " & s)
    extMultiAddrs.add(m)

  let extMultiAddrsOnly =
    if builder.extMultiAddrsOnly.isSome():
      builder.extMultiAddrsOnly.get()
    else:
      debug "Whether to only announce external multiaddresses is not specified, defaulting to false"
      DefaultExtMultiAddrsOnly

  ## Empty means the host's resolver.
  let dnsAddrsNameServers = builder.dnsAddrsNameServers

  let peerPersistence =
    if builder.peerPersistence.isSome():
      builder.peerPersistence.get()
    else:
      debug "Peer persistence not specified, defaulting to false"
      DefaultPeerPersistence

  let maxConnections =
    if builder.maxConnections.isSome():
      builder.maxConnections.get()
    else:
      debug "Max connections not specified, defaulting to DefaultMaxConnections",
        default = DefaultMaxConnections
      DefaultMaxConnections

  if maxConnections < DefaultMaxConnections:
    warn "max-connections less than DefaultMaxConnections; we suggest using DefaultMaxConnections or more for better connectivity",
      provided = maxConnections, recommended = DefaultMaxConnections

  let agentString = builder.agentString.get(DefaultAgentString)

  let colocationLimit = builder.colocationLimit.get(DefaultColocationLimit)

  # TODO: is there a strategy for experimental features? delete vs promote
  let relayShardedPeerManagement =
    builder.relayShardedPeerManagement.get(DefaultRelayShardedPeerManagement)

  let wakuFlags = CapabilitiesBitfield.init(
    lightpush = lightPush and relay,
    filter = filterServiceConf.isSome,
    store = storeServiceConf.isSome,
    relay = relay,
    sync = storeServiceConf.isSome() and storeServiceConf.get().storeSyncConf.isSome,
    # Advertise Mix only when `mixConf` mounts it, so a preset alone does not
    # make a node claim a capability it does not run, and only with relay: a
    # node without relay (Edge) mounts mix to send through it and is no hop.
    mix = mixConf.isSome() and relay,
  )

  ## A node that serves nothing has no reason to hold routing state for
  ## others: it consumes discovery rather than providing it. Client mode is a
  ## mount-time property of the in-process backend; the plugin ABI has no
  ## equivalent, so a plugin-hosted edge node simply advertises nothing.
  if kademliaDiscoveryConf.isSome() and not wakuFlags.isServiceNode():
    var kadConf = kademliaDiscoveryConf.get()
    kadConf.clientMode = true
    kademliaDiscoveryConf = Opt.some(kadConf)

  # portsShift is consumed here, WakuConf carries final bind ports.
  p2pTcpPort = resolvePortsShift(p2pTcpPort, portsShift)
  if webSocketConf.isSome():
    webSocketConf.get().port = resolvePortsShift(webSocketConf.get().port, portsShift)
  if quicConf.isSome():
    quicConf.get().port = resolvePortsShift(quicConf.get().port, portsShift)
  if discv5Conf.isSome():
    discv5Conf.get().udpPort = resolvePortsShift(discv5Conf.get().udpPort, portsShift)
  if restServerConf.isSome():
    restServerConf.get().port = resolvePortsShift(restServerConf.get().port, portsShift)
  if metricsServerConf.isSome():
    metricsServerConf.get().httpPort =
      resolvePortsShift(metricsServerConf.get().httpPort, portsShift)

  let wakuConf = WakuConf(
    # confs
    storeServiceConf: storeServiceConf,
    filterServiceConf: filterServiceConf,
    discv5Conf: discv5Conf,
    rlnEvmConf: rlnConfs.evm,
    rlnRelay: builder.rlnRelayConf.enabled,
    rlnDisableValidation: rlnDisableValidation,
    metricsServerConf: metricsServerConf,
    restServerConf: restServerConf,
    dnsDiscoveryConf: dnsDiscoveryConf,
    mixConf: mixConf,
    kademliaDiscoveryConf: kademliaDiscoveryConf,
    externalDiscoveryConf: externalDiscoveryConf,
    # end confs
    nodeKey: nodeKey,
    clusterId: clusterId,
    shardingConf: shardingConf,
    contentTopics: contentTopics,
    subscribeShards: subscribeShards,
    extraListenShards: builder.extraListenShards.get(@[]),
    protectedShards: protectedShards,
    relay: relay,
    lightPush: lightPush and relay, # can't mount lightpush without relay
    peerExchangeService: peerExchange,
    rendezvous: rendezvous,
    peerExchangeDiscovery: true,
      # enabling peer exchange client by default for quicker bootstrapping
    presetStoreNodes: builder.presetStoreNodes,
    presetMix: builder.presetMix,
    configuredStoreNodesOnly: builder.configuredStoreNodesOnly.get(false),
    remoteStoreNode: builder.remoteStoreNode,
    remoteLightPushNode: builder.remoteLightPushNode,
    remoteFilterNode: builder.remoteFilterNode,
    remotePeerExchangeNode: builder.remotePeerExchangeNode,
    relayPeerExchange: relayPeerExchange,
    maxMessageSizeBytes: maxMessageSizeBytes,
    logLevel: logLevel,
    logFormat: logFormat,
    logOutput: logOutput,
    # TODO: Separate builders
    endpointConf: EndpointConf(
      natStrategy: natStrategy,
      natDiscoveryTimeoutMs: natDiscoveryTimeoutMs,
      p2pTcpPort: p2pTcpPort,
      dns4DomainName: dns4DomainName,
      p2pListenAddress: p2pListenAddress,
      extMultiAddrs: extMultiAddrs,
      extMultiAddrsOnly: extMultiAddrsOnly,
    ),
    webSocketConf: webSocketConf,
    quicConf: quicConf,
    dnsAddrsNameServers: dnsAddrsNameServers,
    peerPersistence: peerPersistence,
    peerStoreCapacity: builder.peerStoreCapacity,
    maxConnections: maxConnections,
    agentString: agentString,
    colocationLimit: colocationLimit,
    maxRelayPeers: builder.maxRelayPeers,
    relayServiceRatio: builder.relayServiceRatio.get(DefaultRelayServiceRatio),
    rateLimit: rateLimit,
    circuitRelayClient: builder.circuitRelayClient.get(DefaultCircuitRelayClient),
    staticNodes: builder.staticNodes,
    relayShardedPeerManagement: relayShardedPeerManagement,
    wakuFlags: wakuFlags,
    localStoragePath: builder.localStoragePath.get(DefaultStoragePath),
  )

  ?wakuConf.validate()

  return ok(wakuConf)
