## `KernelConf` to the `WakuConf` the kernel reads today. Every value of a
## `KernelConf` is explicit, so no network preset is applied here.

{.push raises: [].}

import std/sequtils, results, chronos, stint
import mix_rln_spam_protection/[constants, module_api]
import
  logos_delivery/waku/factory/[waku_conf, conf_builder/conf_builder],
  tools/confutils/entry_nodes,
  ../kernel

func natStrategyString(transport: TransportConf): Result[string, string] =
  case transport.nat
  of NatNone:
    return ok("none")
  of NatAny:
    return ok("any")
  of NatUpnp:
    return ok("upnp")
  of NatPmp:
    return ok("pmp")
  of NatExtIp:
    let ip = transport.natExtIp.valueOr:
      return err("NAT strategy extip needs natExtIp")
    return ok("extip:" & $ip)

func mixRlnConfig*(
    registryId, rlnIdentifierHex, metadataTopic: string
): Result[ModuleRlnConfig, string] =
  if metadataTopic.len == 0:
    return err("Mix RLN coordination topic is required")
  return ok(
    ModuleRlnConfig(
      registryId: registryId,
      rlnIdentifierHex: rlnIdentifierHex,
      epochSeconds: uint64(EpochDurationSeconds),
      maxEpochGap: uint64(MaxEpochGap),
      metadataTopic: metadataTopic,
    )
  )

proc applyNetwork(b: var WakuConfBuilder, k: KernelConf): Result[void, string] =
  let net = k.network
  b.withClusterId(net.clusterId)
  b.withShardingConf(net.sharding.kind)
  if net.sharding.kind == AutoSharding:
    b.withAutoshardingShards(toSeq(net.sharding.shards))
  b.withMaxMessageSize(net.maxMessageSizeBytes)
  b.withProtectedShards(net.protectedShards)
  if net.extraListenShards.len > 0:
    b.withExtraListenShards(net.extraListenShards)

  let (enrTreeUrls, bootstrapEnrs, staticNodes) = processEntryNodes(net.entryNodes).valueOr:
    return err("Failed to process entry nodes: " & error)
  for url in enrTreeUrls:
    b.dnsDiscoveryConf.withEnrTreeUrl(url)
  b.discv5Conf.withBootstrapNodes(bootstrapEnrs)
  b.withStaticNodes(staticNodes)
  b.withPresetStoreNodes(net.storeNodes)

  b.discv5Conf.withEnabled(net.discovery.discv5)
  b.withRendezvous(net.discovery.rendezvous)
  if k.node.discovery.kademliaInPlugin:
    b.externalDiscoveryConf.withEnabled(net.discovery.kademlia)
    b.kademliaDiscoveryConf.withEnabled(false)
  else:
    b.kademliaDiscoveryConf.withEnabled(net.discovery.kademlia)
  b.kademliaDiscoveryConf.withBootstrapNodes(net.discovery.kadBootstrapNodes)

  if net.rln.enabled.isSome():
    b.rlnRelayConf.withEnabled(net.rln.enabled.get())
  if net.rln.ethContractAddress != "":
    b.rlnRelayConf.withEthContractAddress(net.rln.ethContractAddress)
  if net.rln.chainId != 0.u256:
    b.rlnRelayConf.withChainId(net.rln.chainId)
  b.rlnRelayConf.withEpochSizeSec(net.rln.epochSizeSec)
  b.rlnRelayConf.withUserMessageLimit(
    k.node.rln.userMessageLimit.get(net.rln.userMessageLimit)
  )
  b.withRlnDisableValidation(not net.rln.validation)

  b.mixConf.withMixNodes(net.mix.nodes)
  b.mixConf.withKeyRotation(net.mix.keyRotation)
  b.withPresetMix(net.mix.enabled)
  return ok()

proc applyProtocols(b: var WakuConfBuilder, k: KernelConf): Result[void, string] =
  let p = k.protocols
  b.withRelay(p.relay)
  b.withLightPush(p.lightpush.enabled)
  if p.lightpush.lightpushNode != "":
    b.withRemoteLightPushNode(p.lightpush.lightpushNode)

  b.filterServiceConf.withEnabled(p.filter.enabled)
  b.filterServiceConf.withSubscriptionTimeout(p.filter.subscriptionTimeoutSec)
  if p.filter.filterNode != "":
    b.withRemoteFilterNode(p.filter.filterNode)

  b.storeServiceConf.withEnabled(p.store.enabled)
  b.withConfiguredStoreNodesOnly(p.store.configuredStoreNodesOnly)
  b.storeServiceConf.storeSyncConf.withEnabled(p.store.sync.enabled)
  b.storeServiceConf.storeSyncConf.withIntervalSec(p.store.sync.intervalSec)
  b.storeServiceConf.storeSyncConf.withRangeSec(p.store.sync.rangeSec)
  b.storeServiceConf.storeSyncConf.withRelayJitterSec(p.store.sync.relayJitterSec)

  b.mixConf.withEnabled(p.mix.enabled)
  b.withMix(p.mix.enabled)
  if p.mix.mixKey.isSome():
    b.mixConf.withMixKey(p.mix.mixKey.get())
  b.mixConf.withAllowAllAddresses(p.mix.allowAllAddresses)
  if p.mix.rlnRegistryId.len > 0:
    b.mixConf.withMixRln(
      ?mixRlnConfig(
        p.mix.rlnRegistryId, k.network.mix.rlnIdentifierHex,
        k.network.mix.rlnMetadataTopic,
      )
    )
  return ok()

proc applyNode(b: var WakuConfBuilder, k: KernelConf): Result[void, string] =
  let n = k.node
  if n.nodeKey.isSome():
    b.withNodeKey(n.nodeKey.get())

  let t = n.transport
  b.withP2pListenAddress(t.address)
  b.withP2pTcpPort(t.tcpPort)
  b.quicConf.withEnabled(t.quic)
  if t.quicPort.isSome():
    b.quicConf.withQuicPort(t.quicPort.get())
  b.webSocketConf.withEnabled(t.websocket.enabled)
  b.webSocketConf.withWebSocketPort(t.websocket.port)
  b.webSocketConf.withSecureEnabled(t.websocket.secure)
  b.webSocketConf.withKeyPath(t.websocket.secureKeyPath)
  b.webSocketConf.withCertPath(t.websocket.secureCertPath)
  b.withNatStrategy(?natStrategyString(t))
  b.withExtMultiAddrs(t.extMultiAddrs)
  b.withDns4DomainName(t.dns4DomainName)
  b.withDnsAddrsNameServers(t.dnsNameServers)
  b.withCircuitRelayClient(t.circuitRelayClient)

  let pm = n.peerManager
  b.withMaxConnections(pm.maxConnections)
  if pm.relayServiceRatio != "":
    b.withRelayServiceRatio(pm.relayServiceRatio)
  b.withColocationLimit(pm.colocationLimit)
  b.withRelayShardedPeerManagement(pm.relayShardedPeerManagement)
  b.withPeerPersistence(pm.peerPersistence)

  if n.subscriptions.shards.len > 0:
    b.withSubscribeShards(n.subscriptions.shards)
  b.withContentTopics(n.subscriptions.contentTopics)

  b.storeServiceConf.withDbUrl(n.archive.messageDbUrl)
  b.storeServiceConf.withRetentionPolicies(n.archive.messageRetentionPolicy)
  b.storeServiceConf.withDbVacuum(n.archive.messageDbVacuum)
  b.storeServiceConf.withMaxNumDbConnections(n.archive.maxNumDbConnections)

  if n.rateLimits.len > 0:
    b.rateLimitConf.withRateLimits(n.rateLimits)

  let d = n.discovery
  b.discv5Conf.withUdpPort(d.discv5UdpPort)
  b.discv5Conf.withEnrAutoUpdate(d.discv5EnrAutoUpdate)
  if d.kademliaRandomLookupIntervalSec > 0:
    let interval = chronos.seconds(d.kademliaRandomLookupIntervalSec.int64)
    b.kademliaDiscoveryConf.withRandomLookupInterval(interval)
    b.externalDiscoveryConf.withRandomLookupInterval(interval)
  if d.kademliaServiceLookupIntervalSec > 0:
    let interval = chronos.seconds(d.kademliaServiceLookupIntervalSec.int64)
    b.kademliaDiscoveryConf.withServiceLookupInterval(interval)
    b.externalDiscoveryConf.withServiceLookupInterval(interval)
  b.withPeerExchange(d.peerExchange)
  if d.peerExchangeNode != "":
    b.withRemotePeerExchangeNode(d.peerExchangeNode)

  if n.rln.credPath != "":
    b.rlnRelayConf.withCredPath(n.rln.credPath)
  if n.rln.credPassword != "":
    b.rlnRelayConf.withCredPassword(n.rln.credPassword)
  if n.rln.credIndex.isSome():
    b.rlnRelayConf.withCredIndex(n.rln.credIndex.get())
  if n.rln.ethClientUrls.len > 0:
    b.rlnRelayConf.withEthClientUrls(n.rln.ethClientUrls)

  b.withLocalStoragePath(n.storagePath)
  b.withLogLevel(n.log.level)
  b.withLogFormat(n.log.format)
  b.withLogOutput(n.log.output)
  return ok()

proc toWakuConfBuilder*(k: KernelConf): Result[WakuConfBuilder, string] =
  ## A builder that holds all of `k`; a caller may still set what `KernelConf`
  ## does not model before `build`.
  var b = WakuConfBuilder.init()
  ?b.applyNetwork(k)
  ?b.applyProtocols(k)
  ?b.applyNode(k)
  return ok(b)

proc toWakuConf*(k: KernelConf): Result[WakuConf, string] =
  var b = ?k.toWakuConfBuilder()
  return b.build()

{.pop.}
