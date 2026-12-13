## The `NodeCliConf` of the CLI and of the library JSON to a `KernelConf`. The
## network preset is expanded here: a set flag wins, and the preset's lists
## follow the node's own.

{.push raises: [].}

import std/[sequtils, strutils], results, stint
import
  logos_delivery/waku/common/utils/parse_size_units,
  logos_delivery/waku/factory/waku_conf,
  tools/confutils/cli_args,
  ../kernel_conf,
  ./[preset_adaptor, waku_conf_adaptor]

proc rejectPresetRlnOverrides(
    n: NodeCliConf, p: NetworkPresetConf, enabled: Opt[bool]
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
  if n.rlnEpochSizeSec.isSome() and n.rlnEpochSizeSec.get() != p.rlnEpochSizeSec:
    return err(
      "network preset mandates its RLN epoch size: cannot relay with a different rln-relay-epoch-sec"
    )
  return ok()

proc toRlnNetworkConf(
    n: NodeCliConf, preset: Opt[NetworkPresetConf]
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
  if n.rlnDisableValidation.isSome():
    rln.validation = not n.rlnDisableValidation.get()
  return ok(rln)

proc toShardingConf(
    n: NodeCliConf, presetSharding: ShardingConf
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

proc toNetworkConf*(
    n: NodeCliConf, preset: Opt[NetworkPresetConf]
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
  var kadBootstrapNodes = n.kadBootstrapNodes & net.discovery.kadBootstrapNodes
  if plugin and preset.isSome() and not preset.get().enableKadDiscovery:
    kadBootstrapNodes.add(entryStaticNodes(preset.get().entryNodes))
  let kademlia =
    if preset.isSome():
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
    discv5BootstrapNodes: net.discovery.discv5BootstrapNodes,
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

func webSocketConf(n: NodeCliConf): Result[Opt[WebSocketConf], string] =
  ## Secure websocket turns websocket on.
  if not n.websocketSupport and not n.websocketSecureSupport:
    return ok(Opt.none(WebSocketConf))
  var secureConf = Opt.none(WebSocketSecureConf)
  if n.websocketSecureSupport:
    if n.websocketSecureKeyPath == "":
      return err("WebSocketSecure enabled but key path is not specified")
    if n.websocketSecureCertPath == "":
      return err("WebSocketSecure enabled but cert path is not specified")
    secureConf = Opt.some(
      WebSocketSecureConf(
        keyPath: n.websocketSecureKeyPath, certPath: n.websocketSecureCertPath
      )
    )
  return ok(Opt.some(WebSocketConf(port: n.websocketPort, secureConf: secureConf)))

proc toTransportConf(n: NodeCliConf): Result[TransportConf, string] =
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
      quic: n.quicSupport,
      quicPort: n.quicPort,
      websocket: ?n.webSocketConf(),
      nat: nat.kind,
      natExtIp: natExtIp,
      extMultiAddrs: n.extMultiAddrs,
      dns4DomainName: n.dns4DomainName,
      dnsNameServers: n.dnsAddrsNameServers,
      circuitRelayClient: n.circuitRelayClient,
    )
  )

proc toNodeConf*(n: NodeCliConf): Result[NodeConf, string] =
  return ok(
    NodeConf(
      nodeKey: n.nodeKey,
      transport: ?n.toTransportConf(),
      peerManager: PeerManagerConf(
        maxConnections: n.maxConnections,
        relayServiceRatio: n.relayServiceRatio,
        colocationLimit: n.colocationLimit,
        relayShardedPeerManagement: n.relayShardedPeerManagement,
        peerPersistence: n.peerPersistence,
      ),
      subscriptions: SubscriptionsConf(shards: n.shards, contentTopics: n.contentTopics),
      archive: ArchiveConf(
        messageDbUrl: n.storeMessageDbUrl,
        messageRetentionPolicy: n.storeMessageRetentionPolicy,
        messageDbVacuum: n.storeMessageDbVacuum,
        maxNumDbConnections: n.storeMaxNumDbConnections,
      ),
      rateLimits: n.rateLimits,
      discovery: DiscoveryNodeConf(
        discv5UdpPort: n.discv5UdpPort,
        enrTreeUrl: n.dnsDiscoveryUrl,
        discv5EnrAutoUpdate: n.discv5EnrAutoUpdate,
        kademliaInPlugin: n.pluginKadDiscovery.get(false),
        kademliaRandomLookupIntervalSec: n.kadRandomLookupIntervalSec,
        kademliaServiceLookupIntervalSec: n.kadServiceLookupIntervalSec,
        peerExchange: n.peerExchange.get(false),
        peerExchangeNode: n.peerExchangeNode,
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
      ),
      log: LogConf(level: n.logLevel, format: n.logFormat, output: n.logOutput),
    )
  )

func toProtocolsConf(n: NodeCliConf): ProtocolsConf =
  ProtocolsConf(
    relay: n.relay.get(false),
    lightpush:
      LightpushConf(enabled: n.lightpush.get(false), lightpushNode: n.lightpushnode),
    filter: FilterConf(enabled: n.filter.get(false), filterNode: n.filternode),
    store: StoreConf(
      enabled: n.store.get(false),
      configuredStoreNodesOnly: n.configuredStoreNodesOnly,
      sync:
        if n.storeSync:
          Opt.some(
            StoreSyncConf(
              intervalSec: n.storeSyncInterval,
              rangeSec: n.storeSyncRange,
              relayJitterSec: n.storeSyncRelayJitter,
            )
          )
        else:
          Opt.none(StoreSyncConf),
      storeNode: n.storenode,
    ),
    mix: kernel_conf.MixConf(
      enabled: n.mix.get(false),
      mixKey: n.mixkey,
      allowAllAddresses: n.mixAllowAllAddresses,
      rlnRegistryId: n.mixRlnRegistryId,
    ),
  )

proc toKernelConf*(n: NodeCliConf): Result[KernelConf, string] =
  let preset = toNetworkPresetConf(n.preset, n.clusterId).valueOr:
    return err("Error determining cluster from preset: " & $error)
  return ok(
    KernelConf(
      networkConf: ?n.toNetworkConf(preset),
      protocolsConf: n.toProtocolsConf(),
      nodeConf: ?n.toNodeConf(),
    )
  )

proc resolveKernelConf*(n: NodeCliConf): Result[KernelConf, string] =
  ## The `KernelConf` of `n`, warning about each flag it ignores.
  let k = n.toKernelConf().valueOr:
    return err("invalid kernel config: " & error)
  logConfigWarnings(n, k)
  return ok(k)

proc toWakuConf*(n: NodeCliConf): Result[WakuConf, string] =
  return (?n.resolveKernelConf()).toWakuConf()

{.pop.}
