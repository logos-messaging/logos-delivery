## The `NodeCliConf` of the CLI and of the library JSON to a `KernelConf`. The
## network preset is expanded here: a set flag wins, and the preset's lists
## follow the node's own.

{.push raises: [].}

import std/[sequtils, strutils], results, chronicles, stint
import
  logos_delivery/waku/common/utils/parse_size_units,
  logos_delivery/waku/factory/waku_conf,
  tools/confutils/cli_args,
  ../kernel_conf,
  ./[preset_adaptor, waku_conf_adaptor]

logScope:
  topics = "conf"

proc warnOverride[T](used: Opt[T], preset: T, msg: static string) =
  ## A set flag wins over the preset; say so when they differ.
  if used.isSome() and used.get() != preset:
    warn msg, used = used.get(), discarded = preset

proc warnPresetOverrides(n: NodeCliConf, preset: NetworkConf) =
  warnOverride(
    n.clusterId, preset.clusterId, "Cluster id was provided alongside a network conf"
  )
  if n.maxMessageSize != "":
    let used = parseMsgSize(n.maxMessageSize).valueOr(preset.maxMessageSizeBytes)
    warnOverride(
      Opt.some(used),
      preset.maxMessageSizeBytes,
      "Max Message Size was provided alongside a network conf",
    )
  if preset.sharding.kind == AutoSharding:
    if n.autoshardingShards.len > 0:
      notice "autosharding-shards replaces the network preset's shards",
        preset = $preset.sharding.shards, used = $n.autoshardingShards
    elif n.numShardsInNetwork != 0:
      warnOverride(
        Opt.some(int(n.numShardsInNetwork)),
        preset.sharding.numShards,
        "Num Shards In Cluster overrides network conf preset",
      )
  warnOverride(
    n.discv5Discovery, preset.discovery.discv5,
    "Discv5 Discovery was provided alongside a network conf",
  )
  warnOverride(
    n.enableKadDiscovery, preset.discovery.kademlia,
    "Kademlia Discovery was provided alongside a network conf",
  )
  if n.relay.get(false) and preset.rln.required:
    warnOverride(
      n.rlnRelayUserMessageLimit, preset.rln.userMessageLimit,
      "RLN Relay User Message Limit was provided alongside a network conf",
    )

proc rejectPresetRlnOverrides(
    n: NodeCliConf, preset: RlnNetworkConf, enabled: bool
): Result[void, string] =
  ## A relay node keeps the RLN of a preset that mandates it.
  if not enabled:
    return
      err("network preset mandates RLN relay: cannot relay with rln-relay disabled")
  if n.rlnRelayEthContractAddress != "" and
      n.rlnRelayEthContractAddress != preset.ethContractAddress:
    return err(
      "network preset mandates its RLN contract: cannot relay with a different rln-relay-eth-contract-address"
    )
  if n.rlnRelayChainId != 0 and n.rlnRelayChainId.u256 != preset.chainId:
    return err(
      "network preset mandates its RLN chain id: cannot relay with a different rln-relay-chain-id"
    )
  if n.rlnEpochSizeSec.isSome() and n.rlnEpochSizeSec.get() != preset.epochSizeSec:
    return err(
      "network preset mandates its RLN epoch size: cannot relay with a different rln-relay-epoch-sec"
    )
  return ok()

proc toRlnNetworkConf(
    n: NodeCliConf, preset: RlnNetworkConf
): Result[RlnNetworkConf, string] =
  ## The preset's RLN applies to a relay node only.
  var rln = preset
  if not (n.relay.get(false) and preset.required):
    rln = RlnNetworkConf(required: preset.required, validation: preset.validation)
    rln.enabled = n.rlnRelay
  elif preset.ethContractAddress == "" and n.rlnRelay == Opt.some(false):
    notice "RLN relay is off on this node; the network preset runs it on a host's RLN plugin"
    rln.enabled = n.rlnRelay
  else:
    rln.enabled = Opt.some(n.rlnRelay.get(true))
    ?rejectPresetRlnOverrides(n, preset, rln.enabled.get())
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
        "autosharding-shards must hold num-shards-in-network values: " &
          $n.numShardsInNetwork & ", got: " & $shards.len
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

  if preset.isSome():
    n.warnPresetOverrides(net)
  net.clusterId = n.clusterId.get(net.clusterId)
  net.sharding = ?n.toShardingConf(net.sharding)
  if n.maxMessageSize != "":
    net.maxMessageSizeBytes = parseMsgSize(n.maxMessageSize).valueOr:
      return err("invalid max message size: " & error)
  net.protectedShards = n.protectedShards
  if n.extraListenShards.len > 0:
    net.extraListenShards = n.extraListenShards

  let presetEntryNodes = net.entryNodes
  net.entryNodes = n.entryNodes & net.entryNodes

  var kadNodes = n.kadBootstrapNodes & net.discovery.kadBootstrapNodes
  if n.pluginKadDiscovery.get(false) and preset.isSome() and not net.discovery.kademlia:
    kadNodes.add(entryStaticNodes(presetEntryNodes))
  net.discovery.kadBootstrapNodes = kadNodes
  # Without a preset, bootstrap nodes turn Kademlia on.
  net.discovery.kademlia = n.enableKadDiscovery.get(
    net.discovery.kademlia or (preset.isNone() and kadNodes.len > 0)
  )
  if n.rendezvous.isSome():
    net.discovery.rendezvous = n.rendezvous
  net.discovery.discv5 = n.discv5Discovery.get(net.discovery.discv5)

  net.rln = ?n.toRlnNetworkConf(net.rln)

  net.mix.keyRotation = n.mixKeyRotation.get(net.mix.keyRotation)
  net.mix.nodes = n.mixnodes & net.mix.nodes
  net.mix.rlnIdentifierHex = n.mixRlnIdentifierHex
  net.mix.rlnMetadataTopic = n.mixRlnMetadataTopic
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

func restServerConf(n: NodeCliConf): Result[Opt[RestServerConf], string] =
  if not n.rest:
    return ok(Opt.none(RestServerConf))
  # A capacity of 0 drops every message, and relay cache eviction crashes on it.
  if n.restRelayCacheCapacity == 0:
    return err("restServer.relayCacheCapacity must be at least 1")
  if n.restMessagingCacheCapacity == 0:
    return err("restServer.messagingCacheCapacity must be at least 1")
  return ok(
    Opt.some(
      RestServerConf(
        allowOrigin: n.restAllowOrigin,
        listenAddress: n.restAddress,
        port: Port(n.restPort),
        admin: n.restAdmin,
        relayCacheCapacity: n.restRelayCacheCapacity,
        messagingCacheCapacity: n.restMessagingCacheCapacity,
      )
    )
  )

proc toTransportConf(n: NodeCliConf): Result[TransportConf, string] =
  var nat = NatStrategy(kind: NatNone)
  if n.nat.strip() != "":
    nat = parseNatStrategy(n.nat).valueOr:
      return err("Invalid NAT strategy: " & error)
  return ok(
    TransportConf(
      address: n.listenAddress,
      tcpPort: n.tcpPort,
      quic: n.quicSupport,
      quicPort: n.quicPort,
      websocket: ?n.webSocketConf(),
      nat: nat,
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
        # An unset ratio takes NodeConf's default, as the builder did.
        relayServiceRatio:
          if n.relayServiceRatio == "":
            PeerManagerConf().relayServiceRatio
          else:
            n.relayServiceRatio,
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
      rest: ?n.restServerConf(),
      metrics:
        if n.metricsServer:
          Opt.some(
            MetricsServerConf(
              httpAddress: n.metricsServerAddress, httpPort: Port(n.metricsServerPort)
            )
          )
        else:
          Opt.none(MetricsServerConf),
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
