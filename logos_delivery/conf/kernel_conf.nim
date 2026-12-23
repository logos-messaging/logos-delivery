## The kernel config: the network, the protocols this node runs and its own
## settings.

{.push raises: [].}

import
  std/[sequtils, strutils],
  results,
  chronicles,
  chronos,
  stint,
  libp2p/protocols/kademlia/types,
  libp2p/protocols/service_discovery/types as sd_types,
  mix_rln_spam_protection/module_api
import
  logos_delivery/waku/common/utils/parse_size_units,
  logos_delivery/waku/factory/[waku_conf, waku_conf_parts, networks_config],
  logos_delivery/waku/discovery/waku_kademlia,
  logos_delivery/waku/waku_archive/retention_policy,
  logos_delivery/waku/waku_archive/retention_policy/builder,
  logos_delivery/waku/waku_core/peers,
  logos_delivery/waku/waku_core/topics/[sharding, shard_ids],
  logos_delivery/waku/waku_enr/capabilities,
  tools/confutils/entry_nodes
import ./network/network_conf, ./protocols/protocols_conf, ./node/node_conf

export network_conf, protocols_conf, node_conf

logScope:
  topics = "waku node setup"

const RecommendedMaxConnections = 150

type KernelConf* = object
  networkConf*: NetworkConf
  protocolsConf*: ProtocolsConf
  nodeConf*: NodeConf

func checkShards(self: KernelConf): Result[void, string] =
  let sharding = self.networkConf.sharding
  if self.networkConf.extraListenShards.len > 0 and sharding.kind != AutoSharding:
    return err("extra-listen-shard needs auto-sharding")
  if sharding.kind == AutoSharding:
    if sharding.shards.hasDuplicates():
      return err("the network repeats a shard: " & $sharding.shards)
    for shard in self.nodeConf.subscriptions.shards:
      if shard notin sharding.shards:
        return err("subscribed shard is not a shard of the network: " & $shard)
  return ok()

func rlnEnabled*(self: KernelConf): Opt[bool] =
  ## A network that requires RLN turns it on for its relay nodes only.
  let rln = self.networkConf.rln
  if rln.enabled.isNone() and rln.required and self.protocolsConf.relay:
    return Opt.some(true)
  return rln.enabled

func checkRln(self: KernelConf): Result[void, string] =
  ## A relay node on a contract-backed RLN network cannot disable RLN, and an
  ## enabled on-chain RLN network needs a positive epoch size.
  let rln = self.networkConf.rln
  if self.protocolsConf.relay and rln.required and rln.ethContractAddress != "" and
      rln.enabled == Opt.some(false):
    return err("the network mandates RLN relay: cannot relay with RLN disabled")
  if self.rlnEnabled().get(false) and rln.ethContractAddress != "" and
      rln.epochSizeSec == 0:
    return err("the RLN epoch size must be at least 1 second")
  return ok()

func checkPeerManager(self: KernelConf): Result[void, string] =
  parseRelayServiceRatio(self.nodeConf.peerManager.relayServiceRatio).isOkOr:
    return err("invalid relay-service-ratio: " & error)
  return ok()

func checkNoEmptyStrings(self: KernelConf): Result[void, string] =
  if isEmptyOrWhitespace(self.nodeConf.peerManager.relayServiceRatio):
    return err("relay-service-ratio is an empty string")
  for node in self.networkConf.entryNodes:
    if isEmptyOrWhitespace(node):
      return err("entry node is an empty string")
  # Empty strings mean unset on these fields; whitespace-only values are errors.
  for (name, value) in [
    ("dns4-domain-name", self.nodeConf.transport.dns4DomainName),
    ("storenode", self.protocolsConf.store.storeNode),
    ("lightpushnode", self.protocolsConf.lightpush.lightpushNode),
    ("filternode", self.protocolsConf.filter.filterNode),
    ("peer-exchange-node", self.nodeConf.discovery.peerExchangeNode),
  ]:
    if value.len > 0 and isEmptyOrWhitespace(value):
      return err(name & " is only whitespace")
  if self.rlnEnabled().get(false):
    for (name, value) in [
      ("rln-relay-eth-contract-address", self.networkConf.rln.ethContractAddress),
      ("rln-relay-cred-path", self.nodeConf.rln.credPath),
      ("rln-relay-cred-password", self.nodeConf.rln.credPassword),
    ]:
      if value.len > 0 and isEmptyOrWhitespace(value):
        return err(name & " is only whitespace")
  return ok()

func configuredStoreNodes*(self: KernelConf): seq[string] =
  ## The network's store nodes, and then the node's own store node, once.
  let (preset, own) = (self.networkConf.storeNodes, self.protocolsConf.store.storeNode)
  if own == "" or own in preset:
    return preset
  return preset & own

proc subscribeShards*(self: KernelConf): Result[seq[uint16], string] =
  ## Every shard of the network unless the node names some, plus the shards of
  ## the content topics.
  let sharding = self.networkConf.sharding
  var shards = self.nodeConf.subscriptions.shards
  if shards.len == 0 and sharding.kind == AutoSharding:
    shards = toSeq(sharding.shards)
  return resolveSubscribeShards(
    sharding, self.networkConf.clusterId, shards,
    self.nodeConf.subscriptions.contentTopics,
  )

proc checkExtraListenShards(
    self: KernelConf, subscribeShards: seq[uint16]
): Result[void, string] =
  let extra = self.networkConf.extraListenShards
  var shards = subscribeShards
  for shard in extra:
    if shard notin shards:
      shards.add(shard)
  if shards.len > MaxAllowedSubscribedShard:
    return err(
      "too many shards with extra-listen-shard: " & $shards.len &
        ", the maximum supported is: " & $MaxAllowedSubscribedShard
    )
  return ok()

proc entryNodes(
    self: KernelConf
): Result[tuple[enrTreeUrls, bootstrapEnrs, staticNodes: seq[string]], string] =
  let (enrTreeUrls, bootstrapEnrs, staticNodes) = processEntryNodes(
    self.networkConf.entryNodes
  ).valueOr:
    return err("Failed to process entry nodes: " & error)
  return ok((enrTreeUrls, bootstrapEnrs, staticNodes))

proc staticNodes*(self: KernelConf): Result[seq[string], string] =
  ## The multiaddresses of the entry nodes, `enr:` ones included.
  let nodes = self.entryNodes().valueOr:
    return err("could not derive the static nodes: " & error)
  return ok(nodes.staticNodes)

proc discv5Conf*(self: KernelConf): Result[Opt[Discv5Conf], string] =
  if not self.networkConf.discovery.discv5:
    return ok(Opt.none(Discv5Conf))
  let nodes = self.entryNodes().valueOr:
    return err("could not derive the discv5 bootstrap nodes: " & error)
  let d = self.nodeConf.discovery
  return ok(
    Opt.some(
      Discv5Conf(
        bootstrapNodes:
          nodes.bootstrapEnrs & self.networkConf.discovery.discv5BootstrapNodes,
        enrAutoUpdate: d.discv5EnrAutoUpdate,
        udpPort: d.discv5UdpPort,
      )
    )
  )

proc dnsDiscoveryConf*(self: KernelConf): Result[Opt[DnsDiscoveryConf], string] =
  ## The node's own URL wins, else the last `enrtree:` entry node.
  let nodes = self.entryNodes().valueOr:
    return err("could not derive the DNS discovery URL: " & error)
  let enrTreeUrls = nodes.enrTreeUrls
  let nodeUrl = self.nodeConf.discovery.enrTreeUrl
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

func rendezvousEnabled*(self: KernelConf): bool =
  let discovery = self.networkConf.discovery
  return discovery.rendezvous.get(self.protocolsConf.relay and not discovery.kademlia)

func wakuFlags*(self: KernelConf): CapabilitiesBitfield =
  ## The capabilities the node advertises.
  let (p, store) = (self.protocolsConf, self.protocolsConf.store)
  return CapabilitiesBitfield.init(
    lightpush = p.lightpushService(),
    filter = p.filter.enabled,
    store = store.enabled,
    relay = p.relay,
    sync = store.enabled and store.sync.isSome(),
    # Advertise Mix only with relay: a node without relay (Edge) mounts mix to
    # send through it and is no hop.
    mix = p.mix.enabled and p.relay,
  )

proc kademliaConf*(self: KernelConf): Result[Opt[KademliaDiscoveryConf], string] =
  if not self.networkConf.discovery.kademlia or self.nodeConf.discovery.kademliaInPlugin:
    return ok(Opt.none(KademliaDiscoveryConf))
  let nodes = parseKadBootstrapNodes(self.networkConf.discovery.kadBootstrapNodes).valueOr:
    return err("invalid kademlia bootstrap nodes: " & error)
  let (random, service) = lookupIntervals(self.nodeConf.discovery)
  return ok(
    Opt.some(
      KademliaDiscoveryConf(
        clusterId: self.networkConf.clusterId,
        bootstrapNodes: nodes,
        randomLookupInterval: random,
        serviceLookupInterval: service,
        kadDhtConfig: KadDHTConfig.new(),
        discoConfig: sd_types.ServiceDiscoveryConfig.new(),
        # A node that serves nothing consumes discovery rather than providing it.
        clientMode: not self.wakuFlags().isServiceNode(),
        xprPublishing: true,
      )
    )
  )

proc externalDiscoveryConf*(
    self: KernelConf
): Result[Opt[ExternalDiscoveryConf], string] =
  if not self.networkConf.discovery.kademlia or
      not self.nodeConf.discovery.kademliaInPlugin:
    return ok(Opt.none(ExternalDiscoveryConf))
  let nodes = ?pluginBootstrapNodes(self.networkConf.discovery.kadBootstrapNodes)
  let (random, service) = lookupIntervals(self.nodeConf.discovery)
  return ok(
    Opt.some(
      ExternalDiscoveryConf(
        serviceLookupInterval: service,
        randomLookupInterval: random,
        bootstrapNodes: nodes,
      )
    )
  )

proc storeServiceConf*(self: KernelConf): Result[Opt[StoreServiceConf], string] =
  let (store, archive) = (self.protocolsConf.store, self.nodeConf.archive)
  if not store.enabled:
    return ok(Opt.none(StoreServiceConf))
  if archive.messageDbUrl == "":
    return err("store.dbUrl is not specified")
  let policies = parseRetentionPolicies(archive.messageRetentionPolicy).valueOr:
    return err("invalid retention policies: " & error)
  return ok(
    Opt.some(
      StoreServiceConf(
        dbMigration: archive.messageDbMigration,
        dbURl: archive.messageDbUrl,
        dbVacuum: archive.messageDbVacuum,
        maxNumDbConnections: archive.maxNumDbConnections,
        retentionPolicies: policies,
        storeSyncConf: store.sync,
      )
    )
  )

func rlnEvmConf*(self: KernelConf): Result[Opt[waku_conf.RlnConf], string] =
  ## Without a contract address and credentials the on-chain backend is not
  ## chosen: RLN is left to a plugin the host registers over FFI.
  let (net, node) = (self.networkConf.rln, self.nodeConf.rln)
  if not self.rlnEnabled().get(false):
    return ok(Opt.none(waku_conf.RlnConf))
  if net.ethContractAddress == "" and node.credPath == "":
    return ok(Opt.none(waku_conf.RlnConf))
  let creds = ?rlnCreds(node.credPath, node.credPassword)
  # A preset may omit the chain id; the RPC provider supplies it at mount.
  if net.chainId == 0.u256 and not (net.required and self.protocolsConf.relay):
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

proc mixRlnConf*(self: KernelConf): Result[Opt[ModuleRlnConfig], string] =
  let (mix, net) = (self.protocolsConf.mix, self.networkConf.mix)
  if mix.rlnRegistryId.len == 0:
    return ok(Opt.none(ModuleRlnConfig))
  let rlnConfig = mixRlnConfig(
    mix.rlnRegistryId, net.rlnIdentifierHex, net.rlnMetadataTopic
  ).valueOr:
    return err("invalid Mix RLN config: " & error)
  if not mix.enabled:
    return err("Mix-RLN requires Mix to be enabled")
  return ok(Opt.some(rlnConfig))

proc mixConf*(self: KernelConf): Result[Opt[waku_conf.MixConf], string] =
  ## Generates a new mix key on each call when none is configured.
  let (mix, net) = (self.protocolsConf.mix, self.networkConf.mix)
  let rlnConfig = self.mixRlnConf().valueOr:
    return err("could not derive the mix config: " & error)
  if not mix.enabled:
    return ok(Opt.none(waku_conf.MixConf))
  let key = mixKey(mix.mixKey, net.keyRotation).valueOr:
    return err("could not derive the mix key: " & error)
  return ok(
    Opt.some(
      waku_conf.MixConf(
        mixKey: key,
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

proc checkSubscriptions(self: KernelConf): Result[void, string] =
  let shards = self.subscribeShards().valueOr:
    return err("could not derive the subscribed shards: " & error)
  self.networkConf.sharding.validateShards(shards).isOkOr:
    return err("invalid subscribed shards: " & error)
  self.checkExtraListenShards(shards).isOkOr:
    return err("invalid extra listen shards: " & error)
  # Store sync peers match only on equal shard sets, so a node without shards
  # would start but never sync with any peer that lists shards.
  if self.protocolsConf.store.enabled and self.protocolsConf.store.sync.isSome() and
      shards.len == 0:
    return err(
      "store-sync requires at least one shard: pass --shard, --preset or --num-shards-in-network"
    )
  return ok()

proc checkDerived(self: KernelConf): Result[void, string] =
  ## Every value the kernel derives from this config can be derived.
  self.entryNodes().isOkOr:
    return err("invalid entry nodes: " & error)
  self.checkSubscriptions().isOkOr:
    return err("invalid shard subscriptions: " & error)
  let storeConf = self.storeServiceConf().valueOr:
    return err("invalid store config: " & error)
  if storeConf.isSome():
    RetentionPolicy.new(storeConf.get().retentionPolicies).isOkOr:
      return err("invalid store retention policy: " & error)
  for (name, peer) in [
    ("storenode", self.protocolsConf.store.storeNode),
    ("lightpushnode", self.protocolsConf.lightpush.lightpushNode),
    ("filternode", self.protocolsConf.filter.filterNode),
    ("peer-exchange-node", self.nodeConf.discovery.peerExchangeNode),
  ]:
    if peer != "":
      parsePeerInfo(peer).isOkOr:
        return err("invalid " & name & ": " & error)
  if self.protocolsConf.store.configuredStoreNodesOnly:
    for peer in self.networkConf.storeNodes:
      parsePeerInfo(peer).isOkOr:
        return err("invalid store node " & peer & ": " & error)
  self.mixRlnConf().isOkOr:
    return err("invalid mix config: " & error)
  if self.protocolsConf.mix.enabled and self.protocolsConf.mix.mixKey.isSome():
    # `keyRotation = false`: the "ignored key" warning belongs to the mount.
    mixKey(self.protocolsConf.mix.mixKey, keyRotation = false).isOkOr:
      return err("invalid mix key: " & error)
  if self.nodeConf.rest.isSome():
    let rest = self.nodeConf.rest.get()
    if rest.relayCacheCapacity == 0:
      return
        err("invalid REST config: restServer.relayCacheCapacity must be at least 1")
    if rest.messagingCacheCapacity == 0:
      return
        err("invalid REST config: restServer.messagingCacheCapacity must be at least 1")
  self.nodeConf.transport.endpointConf().isOkOr:
    return err("invalid endpoint config: " & error)
  self.nodeConf.rateLimit().isOkOr:
    return err("invalid rate limits: " & error)
  self.dnsDiscoveryConf().isOkOr:
    return err("invalid DNS discovery config: " & error)
  self.kademliaConf().isOkOr:
    return err("invalid kademlia config: " & error)
  if self.networkConf.discovery.kademlia and self.nodeConf.discovery.kademliaInPlugin:
    pluginBootstrapNodes(
      self.networkConf.discovery.kadBootstrapNodes, logIgnored = false
    ).isOkOr:
      return err("invalid external discovery config: " & error)
  self.rlnEvmConf().isOkOr:
    return err("invalid RLN config: " & error)
  return ok()

proc validate*(self: KernelConf): Result[void, string] =
  ## Checks what each part alone cannot, and that the kernel can derive every
  ## value it reads from this config.
  self.checkShards().isOkOr:
    return err("invalid sharding: " & error)
  self.checkRln().isOkOr:
    return err("invalid RLN config: " & error)
  self.nodeConf.transport.validate().isOkOr:
    return err("invalid transport config: " & error)
  self.checkNoEmptyStrings().isOkOr:
    return err("blank config value: " & error)
  self.checkPeerManager().isOkOr:
    return err("invalid peer manager config: " & error)
  checkMaxMessageSize(self.networkConf.maxMessageSizeBytes).isOkOr:
    return err("invalid network config: " & error)
  self.checkDerived().isOkOr:
    return err("invalid derived config: " & error)
  return ok()

proc logConf*(self: KernelConf) =
  let subscribeShards = self.subscribeShards().get(@[])
  let rlnEvmConf = self.rlnEvmConf().get(Opt.none(waku_conf.RlnConf))
  info "Sharding configuration: ",
    shardingConf = $self.networkConf.sharding,
    subscribeShards = $ShardIds.init(subscribeShards)

  let maxConnections = self.nodeConf.peerManager.maxConnections
  if maxConnections < RecommendedMaxConnections:
    warn "max-connections is below the recommended value; a higher value gives better connectivity",
      provided = maxConnections, recommended = RecommendedMaxConnections

  info "Configuration: Enabled protocols",
    relay = self.protocolsConf.relay,
    rlnRelay = rlnEvmConf.isSome(),
    store = self.protocolsConf.store.enabled,
    filter = self.protocolsConf.filter.enabled,
    lightPush = self.protocolsConf.lightpushService(),
    peerExchange = self.nodeConf.discovery.peerExchange,
    rendezvous = self.rendezvousEnabled()

  info "Configuration. Network", cluster = self.networkConf.clusterId

  for shard in subscribeShards:
    debug "Configuration. Active Relay Shards", shard = shard

  let discv5Conf = self.discv5Conf().get(Opt.none(Discv5Conf))
  if discv5Conf.isSome():
    for i in discv5Conf.get().bootstrapNodes:
      debug "Configuration. Bootstrap nodes", node = i.string

  if rlnEvmConf.isSome() and rlnEvmConf.get().dynamic:
    let conf = rlnEvmConf.get()
    info "Configuration. Validation",
      mechanism = "onchain rln",
      contract = conf.ethContractAddress.string,
      maxMessageSize = self.networkConf.maxMessageSizeBytes,
      rlnEpochSizeSec = conf.epochSizeSec,
      rlnRelayUserMessageLimit = conf.userMessageLimit

{.pop.}
