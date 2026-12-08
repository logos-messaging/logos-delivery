## The `WakuNodeConf` of the CLI and of the library JSON to a `KernelConf`. The
## network preset is expanded here, with the rules of `WakuConfBuilder`: a set
## flag wins, and the preset's lists follow the node's own.

{.push raises: [].}

import std/[sequtils, strutils], results, stint
import
  logos_delivery/waku/factory/[waku_conf, conf_builder/conf_builder],
  logos_delivery/waku/common/utils/parse_size_units,
  tools/confutils/cli_args,
  ../kernel,
  ./[preset_adaptor, waku_conf_adaptor]

proc rejectPresetRlnOverrides(
    n: WakuNodeConf, p: NetworkPresetConf, enabled: Opt[bool]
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
    n: WakuNodeConf, preset: Opt[NetworkPresetConf]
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
    n: WakuNodeConf, presetSharding: ShardingConf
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
    n: WakuNodeConf, preset: Opt[NetworkPresetConf], relay: bool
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

func toProtocolsConf(n: WakuNodeConf): ProtocolsConf =
  ProtocolsConf(
    relay: n.relay.get(false),
    lightpush:
      LightpushConf(enabled: n.lightpush.get(false), lightpushNode: n.lightpushnode),
    filter: FilterConf(
      enabled: n.filter.get(false),
      subscriptionTimeoutSec: n.filterSubscriptionTimeout,
      filterNode: n.filternode,
    ),
    store: StoreConf(
      enabled: n.store.get(false),
      configuredStoreNodesOnly: n.configuredStoreNodesOnly,
      sync: kernel.StoreSyncConf(
        enabled: n.storeSync,
        intervalSec: n.storeSyncInterval,
        rangeSec: n.storeSyncRange,
        relayJitterSec: n.storeSyncRelayJitter,
      ),
    ),
    mix: kernel.MixConf(
      enabled: n.mix.get(false),
      mixKey: n.mixkey,
      allowAllAddresses: n.mixAllowAllAddresses,
      rlnRegistryId: n.mixRlnRegistryId,
    ),
  )

proc toTransportConf(n: WakuNodeConf): Result[TransportConf, string] =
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
      websocket: kernel.WebsocketConf(
        enabled: n.websocketSupport,
        port: n.websocketPort,
        secure: n.websocketSecureSupport,
        secureKeyPath: n.websocketSecureKeyPath,
        secureCertPath: n.websocketSecureCertPath,
      ),
      nat: nat.kind,
      natExtIp: natExtIp,
      extMultiAddrs: n.extMultiAddrs,
      dns4DomainName: n.dns4DomainName,
      dnsNameServers: n.dnsAddrsNameServers,
      circuitRelayClient: n.circuitRelayClient or n.isRelayClient,
    )
  )

proc toNodeConf(n: WakuNodeConf): Result[NodeConf, string] =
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
        discv5EnrAutoUpdate: n.discv5EnrAutoUpdate,
        kademliaInPlugin: n.pluginKadDiscovery.get(false),
        kademliaRandomLookupIntervalSec: n.kadRandomLookupIntervalSec,
        kademliaServiceLookupIntervalSec: n.kadServiceLookupIntervalSec,
        peerExchange: n.peerExchange.get(false),
        peerExchangeNode: n.peerExchangeNode,
      ),
      rln: kernel.RlnConf(
        userMessageLimit: n.rlnRelayUserMessageLimit,
        credPath: n.rlnRelayCredPath,
        credPassword: n.rlnRelayCredPassword,
        credIndex: n.rlnRelayCredIndex,
        ethClientUrls: n.ethClientUrls.mapIt(string(it)),
      ),
      storagePath: n.localStoragePath,
      log: LogConf(level: n.logLevel, format: n.logFormat, output: n.logOutput),
    )
  )

proc toKernelConf*(n: WakuNodeConf): Result[KernelConf, string] =
  let preset = toNetworkPresetConf(n.preset, n.clusterId).valueOr:
    return err("Error determining cluster from preset: " & $error)
  return ok(
    KernelConf(
      network: ?n.toNetworkConf(preset, n.relay.get(false)),
      protocols: n.toProtocolsConf(),
      node: ?n.toNodeConf(),
    )
  )

proc applyUnmodelledFields*(b: var WakuConfBuilder, n: WakuNodeConf) =
  ## The `WakuNodeConf` fields that `KernelConf` does not model yet, so that the
  ## node they build does not change.
  b.withAgentString(n.agentString)
  b.withPortsShift(n.portsShift)
  if n.natDiscoveryTimeoutMs != 0:
    b.withNatDiscoveryTimeoutMs(n.natDiscoveryTimeoutMs)
  b.withExtMultiAddrsOnly(n.extMultiAddrsOnly)
  if n.peerStoreCapacity.isSome():
    b.withPeerStoreCapacity(n.peerStoreCapacity.get())
  b.withRelayPeerExchange(n.relayPeerExchange)
  if n.storenode != "":
    b.withRemoteStoreNode(n.storenode)
  if n.rlnRelayDynamic.isSome():
    b.rlnRelayConf.withDynamic(n.rlnRelayDynamic.get())

  b.storeServiceConf.withDbMigration(n.storeMessageDbMigration)
  b.storeServiceConf.withResume(n.storeResume)
  b.filterServiceConf.withMaxPeersToServe(n.filterMaxPeersToServe)
  b.filterServiceConf.withMaxCriteria(n.filterMaxCriteria)

  b.discv5Conf.withBootstrapNodes(n.discv5BootstrapNodes)
  b.discv5Conf.withTableIpLimit(n.discv5TableIpLimit)
  b.discv5Conf.withBucketIpLimit(n.discv5BucketIpLimit)
  b.discv5Conf.withBitsPerHop(n.discv5BitsPerHop)

  b.restServerConf.withEnabled(n.rest)
  b.restServerConf.withListenAddress(n.restAddress)
  b.restServerConf.withPort(n.restPort)
  b.restServerConf.withRelayCacheCapacity(n.restRelayCacheCapacity)
  b.restServerConf.withMessagingCacheCapacity(n.restMessagingCacheCapacity)
  b.restServerConf.withAdmin(n.restAdmin)
  b.restServerConf.withAllowOrigin(n.restAllowOrigin)

  b.metricsServerConf.withEnabled(n.metricsServer)
  b.metricsServerConf.withHttpAddress(n.metricsServerAddress)
  b.metricsServerConf.withHttpPort(n.metricsServerPort)
  b.metricsServerConf.withLogging(n.metricsLogging)

proc toWakuConfViaKernelConf*(n: WakuNodeConf): Result[WakuConf, string] =
  ## `toWakuConf` through `KernelConf`.
  var b = ?(?n.toKernelConf()).toWakuConfBuilder()
  b.applyUnmodelledFields(n)
  let conf = ?b.build()
  logConfigWarnings(n, conf)
  return ok(conf)

{.pop.}
