## `KernelConf` to the `WakuConf` the kernel reads today. No network preset is
## applied here: this checks the values and derives what follows from them. An
## empty relay service ratio or retention policy, and a zero Kademlia lookup
## interval, take the kernel's default.
##
## Temporary: it exists only while the kernel still reads `WakuConf`. Once the
## kernel reads `KernelConf` directly (#4900 phase 4, #4932), this module and
## `WakuConf` are removed.

{.push raises: [].}

import
  std/[sequtils, strutils],
  results,
  chronicles,
  chronos,
  stint,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p/multiaddress,
  libp2p/peerinfo,
  libp2p/protocols/kademlia/types,
  libp2p/protocols/service_discovery/types as sd_types
import
  logos_delivery/waku/factory/waku_conf,
  logos_delivery/waku/discovery/waku_kademlia,
  logos_delivery/waku/common/rate_limit/setting,
  logos_delivery/waku/waku_core/message/default_values,
  logos_delivery/waku/waku_core/topics/sharding,
  logos_delivery/waku/waku_enr/capabilities,
  tools/confutils/entry_nodes,
  ../kernel_conf
import
  ./[
    waku_discovery_adaptor, waku_rln_mix_adaptor, waku_store_adaptor,
    waku_transport_adaptor,
  ]

export waku_discovery_adaptor, waku_rln_mix_adaptor

logScope:
  topics = "conf waku conf"

const
  RecommendedMaxConnections = 150
  DefaultRelayServiceRatio = "50:50"

proc nodeKey(n: NodeConf, rng: crypto.Rng): Result[crypto.PrivateKey, string] =
  if n.nodeKey.isSome():
    return ok(n.nodeKey.get())
  notice "No node key provided, generated a new one; identity will not persist across restarts"
  let key = crypto.PrivateKey.random(Secp256k1, rng).valueOr:
    return err("could not generate a node key: " & $error)
  return ok(key)

proc subscribeShards(
    k: KernelConf, sharding: ShardingConf
): Result[seq[uint16], string] =
  ## Every shard of the network unless the node names some. With autosharding,
  ## the shards of the content topics are added, so relay, metadata and the ENR
  ## all advertise the same set.
  var shards = k.nodeConf.subscriptions.shards
  if shards.len == 0 and sharding.kind == AutoSharding:
    shards = toSeq(sharding.shards)
  if sharding.kind != AutoSharding or sharding.shards.len == 0:
    return ok(shards)
  let autoSharding = Sharding.init(k.networkConf.clusterId, sharding.shards)
  for contentTopic in k.nodeConf.subscriptions.contentTopics:
    let shard = autoSharding.getShard(contentTopic).valueOr:
      return err(
        "could not get the autoshard of content topic: " & contentTopic & ": " & error
      )
    if shard.shardId notin shards:
      shards.add(shard.shardId)
  return ok(shards)

proc maxMessageSize(net: NetworkConf): Result[uint64, string] =
  ## Protocols read up to this size plus a safety buffer as an int.
  if net.maxMessageSizeBytes > uint64(int.high - DefaultSafetyBufferProtocolOverhead):
    return err("max message size out of range: " & $net.maxMessageSizeBytes)
  return ok(net.maxMessageSizeBytes)

func filterServiceConf(p: ProtocolsConf): Opt[FilterServiceConf] =
  if not p.filter.enabled:
    return Opt.none(FilterServiceConf)
  return Opt.some(
    FilterServiceConf(
      maxPeersToServe: p.filter.maxPeersToServe,
      subscriptionTimeout: p.filter.subscriptionTimeoutSec,
      maxCriteria: p.filter.maxCriteria,
    )
  )

proc rateLimit(n: NodeConf): Result[ProtocolRateLimitSettings, string] =
  let settings = ProtocolRateLimitSettings.parse(withDefaultRateLimits(n.rateLimits)).valueOr:
    return err("Invalid rate limits settings: " & $error)
  return ok(settings)

func capabilities(
    p: ProtocolsConf,
    filter: Opt[FilterServiceConf],
    store: Opt[StoreServiceConf],
    mix: Opt[waku_conf.MixConf],
): CapabilitiesBitfield =
  return CapabilitiesBitfield.init(
    lightpush = p.lightpush.enabled and p.relay,
    filter = filter.isSome(),
    store = store.isSome(),
    relay = p.relay,
    sync = store.isSome() and store.get().storeSyncConf.isSome(),
    # A node without relay (Edge) mounts mix to send through it and is no hop.
    mix = mix.isSome() and p.relay,
  )

proc toWakuConf*(
    k: KernelConf, rng: crypto.Rng = crypto.newRng()
): Result[WakuConf, string] =
  k.validate().isOkOr:
    return err("invalid kernel config: " & error)
  let (net, p, n, t) =
    (k.networkConf, k.protocolsConf, k.nodeConf, k.nodeConf.transport)
  let (enrTreeUrls, bootstrapEnrs, staticNodes) = processEntryNodes(net.entryNodes).valueOr:
    return err("Failed to process entry nodes: " & error)

  let sharding = net.sharding
  let subscribeShards = ?k.subscribeShards(sharding)
  info "Sharding configuration: ",
    shardingConf = $sharding, subscribeShards = $ShardIds.init(subscribeShards)

  if n.peerManager.maxConnections < RecommendedMaxConnections:
    warn "max-connections less than DefaultMaxConnections; we suggest using DefaultMaxConnections or more for better connectivity",
      provided = n.peerManager.maxConnections, recommended = RecommendedMaxConnections

  let filterService = p.filterServiceConf()
  let storeService = ?k.storeServiceConf()
  let mix = ?k.mixConf()
  let wakuFlags = capabilities(p, filterService, storeService, mix)

  var kademlia = ?k.kademliaConf()
  # A node that serves nothing consumes discovery rather than providing it.
  if kademlia.isSome() and not wakuFlags.isServiceNode():
    kademlia.get().clientMode = true

  let shift = t.portsShift
  var discv5 = k.discv5Conf(bootstrapEnrs)
  if discv5.isSome():
    discv5.get().udpPort = discv5.get().udpPort.shifted(shift)
  var webSocket = ?t.webSocketConf()
  if webSocket.isSome():
    webSocket.get().port = webSocket.get().port.shifted(shift)
  var quic = t.quicConf()
  if quic.isSome():
    quic.get().port = quic.get().port.shifted(shift)
  var restServer = ?n.restServerConf()
  if restServer.isSome():
    restServer.get().port = restServer.get().port.shifted(shift)
  var metricsServer = n.metricsServerConf()
  if metricsServer.isSome():
    metricsServer.get().httpPort = metricsServer.get().httpPort.shifted(shift)

  let relayServiceRatio =
    if n.peerManager.relayServiceRatio != "":
      n.peerManager.relayServiceRatio
    else:
      DefaultRelayServiceRatio

  let wakuConf = WakuConf(
    storeServiceConf: storeService,
    filterServiceConf: filterService,
    discv5Conf: discv5,
    rlnEvmConf: ?k.rlnEvmConf(),
    rlnRelay: k.rlnEnabled(),
    rlnDisableValidation: not net.rln.validation,
    metricsServerConf: metricsServer,
    restServerConf: restServer,
    dnsDiscoveryConf: ?dnsDiscoveryConf(enrTreeUrls, n.discovery.enrTreeUrl),
    mixConf: mix,
    kademliaDiscoveryConf: kademlia,
    externalDiscoveryConf: ?k.externalDiscoveryConf(),
    nodeKey: ?n.nodeKey(rng),
    clusterId: net.clusterId,
    shardingConf: sharding,
    contentTopics: n.subscriptions.contentTopics,
    subscribeShards: subscribeShards,
    extraListenShards: net.extraListenShards,
    protectedShards: net.protectedShards,
    relay: p.relay,
    lightPush: p.lightpush.enabled and p.relay, # lightpush is served over relay
    peerExchangeService: n.discovery.peerExchange,
    rendezvous: net.discovery.rendezvous.get(p.relay and not net.discovery.kademlia),
    peerExchangeDiscovery: true,
    presetStoreNodes: net.storeNodes,
    presetMix: net.mix.enabled,
    configuredStoreNodesOnly: p.store.configuredStoreNodesOnly,
    remoteStoreNode: optString(p.store.storeNode),
    remoteLightPushNode: optString(p.lightpush.lightpushNode),
    remoteFilterNode: optString(p.filter.filterNode),
    remotePeerExchangeNode: optString(n.discovery.peerExchangeNode),
    relayPeerExchange: n.discovery.relayPeerExchange,
    maxMessageSizeBytes: ?net.maxMessageSize(),
    logLevel: n.log.level,
    logFormat: n.log.format,
    logOutput: n.log.output,
    endpointConf: ?t.endpointConf(),
    webSocketConf: webSocket,
    quicConf: quic,
    dnsAddrsNameServers: t.dnsNameServers,
    peerPersistence: n.peerManager.peerPersistence,
    peerStoreCapacity: n.peerManager.peerStoreCapacity,
    maxConnections: n.peerManager.maxConnections,
    agentString: n.agentString,
    colocationLimit: n.peerManager.colocationLimit,
    maxRelayPeers: Opt.none(int),
    relayServiceRatio: relayServiceRatio,
    rateLimit: ?n.rateLimit(),
    circuitRelayClient: t.circuitRelayClient,
    staticNodes: n.peerManager.staticNodes & staticNodes,
    relayShardedPeerManagement: n.peerManager.relayShardedPeerManagement,
    wakuFlags: wakuFlags,
    localStoragePath: n.storagePath,
  )
  ?wakuConf.validate()
  return ok(wakuConf)

{.pop.}
