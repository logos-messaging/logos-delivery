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
  libp2p/protocols/service_discovery/types as sd_types,
  libp2p_mix/curve25519 as mix_curve25519
import mix_rln_spam_protection/[constants, module_api]
import
  logos_delivery/waku/factory/waku_conf,
  logos_delivery/waku/discovery/waku_kademlia,
  logos_delivery/waku/common/rate_limit/setting,
  logos_delivery/waku/waku_core/message/default_values,
  logos_delivery/waku/waku_core/topics/sharding,
  logos_delivery/waku/waku_enr/capabilities,
  tools/confutils/entry_nodes,
  ../kernel_conf

logScope:
  topics = "conf waku conf"

const
  DefaultKadServiceLookupInterval* = chronos.seconds(60)
  DefaultKadRandomLookupInterval* = ZeroDuration
    ## Off: a random walk only finds peers that run the DHT themselves.
  RecommendedMaxConnections = 150
  DefaultRelayServiceRatio = "50:50"
  DefaultRetentionPolicy = "time:" & $2.days.seconds
  ValidRetentionPolicyTypes = ["time", "size"]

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

func shifted(port: Port, portsShift: uint16): Port =
  ## An auto-assigned port (0) stays as is.
  if port == Port(0):
    return port
  return Port(port.uint16 + portsShift)

func optString(s: string): Opt[string] =
  if s == "":
    return Opt.none(string)
  return Opt.some(s)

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

proc discv5Conf(k: KernelConf, bootstrapEnrs: seq[string]): Opt[Discv5Conf] =
  if not k.networkConf.discovery.discv5:
    return Opt.none(Discv5Conf)
  let d = k.nodeConf.discovery
  return Opt.some(
    Discv5Conf(
      bootstrapNodes: bootstrapEnrs & k.networkConf.discovery.discv5BootstrapNodes,
      bitsPerHop: d.discv5BitsPerHop,
      bucketIpLimit: d.discv5BucketIpLimit,
      enrAutoUpdate: d.discv5EnrAutoUpdate,
      tableIpLimit: d.discv5TableIpLimit,
      udpPort: d.discv5UdpPort,
    )
  )

proc dnsDiscoveryConf(
    enrTreeUrls: seq[string], nodeUrl: string
): Result[Opt[DnsDiscoveryConf], string] =
  ## The node's own URL wins, else the last `enrtree:` entry node.
  if nodeUrl == "" and enrTreeUrls.len == 0:
    return ok(Opt.none(DnsDiscoveryConf))
  let url =
    if nodeUrl != "":
      nodeUrl
    else:
      enrTreeUrls[^1]
  if isEmptyOrWhitespace(url):
    return err("dnsDiscovery.enrTreeUrl cannot be an empty string")
  return ok(Opt.some(DnsDiscoveryConf(enrTreeUrl: url)))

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

func metricsServerConf(n: NodeConf): Opt[MetricsServerConf] =
  if not n.metrics.enabled:
    return Opt.none(MetricsServerConf)
  return Opt.some(
    MetricsServerConf(
      httpAddress: n.metrics.address,
      httpPort: Port(n.metrics.port),
      logging: n.metrics.logging,
    )
  )

func restServerConf(n: NodeConf): Result[Opt[RestServerConf], string] =
  let rest = n.rest
  if not rest.enabled:
    return ok(Opt.none(RestServerConf))
  # A capacity of 0 drops every message, and relay cache eviction crashes on it.
  if rest.relayCacheCapacity == 0:
    return err("restServer.relayCacheCapacity must be at least 1")
  if rest.messagingCacheCapacity == 0:
    return err("restServer.messagingCacheCapacity must be at least 1")
  return ok(
    Opt.some(
      RestServerConf(
        allowOrigin: rest.allowOrigin,
        listenAddress: rest.address,
        port: Port(rest.port),
        admin: rest.admin,
        relayCacheCapacity: rest.relayCacheCapacity,
        messagingCacheCapacity: rest.messagingCacheCapacity,
      )
    )
  )

func rlnCreds(rln: kernel_conf.RlnConf): Result[Opt[RlnCreds], string] =
  if rln.credPath != "" and rln.credPassword != "":
    return ok(Opt.some(RlnCreds(path: rln.credPath, password: rln.credPassword)))
  if rln.credPath != "":
    return err("RLN Relay Credential Password is not specified but path is")
  if rln.credPassword != "":
    return err("RLN Relay Credential Path is not specified but password is")
  return ok(Opt.none(RlnCreds))

func rlnEnabled*(k: KernelConf): Opt[bool] =
  ## A network that requires RLN turns it on for its relay nodes only.
  let rln = k.networkConf.rln
  if rln.enabled.isNone() and rln.required and k.protocolsConf.relay:
    return Opt.some(true)
  return rln.enabled

func rlnEvmConf(k: KernelConf): Result[Opt[waku_conf.RlnConf], string] =
  ## Without a contract address and credentials the on-chain backend is not
  ## chosen: RLN is left to a plugin the host registers over FFI.
  let (net, node) = (k.networkConf.rln, k.nodeConf.rln)
  if not k.rlnEnabled().get(false):
    return ok(Opt.none(waku_conf.RlnConf))
  if net.ethContractAddress == "" and node.credPath == "":
    return ok(Opt.none(waku_conf.RlnConf))
  let creds = ?rlnCreds(node)
  if net.chainId == 0.u256:
    return err("RLN Relay Chain Id is not specified")
  if node.ethClientUrls.len == 0:
    return err("rlnRelay.ethClientUrls is not specified")
  if net.ethContractAddress == "":
    return err("rlnRelay.ethContractAddress is not specified")
  return ok(
    Opt.some(
      waku_conf.RlnConf(
        chainId: net.chainId,
        credIndex: node.credIndex,
        creds: creds,
        dynamic: net.dynamic,
        ethClientUrls: node.ethClientUrls,
        ethContractAddress: net.ethContractAddress,
        epochSizeSec: net.epochSizeSec,
        userMessageLimit: node.userMessageLimit.get(net.userMessageLimit),
      )
    )
  )

func retentionPolicies(policy: string): seq[string] =
  return policy
    .multiReplace((" ", ""), ("\t", ""))
    .split(";")
    .mapIt(it.strip())
    .filterIt(it.len > 0)

proc validateRetentionPolicies(policies: seq[string]): Result[void, string] =
  var seen: seq[string]
  for policy in policies:
    let parts = policy.split(":", 1)
    if parts.len != 2 or parts[1] == "":
      return err(
        "invalid retention policy format: '" & policy & "', expected '<type>:<value>'"
      )
    let policyType = parts[0].toLowerAscii()
    if policyType notin ValidRetentionPolicyTypes:
      return err(
        "unknown retention policy type: '" & policyType &
          "', valid types are: time, size"
      )
    if policyType in seen:
      return err("duplicated retention policy type: '" & policyType & "'")
    seen.add(policyType)
  return ok()

func storeSyncConf(store: StoreConf): Opt[waku_conf.StoreSyncConf] =
  if not store.sync.enabled:
    return Opt.none(waku_conf.StoreSyncConf)
  return Opt.some(
    waku_conf.StoreSyncConf(
      rangeSec: store.sync.rangeSec,
      intervalSec: store.sync.intervalSec,
      relayJitterSec: store.sync.relayJitterSec,
    )
  )

proc storeServiceConf(k: KernelConf): Result[Opt[StoreServiceConf], string] =
  let (store, archive) = (k.protocolsConf.store, k.nodeConf.archive)
  if not store.enabled:
    return ok(Opt.none(StoreServiceConf))
  if archive.messageDbUrl == "":
    return err("store.dbUrl is not specified")
  var policies = retentionPolicies(archive.messageRetentionPolicy)
  if policies.len == 0:
    policies = @[DefaultRetentionPolicy]
  else:
    validateRetentionPolicies(policies).isOkOr:
      return err("invalid retention policies: " & error)
  return ok(
    Opt.some(
      StoreServiceConf(
        dbMigration: archive.messageDbMigration,
        dbURl: archive.messageDbUrl,
        dbVacuum: archive.messageDbVacuum,
        maxNumDbConnections: archive.maxNumDbConnections,
        retentionPolicies: policies,
        resume: store.resume,
        storeSyncConf: store.storeSyncConf(),
      )
    )
  )

proc mixKey(
    mix: kernel_conf.MixConf, keyRotation: bool
): Result[Curve25519Key, string] =
  if mix.mixKey.isNone():
    let keys = mix_curve25519.generateKeyPair().valueOr:
      return err("could not generate a mix key pair: " & $error)
    return ok(keys.privateKey)
  if keyRotation:
    warn "Ignoring the configured mix key: with mix key rotation, the node generates each mix key"
  return ok(intoCurve25519Key(ncrutils.fromHex(mix.mixKey.get())))

proc mixConf(k: KernelConf): Result[Opt[waku_conf.MixConf], string] =
  let (mix, net) = (k.protocolsConf.mix, k.networkConf.mix)
  let rlnConfig =
    if mix.rlnRegistryId.len > 0:
      Opt.some(
        ?mixRlnConfig(mix.rlnRegistryId, net.rlnIdentifierHex, net.rlnMetadataTopic)
      )
    else:
      Opt.none(ModuleRlnConfig)
  if not mix.enabled:
    if rlnConfig.isSome():
      return err("Mix-RLN requires Mix to be enabled")
    return ok(Opt.none(waku_conf.MixConf))
  return ok(
    Opt.some(
      waku_conf.MixConf(
        mixKey: ?mix.mixKey(net.keyRotation),
        # A rotating node takes mix keys from discovery only.
        mixnodes:
          if net.keyRotation:
            @[]
          else:
            net.nodes,
        allowAllAddresses: mix.allowAllAddresses,
        keyRotation: net.keyRotation,
        mixRlnConfig: rlnConfig,
      )
    )
  )

func webSocketConf(t: TransportConf): Result[Opt[waku_conf.WebSocketConf], string] =
  ## Secure websocket turns websocket on.
  let ws = t.websocket
  if not ws.enabled and not ws.secure:
    return ok(Opt.none(waku_conf.WebSocketConf))
  if not ws.secure:
    return ok(
      Opt.some(
        waku_conf.WebSocketConf(
          port: ws.port, secureConf: Opt.none(WebSocketSecureConf)
        )
      )
    )
  if ws.secureKeyPath == "":
    return err("WebSocketSecure enabled but key path is not specified")
  if ws.secureCertPath == "":
    return err("WebSocketSecure enabled but cert path is not specified")
  return ok(
    Opt.some(
      waku_conf.WebSocketConf(
        port: ws.port,
        secureConf: Opt.some(
          WebSocketSecureConf(keyPath: ws.secureKeyPath, certPath: ws.secureCertPath)
        ),
      )
    )
  )

func quicConf(t: TransportConf): Opt[QuicConf] =
  ## An unset QUIC port follows the TCP port: QUIC is UDP, so they don't clash.
  if not t.quic:
    return Opt.none(QuicConf)
  return Opt.some(QuicConf(port: t.quicPort.get(t.tcpPort)))

proc rateLimit(n: NodeConf): Result[ProtocolRateLimitSettings, string] =
  let settings = ProtocolRateLimitSettings.parse(withDefaultRateLimits(n.rateLimits)).valueOr:
    return err("Invalid rate limits settings: " & $error)
  return ok(settings)

func kadInterval(sec: uint32, default: Duration): Duration =
  if sec > 0:
    return chronos.seconds(sec.int64)
  return default

proc kademliaConf(k: KernelConf): Result[Opt[KademliaDiscoveryConf], string] =
  if not k.networkConf.discovery.kademlia or k.nodeConf.discovery.kademliaInPlugin:
    return ok(Opt.none(KademliaDiscoveryConf))
  var nodes: seq[(PeerId, seq[MultiAddress])]
  for node in k.networkConf.discovery.kadBootstrapNodes:
    let (peerId, ma) = parseFullAddress(node).valueOr:
      return err("Failed to parse kademlia bootstrap node: " & $error)
    nodes.add((peerId, @[ma]))
  let d = k.nodeConf.discovery
  return ok(
    Opt.some(
      KademliaDiscoveryConf(
        clusterId: k.networkConf.clusterId,
        bootstrapNodes: nodes,
        randomLookupInterval:
          kadInterval(d.kademliaRandomLookupIntervalSec, DefaultKadRandomLookupInterval),
        serviceLookupInterval: kadInterval(
          d.kademliaServiceLookupIntervalSec, DefaultKadServiceLookupInterval
        ),
        kadDhtConfig: KadDHTConfig.new(),
        discoConfig: sd_types.ServiceDiscoveryConfig.new(),
        clientMode: false,
        xprPublishing: true,
      )
    )
  )

proc externalDiscoveryConf(k: KernelConf): Result[Opt[ExternalDiscoveryConf], string] =
  ## One malformed bootstrap node does not sink the rest; losing all of them
  ## would make the host read this node as a seed, so that is an error.
  if not k.networkConf.discovery.kademlia or not k.nodeConf.discovery.kademliaInPlugin:
    return ok(Opt.none(ExternalDiscoveryConf))
  let supplied = k.networkConf.discovery.kadBootstrapNodes
  var nodes: seq[string]
  for node in supplied:
    discard parseFullAddress(node).valueOr:
      notice "Ignoring unparseable plugin discovery bootstrap node",
        node = node, error = $error
      continue
    if node notin nodes:
      nodes.add(node)
  if supplied.len > 0 and nodes.len == 0:
    return err(
      "No usable plugin discovery bootstrap node among the configured: " & $supplied.len
    )
  let d = k.nodeConf.discovery
  return ok(
    Opt.some(
      ExternalDiscoveryConf(
        serviceLookupInterval: kadInterval(
          d.kademliaServiceLookupIntervalSec, DefaultKadServiceLookupInterval
        ),
        randomLookupInterval:
          kadInterval(d.kademliaRandomLookupIntervalSec, DefaultKadRandomLookupInterval),
        bootstrapNodes: nodes,
      )
    )
  )

func natStrategy(t: TransportConf): Result[NatStrategy, string] =
  case t.nat
  of NatExtIp:
    let ip = t.natExtIp.valueOr:
      return err("NAT strategy extip needs natExtIp")
    return ok(NatStrategy(kind: NatExtIp, extIp: ip))
  of NatNone:
    return ok(NatStrategy(kind: NatNone))
  of NatAny:
    return ok(NatStrategy(kind: NatAny))
  of NatUpnp:
    return ok(NatStrategy(kind: NatUpnp))
  of NatPmp:
    return ok(NatStrategy(kind: NatPmp))

proc endpointConf(t: TransportConf): Result[EndpointConf, string] =
  ## A zero NAT discovery timeout is refused here: the NAT service refuses it
  ## too, but naming no setting.
  if t.natDiscoveryTimeoutMs == 0:
    return err("natDiscoveryTimeoutMs must be greater than 0")
  var extMultiAddrs: seq[MultiAddress]
  for address in t.extMultiAddrs:
    let ma = MultiAddress.init(address).valueOr:
      return err("Invalid multiaddress provided: " & address)
    extMultiAddrs.add(ma)
  return ok(
    EndpointConf(
      natStrategy: ?natStrategy(t),
      natDiscoveryTimeoutMs: t.natDiscoveryTimeoutMs,
      p2pTcpPort: t.tcpPort.shifted(t.portsShift),
      dns4DomainName: optString(t.dns4DomainName),
      p2pListenAddress: t.address,
      extMultiAddrs: extMultiAddrs,
      extMultiAddrsOnly: t.extMultiAddrsOnly,
    )
  )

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
