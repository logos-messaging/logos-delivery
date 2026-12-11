## The `KernelConfCLI` of the CLI and of the library JSON to a `KernelConf`. The
## network preset is expanded here, with the rules of `WakuConfBuilder`: a set
## flag wins, and the preset's lists follow the node's own.

{.push raises: [].}

import std/[sequtils, strutils], results, stint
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
    rln.validation = not preset.get().rlnDisableValidation
    let p = preset.get()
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
    if shards.deduplicate().len != shards.len:
      return err("autosharding-shards must not repeat a shard: " & $shards)
    return ok(ShardingConf.autoSharding(shards))
  if n.numShardsInNetwork != 0:
    return ok(ShardingConf.autoSharding(numShards = n.numShardsInNetwork))
  return ok(presetSharding)

proc toNetworkConf(
    n: KernelConfCLI, preset: Opt[NetworkPresetConf], relay: bool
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

  var entryNodes = n.staticNodes & n.entryNodes
  if n.dnsDiscoveryUrl != "":
    entryNodes.add(n.dnsDiscoveryUrl)
  net.entryNodes = entryNodes & net.entryNodes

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
  let presetRendezvous =
    if preset.isSome():
      preset.get().rendezvous
    else:
      Opt.none(bool)
  net.discovery = DiscoveryNetworkConf(
    discv5: n.discv5Discovery.get(net.discovery.discv5),
    kademlia: kademlia,
    rendezvous: n.rendezvous.get(presetRendezvous.get(relay and not kademlia)),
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
      networkConf: ?n.toNetworkConf(preset, n.relay.get(false)),
      protocolsConf: n.toProtocolsConf(),
      nodeConf: ?n.toNodeConf(),
    )
  )

proc toWakuConfViaKernelConf*(n: KernelConfCLI): Result[WakuConf, string] =
  ## `toWakuConf` through `KernelConf`.
  let conf = ?(?n.toKernelConf()).toWakuConf()
  logConfigWarnings(n, conf)
  return ok(conf)

{.pop.}
