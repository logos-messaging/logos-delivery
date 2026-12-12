## The `KernelConfCLI` of the CLI and of the library JSON to a `KernelConf`. The
## network preset is expanded here: a set flag wins, and the preset's lists
## follow the node's own.

{.push raises: [].}

import std/[sequtils, strutils], results, chronicles, stint
import
  logos_delivery/waku/factory/waku_conf,
  logos_delivery/waku/common/utils/parse_size_units,
  tools/confutils/cli_args,
  ../kernel_conf,
  ./[preset_adaptor, waku_conf_adaptor]

proc rejectPresetRlnOverrides(
    n: KernelConfCLI, p: NetworkPresetConf, enabled: Opt[bool]
): Result[void, string] =
  ## A relay node keeps the RLN of a preset that mandates it.
  if not enabled.get(false):
    if p.rlnRelayEthContractAddress == "":
      return ok() # RLN on a host's plugin: a node without one relays without RLN.
    return
      err("network preset mandates RLN relay: cannot relay with rln-relay disabled")
  if n.rlnRelayEthContractAddress != "" and
      n.rlnRelayEthContractAddress != p.rlnRelayEthContractAddress:
    return err(
      "network preset mandates its RLN contract: cannot relay with a different rln-relay-eth-contract-address"
    )
  if n.rlnRelayChainId != 0 and n.rlnRelayChainId.u256 != p.rlnRelayChainId:
    return err(
      "network preset mandates its RLN chain id: cannot relay with a different rln-relay-chain-id"
    )
  if n.rlnRelayDynamic.isSome() and n.rlnRelayDynamic.get() != p.rlnRelayDynamic:
    return err(
      "network preset mandates its RLN membership mode: cannot relay with a different rln-relay-dynamic"
    )
  if n.rlnEpochSizeSec.isSome() and n.rlnEpochSizeSec.get() != p.rlnEpochSizeSec:
    return err(
      "network preset mandates its RLN epoch size: cannot relay with a different rln-relay-epoch-sec"
    )
  return ok()

proc toRlnNetworkConf(
    n: KernelConfCLI, preset: Opt[NetworkPresetConf]
): Result[RlnNetworkConf, string] =
  ## The preset's RLN applies to a relay node only.
  var rln = RlnNetworkConf(enabled: n.rlnRelay)
  if preset.isSome():
    let p = preset.get()
    rln.validation = not p.rlnDisableValidation
    if n.relay.get(false) and p.rlnRelay:
      if not (p.rlnRelayEthContractAddress == "" and n.rlnRelay == Opt.some(false)):
        rln.enabled = Opt.some(n.rlnRelay.get(true))
        rln.ethContractAddress = p.rlnRelayEthContractAddress
        rln.chainId = p.rlnRelayChainId
        rln.dynamic = p.rlnRelayDynamic
        rln.epochSizeSec = p.rlnEpochSizeSec
        rln.userMessageLimit = p.rlnRelayUserMessageLimit
      ?rejectPresetRlnOverrides(n, p, rln.enabled)
  if n.rlnRelayEthContractAddress != "":
    rln.ethContractAddress = n.rlnRelayEthContractAddress
  if n.rlnRelayChainId != 0:
    rln.chainId = n.rlnRelayChainId.u256
  if n.rlnEpochSizeSec.isSome():
    rln.epochSizeSec = n.rlnEpochSizeSec.get()
  if n.rlnRelayDynamic.isSome():
    rln.dynamic = n.rlnRelayDynamic.get()
  if n.rlnDisableValidation.isSome():
    rln.validation = not n.rlnDisableValidation.get()
  return ok(rln)

proc toShardingConf(
    n: KernelConfCLI, presetSharding: ShardingConf
): Result[ShardingConf, string] =
  if n.autoshardingShards.len > 0:
    let shards = n.autoshardingShards
    if n.numShardsInNetwork != 0 and n.numShardsInNetwork.int != shards.len:
      return err(
        "autosharding-shards must hold num-shards-in-network: (" & $n.numShardsInNetwork &
          ") values, got: " & $shards.len
      )
    if ShardIds.init(shards).hasDuplicates():
      return err("autosharding-shards must not repeat a shard: " & $shards)
    return ok(ShardingConf.autoSharding(shards))
  if n.numShardsInNetwork != 0:
    return ok(ShardingConf.autoSharding(numShards = n.numShardsInNetwork))
  return ok(presetSharding)

proc toNetworkConf(
    n: KernelConfCLI, preset: Opt[NetworkPresetConf]
): Result[NetworkConf, string] =
  var net =
    if preset.isSome():
      ?preset.get().toNetworkConf()
    else:
      NetworkConf(discovery: DiscoveryNetworkConf(discv5: false))

  net.clusterId = n.clusterId.get(net.clusterId)
  net.sharding = ?n.toShardingConf(net.sharding)
  if n.maxMessageSize != "":
    net.maxMessageSizeBytes = parseMsgSize(n.maxMessageSize).valueOr:
      return err("invalid max message size: " & error)
  net.protectedShards = n.protectedShards
  if n.extraListenShards.len > 0:
    net.extraListenShards = n.extraListenShards

  net.entryNodes = n.entryNodes & net.entryNodes

  let plugin = n.pluginKadDiscovery.get(false)
  if plugin and n.enableKadDiscovery == Opt.some(true):
    return err(
      "In-process and plugin-hosted kademlia discovery are mutually exclusive: " &
        "pass enable-kad-discovery=false alongside plugin-kad-discovery"
    )
  var kadBootstrapNodes = n.kadBootstrapNodes & net.discovery.kadBootstrapNodes
  if plugin and preset.isSome() and not preset.get().enableKadDiscovery:
    kadBootstrapNodes.add(entryStaticNodes(preset.get().entryNodes))
  let kademlia =
    if plugin:
      true
    elif preset.isSome():
      n.enableKadDiscovery.get(preset.get().enableKadDiscovery)
    else:
      n.enableKadDiscovery.get(kadBootstrapNodes.len > 0)
  let rendezvous =
    if n.rendezvous.isSome() or preset.isNone():
      n.rendezvous
    else:
      preset.get().rendezvous
  net.discovery = DiscoveryNetworkConf(
    discv5: n.discv5Discovery.get(net.discovery.discv5),
    kademlia: kademlia,
    rendezvous: rendezvous,
    kadBootstrapNodes: kadBootstrapNodes,
    discv5BootstrapNodes: n.discv5BootstrapNodes & net.discovery.discv5BootstrapNodes,
  )

  net.rln = ?n.toRlnNetworkConf(preset)

  let keyRotation =
    n.mixKeyRotation.get(preset.isSome() and preset.get().mixKeyRotation)
  var mixNodes = n.mixnodes
  if preset.isSome():
    mixNodes.add(preset.get().presetMixNodes(keyRotation))
  net.mix = MixNetworkConf(
    enabled: preset.isSome() and preset.get().mix,
    nodes: mixNodes,
    keyRotation: keyRotation,
    rlnIdentifierHex: n.mixRlnIdentifierHex,
    rlnMetadataTopic: n.mixRlnMetadataTopic,
  )
  return ok(net)

func toProtocolsConf(n: KernelConfCLI): ProtocolsConf =
  ProtocolsConf(
    relay: n.relay.get(false),
    lightpush:
      LightpushConf(enabled: n.lightpush.get(false), lightpushNode: n.lightpushnode),
    filter: FilterConf(
      enabled: n.filter.get(false),
      subscriptionTimeoutSec: n.filterSubscriptionTimeout,
      maxPeersToServe: n.filterMaxPeersToServe,
      maxCriteria: n.filterMaxCriteria,
      filterNode: n.filternode,
    ),
    store: StoreConf(
      enabled: n.store.get(false),
      configuredStoreNodesOnly: n.configuredStoreNodesOnly,
      sync: kernel_conf.StoreSyncConf(
        enabled: n.storeSync,
        intervalSec: n.storeSyncInterval,
        rangeSec: n.storeSyncRange,
        relayJitterSec: n.storeSyncRelayJitter,
      ),
      resume: n.storeResume,
      storeNode: n.storenode,
    ),
    mix: kernel_conf.MixConf(
      enabled: n.mix.get(false),
      mixKey: n.mixkey,
      allowAllAddresses: n.mixAllowAllAddresses,
      rlnRegistryId: n.mixRlnRegistryId,
    ),
  )

proc toTransportConf(n: KernelConfCLI): Result[TransportConf, string] =
  var nat = NatStrategy(kind: NatNone)
  if n.nat.strip() != "":
    nat = parseNatStrategy(n.nat).valueOr:
      return err("Invalid NAT strategy: " & error)
  let natExtIp =
    if nat.kind == NatExtIp:
      Opt.some(nat.extIp)
    else:
      Opt.none(IpAddress)
  return ok(
    TransportConf(
      address: n.listenAddress,
      tcpPort: n.tcpPort,
      portsShift: n.portsShift,
      quic: n.quicSupport,
      quicPort: n.quicPort,
      websocket: kernel_conf.WebsocketConf(
        enabled: n.websocketSupport,
        port: n.websocketPort,
        secure: n.websocketSecureSupport,
        secureKeyPath: n.websocketSecureKeyPath,
        secureCertPath: n.websocketSecureCertPath,
      ),
      nat: nat.kind,
      natExtIp: natExtIp,
      natDiscoveryTimeoutMs:
        if n.natDiscoveryTimeoutMs != 0:
          n.natDiscoveryTimeoutMs
        else:
          DefaultNatDiscoveryTimeoutMs,
        # Library code builds `KernelConfCLI` directly, where zero means unset.
      extMultiAddrs: n.extMultiAddrs,
      extMultiAddrsOnly: n.extMultiAddrsOnly,
      dns4DomainName: n.dns4DomainName,
      dnsNameServers: n.dnsAddrsNameServers,
      circuitRelayClient: n.circuitRelayClient or n.isRelayClient,
    )
  )

proc toNodeConf(n: KernelConfCLI): Result[NodeConf, string] =
  return ok(
    NodeConf(
      nodeKey: n.nodeKey,
      agentString: n.agentString,
      transport: ?n.toTransportConf(),
      peerManager: PeerManagerConf(
        maxConnections: n.maxConnections,
        relayServiceRatio: n.relayServiceRatio,
        colocationLimit: n.colocationLimit,
        relayShardedPeerManagement: n.relayShardedPeerManagement,
        peerPersistence: n.peerPersistence,
        peerStoreCapacity: n.peerStoreCapacity,
        staticNodes: n.staticNodes,
      ),
      subscriptions: SubscriptionsConf(shards: n.shards, contentTopics: n.contentTopics),
      archive: ArchiveConf(
        messageDbUrl: n.storeMessageDbUrl,
        messageRetentionPolicy: n.storeMessageRetentionPolicy,
        messageDbVacuum: n.storeMessageDbVacuum,
        messageDbMigration: n.storeMessageDbMigration,
        maxNumDbConnections: n.storeMaxNumDbConnections,
      ),
      rateLimits: n.rateLimits,
      discovery: DiscoveryNodeConf(
        discv5UdpPort: n.discv5UdpPort,
        enrTreeUrl: n.dnsDiscoveryUrl,
        discv5EnrAutoUpdate: n.discv5EnrAutoUpdate,
        discv5TableIpLimit: n.discv5TableIpLimit,
        discv5BucketIpLimit: n.discv5BucketIpLimit,
        discv5BitsPerHop: n.discv5BitsPerHop,
        kademliaInPlugin: n.pluginKadDiscovery.get(false),
        kademliaRandomLookupIntervalSec: n.kadRandomLookupIntervalSec,
        kademliaServiceLookupIntervalSec: n.kadServiceLookupIntervalSec,
        peerExchange: n.peerExchange.get(false),
        peerExchangeNode: n.peerExchangeNode,
        relayPeerExchange: n.relayPeerExchange,
      ),
      rln: kernel_conf.RlnConf(
        userMessageLimit: n.rlnRelayUserMessageLimit,
        credPath: n.rlnRelayCredPath,
        credPassword: n.rlnRelayCredPassword,
        credIndex: n.rlnRelayCredIndex,
        ethClientUrls: n.ethClientUrls.mapIt(string(it)),
      ),
      storagePath: n.localStoragePath,
      rest: RestConf(
        enabled: n.rest,
        address: n.restAddress,
        port: n.restPort,
        relayCacheCapacity: n.restRelayCacheCapacity,
        messagingCacheCapacity: n.restMessagingCacheCapacity,
        admin: n.restAdmin,
        allowOrigin: n.restAllowOrigin,
      ),
      metrics: MetricsConf(
        enabled: n.metricsServer,
        address: n.metricsServerAddress,
        port: n.metricsServerPort,
        logging: n.metricsLogging,
      ),
      log: LogConf(level: n.logLevel, format: n.logFormat, output: n.logOutput),
    )
  )

proc toKernelConf*(n: KernelConfCLI): Result[KernelConf, string] =
  let preset = toNetworkPresetConf(n.preset, n.clusterId).valueOr:
    return err("Error determining cluster from preset: " & $error)
  return ok(
    KernelConf(
      networkConf: ?n.toNetworkConf(preset),
      protocolsConf: n.toProtocolsConf(),
      nodeConf: ?n.toNodeConf(),
    )
  )

func ignoredFlagWarnings*(
    n: KernelConfCLI, defaults: KernelConfCLI, k: KernelConf
): seq[string] =
  ## Flags that differ from `defaults` while the feature they configure is off
  ## in `k`, the effective config (CLI, mode and preset applied).
  template changed(field: untyped): bool =
    n.field != defaults.field

  let
    (p, net, t) = (k.protocolsConf, k.networkConf, k.nodeConf.transport)
    store = p.store.enabled
    storeSync = store and p.store.sync.enabled
    filter = p.filter.enabled
    rest = k.nodeConf.rest.enabled
    metrics = k.nodeConf.metrics.enabled
    discv5 = net.discovery.discv5
    webSocket = t.websocket.enabled or t.websocket.secure
    webSocketSecure = t.websocket.secure
    quic = t.quic
    mix = p.mix.enabled
    kad = net.discovery.kademlia
    kadParent = "enable-kad-discovery or --plugin-kad-discovery"
    rln =
      k.rlnEnabled().get(false) and
      (net.rln.ethContractAddress != "" or k.nodeConf.rln.credPath != "")

  # (flag, parent flag, parent enabled, flag set)
  let dependentFlags = [
    (
      "store-message-retention-policy",
      "store",
      store,
      changed(storeMessageRetentionPolicy),
    ),
    ("store-message-db-url", "store", store, changed(storeMessageDbUrl)),
    ("store-message-db-vacuum", "store", store, changed(storeMessageDbVacuum)),
    ("store-message-db-migration", "store", store, changed(storeMessageDbMigration)),
    ("store-max-num-db-connections", "store", store, changed(storeMaxNumDbConnections)),
    ("store-resume", "store", store, changed(storeResume)),
    ("store-sync", "store", store, changed(storeSync)),
    ("store-sync-interval", "store-sync", storeSync, changed(storeSyncInterval)),
    ("store-sync-range", "store-sync", storeSync, changed(storeSyncRange)),
    ("store-sync-relay-jitter", "store-sync", storeSync, changed(storeSyncRelayJitter)),
    (
      "filter-subscription-timeout",
      "filter",
      filter,
      changed(filterSubscriptionTimeout),
    ),
    ("filter-max-peers-to-serve", "filter", filter, changed(filterMaxPeersToServe)),
    ("filter-max-criteria", "filter", filter, changed(filterMaxCriteria)),
    ("rest-address", "rest", rest, changed(restAddress)),
    ("rest-port", "rest", rest, changed(restPort)),
    ("rest-relay-cache-capacity", "rest", rest, changed(restRelayCacheCapacity)),
    ("rest-messaging-cache-capacity", "rest", rest, changed(restMessagingCacheCapacity)),
    ("rest-admin", "rest", rest, changed(restAdmin)),
    ("rest-allow-origin", "rest", rest, changed(restAllowOrigin)),
    ("metrics-server-address", "metrics-server", metrics, changed(metricsServerAddress)),
    ("metrics-server-port", "metrics-server", metrics, changed(metricsServerPort)),
    ("discv5-udp-port", "discv5-discovery", discv5, changed(discv5UdpPort)),
    ("discv5-bootstrap-node", "discv5-discovery", discv5, changed(discv5BootstrapNodes)),
    ("discv5-enr-auto-update", "discv5-discovery", discv5, changed(discv5EnrAutoUpdate)),
    ("discv5-table-ip-limit", "discv5-discovery", discv5, changed(discv5TableIpLimit)),
    ("discv5-bucket-ip-limit", "discv5-discovery", discv5, changed(discv5BucketIpLimit)),
    ("discv5-bits-per-hop", "discv5-discovery", discv5, changed(discv5BitsPerHop)),
    ("websocket-port", "websocket-support", webSocket, changed(websocketPort)),
    (
      "websocket-secure-support",
      "websocket-support",
      webSocket,
      changed(websocketSecureSupport),
    ),
    (
      "websocket-secure-key-path",
      "websocket-secure-support",
      webSocketSecure,
      changed(websocketSecureKeyPath),
    ),
    (
      "websocket-secure-cert-path",
      "websocket-secure-support",
      webSocketSecure,
      changed(websocketSecureCertPath),
    ),
    ("quic-port", "quic-support", quic, changed(quicPort)),
    ("mixkey", "mix", mix, changed(mixkey)),
    ("mixnode", "mix", mix, n.mixnodes.len > 0),
    ("mix-allow-all-addresses", "mix", mix, changed(mixAllowAllAddresses)),
    ("mix-key-rotation", "mix", mix, changed(mixKeyRotation)),
    ("kad-bootstrap-node", kadParent, kad, changed(kadBootstrapNodes)),
    ("kad-random-lookup-interval", kadParent, kad, changed(kadRandomLookupIntervalSec)),
    (
      "kad-service-lookup-interval",
      kadParent,
      kad,
      changed(kadServiceLookupIntervalSec),
    ),
    ("rln-relay-cred-path", "rln-relay", rln, changed(rlnRelayCredPath)),
    ("rln-relay-cred-password", "rln-relay", rln, changed(rlnRelayCredPassword)),
    (
      "rln-relay-eth-client-address",
      "rln-relay",
      rln,
      n.ethClientUrls.mapIt(string(it)) != defaults.ethClientUrls.mapIt(string(it)),
    ),
    (
      "rln-relay-eth-contract-address",
      "rln-relay",
      rln,
      changed(rlnRelayEthContractAddress),
    ),
    ("rln-relay-chain-id", "rln-relay", rln, changed(rlnRelayChainId)),
    (
      "rln-relay-user-message-limit",
      "rln-relay",
      rln,
      changed(rlnRelayUserMessageLimit),
    ),
    ("rln-relay-epoch-sec", "rln-relay", rln, changed(rlnEpochSizeSec)),
    ("rln-relay-membership-index", "rln-relay", rln, changed(rlnRelayCredIndex)),
  ]

  var warnings: seq[string]
  for (flag, parent, parentEnabled, isSet) in dependentFlags:
    if isSet and not parentEnabled:
      warnings.add("--" & flag & " is ignored: --" & parent & " is not enabled")
  return warnings

proc logConfigWarnings*(n: KernelConfCLI, k: KernelConf) =
  let defaults = defaultKernelConf(ModeProtocolFlags()).valueOr:
    return
  for msg in ignoredFlagWarnings(n, defaults, k):
    warn "configuration flag ignored", detail = msg

proc resolveKernelConf*(n: KernelConfCLI): Result[KernelConf, string] =
  ## The `KernelConf` of `n`, warning about each flag it ignores.
  let k = n.toKernelConf().valueOr:
    return err("invalid kernel config: " & error)
  logConfigWarnings(n, k)
  return ok(k)

proc toWakuConf*(n: KernelConfCLI): Result[WakuConf, string] =
  return (?n.resolveKernelConf()).toWakuConf()

{.pop.}
