import
  results,
  std/sequtils,
  chronicles,
  chronos,
  libp2p/peerid,
  libp2p/protocols/pubsub/gossipsub,
  libp2p/protocols/connectivity/relay/relay,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p/extended_peer_record,
  libp2p_mix/spam_protection,
  mix_rln_spam_protection/module_api

import
  ../rln/rln_lez/transport,
  ./networks_config,
  logos_delivery/conf/kernel_conf,
  ./builder,
  ./validator_signed,
  ../waku_enr/capabilities,
  ../waku_enr/sharding,
  ../waku_node,
  ../net/net_config,
  ../net/nat_config,
  ../waku_core,
  ../waku_core/codecs,
  ../rln,
  ../rln/rln_plugin,
  ../rln/rln_lez/rln_lez,
  ../discovery/waku_dnsdisc,
  ../waku_archive/retention_policy as policy,
  ../waku_archive/retention_policy/builder as policy_builder,
  ../waku_archive/driver as driver,
  ../waku_store_sync,
  ../waku_archive/driver/builder as driver_builder,
  ../waku_store,
  ../waku_store/common as store_common,
  ../waku_filter_v2,
  ../waku_peer_exchange,
  ../discovery/service_discovery,
  ../node/peer_manager,
  ../node/peer_manager/peer_store/waku_peer_storage,
  ../node/peer_manager/peer_store/migrations as peer_store_sqlite_migrations,
  ../waku_lightpush_legacy/common,
  ../common/rate_limit/setting,
  ../common/system_resolver

## Peer persistence

const PeerPersistenceDbUrl = "peers.db"

# Picks up the same -d:git_version=... build flag as the rest of the node.
const AgentGitVersion {.strdefine: "git_version".} = "(unknown)"

const
  AgentString = "logos-delivery-" & AgentGitVersion
  FilterMaxPeersToServe = 1000'u32
proc setupPeerStorage(): Result[Opt[WakuPeerStorage], string] =
  let db = ?SqliteDatabase.new(PeerPersistenceDbUrl)

  ?peer_store_sqlite_migrations.migrate(db)

  let res = WakuPeerStorage.new(db).valueOr:
    return err("failed to init peer store" & error)

  return ok(Opt.some(res))

## Init waku node instance

proc initNode(
    conf: KernelConf,
    netConfig: NetConfig,
    rng: crypto.Rng,
    record: enr.Record,
    peerStore: Opt[WakuPeerStorage],
    relay: Relay,
    dynamicBootstrapNodes: openArray[RemotePeerInfo] = @[],
): Result[WakuNode, string] =
  ## Setup a basic Waku v2 node based on a supplied configuration
  ## file. Optionally include persistent peer storage.
  ## No protocols are mounted yet.

  let pStorage =
    if peerStore.isNone():
      nil
    else:
      peerStore.get()

  let (secureKey, secureCert) =
    if conf.nodeConf.transport.websocket.isSome() and
        conf.nodeConf.transport.websocket.get().secureConf.isSome():
      let wssConf = conf.nodeConf.transport.websocket.get().secureConf.get()
      (Opt.some(wssConf.keyPath), Opt.some(wssConf.certPath))
    else:
      (Opt.none(string), Opt.none(string))

  let nameResolver = newNameResolver(conf.nodeConf.transport.dnsNameServers)
  let nodeKey = conf.nodeConf.nodeKey.valueOr:
    return err("could not init the node: the node key is not set")
  let endpointConf = conf.nodeConf.transport.endpointConf().valueOr:
    return err("could not init the node: " & error)
  let rateLimit = conf.nodeConf.rateLimit().valueOr:
    return err("could not init the node: " & error)

  # Build waku node instance
  var builder = WakuNodeBuilder.init()
  builder.withRng(rng)
  builder.withNodeKey(nodeKey)
  builder.withRecord(record)
  builder.withNetworkConfiguration(netConfig)
  builder.withPeerStorage(pStorage)
  builder.withSwitchConfiguration(
    maxConnections = Opt.some(conf.nodeConf.peerManager.maxConnections.int),
    secureKey = secureKey,
    secureCert = secureCert,
    nameResolver = nameResolver,
    agentString = Opt.some(AgentString),
  )
  builder.withColocationLimit(conf.nodeConf.peerManager.colocationLimit)
  let natConf = natConfig(endpointConf.natStrategy)
  if endpointConf.extMultiAddrsOnly:
    ## libp2p announces this list as is. Port mapping would target listed
    ## ports that need not be bound, so leave it off.
    if natConf.isSome():
      info "Automatic NAT port mapping stays off under ext-multiaddr-only",
        natStrategy = $endpointConf.natStrategy
  elif not conf.wakuFlags().isServiceNode():
    ## No peer dials a node that serves nothing (an edge node), so a port
    ## mapping only adds gateway traffic, which wakes a mobile device.
    if natConf.isSome():
      info "Automatic NAT port mapping stays off on a node that serves no protocol",
        natStrategy = $endpointConf.natStrategy
  else:
    builder.withNatConfig(natConf)

  builder.withPeerManagerConfig(
    maxConnections = conf.nodeConf.peerManager.maxConnections,
    relayServiceRatio = conf.nodeConf.peerManager.relayServiceRatio,
    shardAware = conf.nodeConf.peerManager.relayShardedPeerManagement,
  )
  builder.withRateLimit(rateLimit)
  builder.withCircuitRelay(relay)

  let node = ?builder.build().mapErr(
    proc(err: string): string =
      "failed to create waku node instance: " & err
  )

  ok(node)

## Mount protocols

func metricTopicLabels(conf: KernelConf, subscribeShards: seq[uint16]): TopicLabels =
  ## Every shard the node is configured with; any other topic is labelled "other".
  var shards = subscribeShards & conf.networkConf.extraListenShards
  if conf.networkConf.sharding.kind == AutoSharding:
    for shard in conf.networkConf.sharding.shards:
      shards.add(shard)
  return TopicLabels.init(conf.networkConf.clusterId, shards)

proc mountConfiguredRln*(
    node: WakuNode, conf: KernelConf
): Future[Result[void, string]] {.async.} =
  ## Mounts the configured RLN backend when none is mounted yet.
  if node.rlnPlugin.isSome():
    return ok()

  let rlnEvmConf = conf.rlnEvmConf().valueOr:
    return err("could not derive the RLN config: " & error)

  let onFatalErrorAction = proc(msg: string) {.gcsafe, closure.} =
    error "Unrecoverable error occurred", error = msg
    quit(QuitFailure)

  let rlnHistoricRangeSec =
    if node.wakuStoreReconciliation.isNil():
      0'u64
    else:
      uint64(node.wakuStoreReconciliation.getEffectiveSyncRange().seconds)

  let rlnDescriptors = [
    rlnLezDescriptor(),
    rlnEvmDescriptor(
      rlnEvmConf, onFatalErrorAction, node.brokerCtx, rlnHistoricRangeSec
    ),
  ]

  let selectedRln = selectRlnPlugin(rlnDescriptors, conf.rlnEnabled()).valueOr:
    return err("failed call selectRlnPlugin: " & $error)

  if selectedRln.isNone():
    info "No RLN backend configured; RLN is off"
    return ok()

  when defined(disable_rln):
    return err("the configuration enables RLN relay, but this build has -d:disable_rln")
  else:
    let descriptor = selectedRln.get()
    info "Mounting RLN backend", backend = descriptor.name
    let mounted = (await descriptor.mount()).valueOr:
      return err("failed to mount RLN backend: " & $error)
    node.mountRln(
      mounted, RlnCommonConf(disableValidation: (not conf.networkConf.rln.validation))
    )
    node.rlnMountedFromConf = true
    return ok()

proc setupProtocols(
    node: WakuNode, conf: KernelConf
): Future[Result[void, string]] {.async.} =
  ## Setup configured protocols on an existing Waku v2 node.
  ## Optionally include persistent message storage.
  ## No protocols are started yet.

  let subscribeShards = conf.subscribeShards().valueOr:
    return err("could not derive the subscribed shards: " & error)
  let mixRlnConf = conf.mixRlnConf().valueOr:
    return err("could not derive the mix RLN config: " & error)
  let kademliaConf = conf.kademliaConf().valueOr:
    return err("could not derive the kademlia config: " & error)
  let storeServiceConf = conf.storeServiceConf().valueOr:
    return err("could not derive the store config: " & error)

  node.mountMetadata(conf.networkConf.clusterId, subscribeShards).isOkOr:
    return err("failed to mount waku metadata protocol: " & error)

  var onFatalErrorAction = proc(msg: string) {.gcsafe, closure.} =
    ## Action to be taken when an internal error occurs during the node run.
    ## e.g. the connection with the database is lost and not recovered.
    error "Unrecoverable error occurred", error = msg
    quit(QuitFailure)

  #mount mix
  if conf.protocolsConf.mix.enabled:
    let mixKey = conf.mixKey().valueOr:
      return err("could not derive the mix key: " & error)
    var protection = Opt.none(SpamProtection)
    if mixRlnConf.isSome():
      node.wakuMixRln = ModuleRlnProtection.new(mixRlnConf.get(), rlnMixCall).valueOr:
        return err("failed to create Mix RLN adapter: " & error)
      protection = Opt.some(SpamProtection(node.wakuMixRln))
    elif conf.networkConf.mix.enabled:
      # The preset turns Mix on for a node that does not set mix, and gives it no
      # Mix RLN. That is how the preset runs, not a fault of this node.
      notice "Mix runs without Mix RLN, as the network preset does: no hop is rate limited"
    else:
      warn "Mix runs without Mix RLN: no hop is rate limited. Set mix-rln-registry-id, or turn mix off with mix=false"
    (
      await node.mountMix(
        conf.networkConf.clusterId,
        mixKey,
        conf.mixNodes(),
        protection,
        allowAllAddresses = conf.protocolsConf.mix.allowAllAddresses,
        keyRotation = conf.networkConf.mix.keyRotation,
      )
    ).isOkOr:
      return err("failed to mount waku mix protocol: " & $error)

  # Setup service discovery
  if kademliaConf.isSome():
    var kadConf = kademliaConf.get()

    # Mix is not injected here: its key is advertised at runtime in the
    # delivery record (see advertiseSelf), so plugin-hosted kademlia gets it too.

    node.mountKademlia(kadConf).isOkOr:
      return err("failed to setup service discovery: " & error)

    node.attachDiscovery(ServicePeerDiscovery.create(node.wakuKademlia))
    # The ServicePeersRequest provider is set by WakuNode.start and cleared by
    # WakuNode.stop (startProvidersAndListeners / stopProvidersAndListeners).

  if storeServiceConf.isSome():
    let storeServiceConf = storeServiceConf.get()

    let archiveDriver = (
      await driver.ArchiveDriver.new(
        storeServiceConf.dbUrl, storeServiceConf.dbVacuum, storeServiceConf.dbMigration,
        storeServiceConf.maxNumDbConnections, onFatalErrorAction,
      )
    ).valueOr:
      return err("failed to setup archive driver: " & error)

    let retPolicies = policy.RetentionPolicy.new(storeServiceConf.retentionPolicies).valueOr:
      return err("failed to create retention policy: " & error)

    node.mountArchive(archiveDriver, retPolicies).isOkOr:
      return err("failed to mount waku archive protocol: " & error)

    # Store setup
    try:
      await mountStore(node, node.rateLimitSettings.getSetting(STOREV3))
    except CatchableError:
      return err("failed to mount waku store protocol: " & getCurrentExceptionMsg())

    if storeServiceConf.storeSyncConf.isSome():
      let confStoreSync = storeServiceConf.storeSyncConf.get()

      (
        await node.mountStoreSync(
          conf.networkConf.clusterId,
          subscribeShards,
          confStoreSync.rangeSec,
          confStoreSync.intervalSec,
          confStoreSync.relayJitterSec,
          int(conf.networkConf.maxMessageSizeBytes),
        )
      ).isOkOr:
        return err("failed to mount waku store sync protocol: " & $error)

      if optString(conf.protocolsConf.store.storeNode).isSome():
        let storeNode = parsePeerInfo(
          optString(conf.protocolsConf.store.storeNode).get()
        ).valueOr:
          return err("failed to set node waku store-sync peer: " & error)

        node.peerManager.addServicePeer(storeNode, WakuReconciliationCodec)
        node.peerManager.addServicePeer(storeNode, WakuTransferCodec)

  mountStoreClient(node, int(conf.networkConf.maxMessageSizeBytes))
  if optString(conf.protocolsConf.store.storeNode).isSome():
    let storeNode = parsePeerInfo(optString(conf.protocolsConf.store.storeNode).get()).valueOr:
      return err("failed to set node waku store peer: " & error)
    node.peerManager.addServicePeer(storeNode, WakuStoreCodec)

  if conf.protocolsConf.store.configuredStoreNodesOnly:
    var storePeers: seq[RemotePeerInfo]
    for storeNode in conf.networkConf.storeNodes:
      let storePeer = parsePeerInfo(storeNode).valueOr:
        return err("failed to parse store node " & storeNode & ": " & error)
      storePeers.add(storePeer)
    node.peerManager.setExclusivePeers(WakuStoreCodec, storePeers)

  if conf.networkConf.sharding.kind == AutoSharding:
    node.mountAutoSharding(conf.networkConf.clusterId, conf.networkConf.sharding.shards).isOkOr:
      return err("failed to mount waku auto sharding: " & error)
  else:
    info "Auto sharding is disabled"

  for shardId in conf.networkConf.extraListenShards:
    node.subscriptionManager.extraListenShards.add(
      $RelayShard(clusterId: conf.networkConf.clusterId, shardId: shardId)
    )

  # Mount relay on all nodes
  let shards = subscribeShards.mapIt(
    RelayShard(clusterId: conf.networkConf.clusterId, shardId: uint16(it))
  )

  if conf.protocolsConf.relay:
    debug "Setting max message size", num_bytes = conf.networkConf.maxMessageSizeBytes

    (await mountRelay(node, maxMessageSize = int(conf.networkConf.maxMessageSizeBytes))).isOkOr:
      return err("failed to mount waku relay protocol: " & $error)

    # Add validation keys to protected topics
    var subscribedProtectedShards: seq[ProtectedShard]
    for shardKey in conf.networkConf.protectedShards:
      if shardKey.shard notin subscribeShards:
        warn "protected shard not in subscribed shards, skipping adding validator",
          protectedShard = shardKey.shard, subscribedShards = shards
        continue
      subscribedProtectedShards.add(shardKey)
      notice "routing only signed traffic",
        protectedShard = shardKey.shard, publicKey = shardKey.key
    node.wakuRelay.addSignedShardsValidator(
      subscribedProtectedShards, conf.networkConf.clusterId
    )

  if conf.rendezvousEnabled():
    await node.mountRendezvous(conf.networkConf.clusterId, shards)
    await node.mountRendezvousClient(conf.networkConf.clusterId)

  # Keepalive mounted on all nodes
  try:
    await mountLibp2pPing(node)
  except CatchableError:
    return err("failed to mount libp2p ping protocol: " & getCurrentExceptionMsg())

  ?(await node.mountConfiguredRln(conf))

  # NOTE Must be mounted after relay
  if conf.protocolsConf.lightpushService():
    try:
      (await mountLightPush(node, node.rateLimitSettings.getSetting(LIGHTPUSH))).isOkOr:
        return err("failed to mount waku lightpush protocol: " & $error)

      (await mountLegacyLightPush(node, node.rateLimitSettings.getSetting(LIGHTPUSH))).isOkOr:
        return err("failed to mount waku legacy lightpush protocol: " & $error)
    except CatchableError:
      return err("failed to mount waku lightpush protocol: " & getCurrentExceptionMsg())

  mountLightPushClient(node)
  mountLegacyLightPushClient(node)
  if optString(conf.protocolsConf.lightpush.lightpushNode).isSome():
    let lightPushNode = parsePeerInfo(
      optString(conf.protocolsConf.lightpush.lightpushNode).get()
    ).valueOr:
      return err("failed to set node waku lightpush peer: " & error)
    node.peerManager.addServicePeer(lightPushNode, WakuLightPushCodec)
    node.peerManager.addServicePeer(lightPushNode, WakuLegacyLightPushCodec)

  # Filter setup. NOTE Must be mounted after relay
  if conf.protocolsConf.filter.enabled:
    try:
      await mountFilter(
        node,
        maxFilterPeers = FilterMaxPeersToServe,
        rateLimitSetting = node.rateLimitSettings.getSetting(FILTER),
      )
    except CatchableError:
      return err("failed to mount waku filter protocol: " & getCurrentExceptionMsg())

  await node.mountFilterClient()
  if optString(conf.protocolsConf.filter.filterNode).isSome():
    let filterNode = parsePeerInfo(
      optString(conf.protocolsConf.filter.filterNode).get()
    ).valueOr:
      return err("failed to set node waku filter peer: " & error)
    try:
      node.peerManager.addServicePeer(filterNode, WakuFilterSubscribeCodec)
    except CatchableError:
      return
        err("failed to mount waku filter client protocol: " & getCurrentExceptionMsg())

  # waku peer exchange setup
  if conf.nodeConf.discovery.peerExchange:
    try:
      await mountPeerExchange(
        node,
        Opt.some(conf.networkConf.clusterId),
        node.rateLimitSettings.getSetting(PEEREXCHG),
      )
    except CatchableError:
      return
        err("failed to mount waku peer-exchange protocol: " & getCurrentExceptionMsg())

  if optString(conf.nodeConf.discovery.peerExchangeNode).isSome():
    let peerExchangeNode = parsePeerInfo(
      optString(conf.nodeConf.discovery.peerExchangeNode).get()
    ).valueOr:
      return err("failed to set node waku peer-exchange peer: " & error)
    node.peerManager.addServicePeer(peerExchangeNode, WakuPeerExchangeCodec)

  await node.mountPeerExchangeClient()

  let metricTopics = metricTopicLabels(conf, subscribeShards)
  node.peerManager.metricTopics = metricTopics
  if not node.wakuRelay.isNil():
    node.wakuRelay.metricTopics = metricTopics
  if not node.wakuArchive.isNil():
    node.wakuArchive.metricTopics = metricTopics
  if not node.wakuStoreClient.isNil():
    node.wakuStoreClient.metricTopics = metricTopics

  return ok()

## Start node

proc connectBootstrapNodes(
    node: WakuNode,
    conf: KernelConf,
    staticNodes: seq[string],
    dynamicBootstrapNodes: seq[RemotePeerInfo],
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  if staticNodes.len > 0:
    try:
      await connectToNodes(node, staticNodes, "static")
    except CancelledError as exc:
      raise exc
    except CatchableError:
      return err("failed to connect to static nodes: " & getCurrentExceptionMsg())

  if dynamicBootstrapNodes.len > 0:
    info "Connecting to dynamic bootstrap peers"
    try:
      await connectToNodes(node, dynamicBootstrapNodes, "dynamic bootstrap")
    except CancelledError as exc:
      raise exc
    except CatchableError:
      return
        err("failed to connect to dynamic bootstrap nodes: " & getCurrentExceptionMsg())

  # Retrieve px peers and add them to the peer store.
  if optString(conf.nodeConf.discovery.peerExchangeNode).isSome():
    var desiredOutDegree = DefaultPXNumPeersReq
    if not node.wakuRelay.isNil() and node.wakuRelay.parameters.d.uint64() > 0:
      desiredOutDegree = node.wakuRelay.parameters.d.uint64()
    (await node.fetchPeerExchangePeers(desiredOutDegree)).isOkOr:
      debug "Error while fetching peers from peer exchange", error = error

  return ok()

proc connectBootstrapNodesBackground*(
    node: WakuNode,
    conf: KernelConf,
    staticNodes: seq[string],
    dynamicBootstrapNodes: seq[RemotePeerInfo],
) {.async: (raises: [CancelledError]).} =
  (await connectBootstrapNodes(node, conf, staticNodes, dynamicBootstrapNodes)).isOkOr:
    debug "Background bootstrap connection failed", error = error

proc startNode*(
    node: WakuNode,
    conf: KernelConf,
    dynamicBootstrapNodes: seq[RemotePeerInfo] = @[],
    blockingBootstrap = true,
    periodicLoops = true,
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Start a configured node and all mounted protocols.
  ## Connect to static nodes and start keep-alive.
  ## When `blockingBootstrap` is false, bootstrap dials run in the background.
  ## `periodicLoops` is true by default.

  let staticNodes = conf.staticNodes().valueOr:
    return err("could not start the node: " & error)
  let discv5Conf = conf.discv5Conf().valueOr:
    return err("could not start the node: " & error)

  info "Running nwaku node", version = git_version

  try:
    await node.start(periodicLoops = periodicLoops)
  except CancelledError as exc:
    raise exc
  except CatchableError:
    return err("failed to start waku node: " & getCurrentExceptionMsg())

  # Backend work that needs a running node, such as the external backend's
  # membership check, its first call to the host. The backend handles its own
  # failures, so the node starts regardless; only cancellation stops startup.
  if periodicLoops and not node.rlnStartupHookRan and node.rlnPlugin.isSome() and
      not node.rlnPlugin.get().onNodeStarted.isNil():
    await node.rlnPlugin.get().onNodeStarted()
    node.rlnStartupHookRan = true

  # With `configuredStoreNodesOnly`, the store client health counts only the
  # configured store nodes that are connected. Do not wait for the dials, so
  # an unreachable store node does not make the start slow. `stop` cancels them.
  if periodicLoops and conf.protocolsConf.store.configuredStoreNodesOnly:
    node.storeNodesConnectFut =
      node.connectToNodes(conf.configuredStoreNodes(), "store")

  if blockingBootstrap:
    ?(await connectBootstrapNodes(node, conf, staticNodes, dynamicBootstrapNodes))
  else:
    node.bootstrapConnectFut =
      connectBootstrapNodesBackground(node, conf, staticNodes, dynamicBootstrapNodes)

  # TODO: behavior described by comment is undesired. PX as client should be used in tandem with discv5.
  #
  # Use px to periodically get peers if discv5 is disabled, as discv5 nodes have their own
  # periodic loop to find peers and px returned peers actually come from discv5
  if periodicLoops and discv5Conf.isNone():
    node.startPeerExchangeLoop()

  # Protect static peers before `peerManager.start()` runs the first prune tick.
  if periodicLoops and staticNodes.len > 0:
    node.peerManager.startStaticPeersRedial(staticNodes)

  # Maintain relay connections
  if periodicLoops and conf.protocolsConf.relay:
    node.peerManager.start()

  return ok()

proc setupNode*(
    conf: KernelConf, rng: crypto.Rng = crypto.newRng(), relay: Relay
): Future[Result[WakuNode, string]] {.async.} =
  let netConfig = (
    await conf.nodeConf.transport.netConfig(
      conf.networkConf.clusterId, conf.discv5UdpPort(), conf.wakuFlags()
    )
  ).valueOr:
    return err("failed to build the net config: " & error)

  let record = conf.enrRecord(netConfig).valueOr:
    return err("failed to create record: " & error)

  if isClusterMismatched(record, conf.networkConf.clusterId):
    error "cluster id mismatch configured shards"
    return err("cluster id mismatch configured shards")

  info "Setting up storage"

  ## Peer persistence
  var peerStore: Opt[WakuPeerStorage]
  if conf.nodeConf.peerManager.peerPersistence:
    peerStore = setupPeerStorage().valueOr:
      error "Setting up storage failed", error = "failed to setup peer store " & error
      return err("Setting up storage failed: " & error)

  info "Initializing node"

  let node = initNode(conf, netConfig, rng, record, peerStore, relay).valueOr:
    error "Initializing node failed", error = error
    return err("Initializing node failed: " & error)

  info "Mounting protocols"

  try:
    (await node.setupProtocols(conf)).isOkOr:
      error "Mounting protocols failed", error = error
      return err("Mounting protocols failed: " & error)
  except CatchableError:
    return err("Exception setting up protocols: " & getCurrentExceptionMsg())

  return ok(node)
