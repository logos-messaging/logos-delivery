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
  ./internal_config,
  ./conf_builder/mix_conf_builder,
  ../rln/rln_lez/transport,
  ./networks_config,
  ./waku_conf,
  ./builder,
  ./validator_signed,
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
proc setupPeerStorage(): Result[Opt[WakuPeerStorage], string] =
  let db = ?SqliteDatabase.new(PeerPersistenceDbUrl)

  ?peer_store_sqlite_migrations.migrate(db)

  let res = WakuPeerStorage.new(db).valueOr:
    return err("failed to init peer store" & error)

  return ok(Opt.some(res))

## Init waku node instance

proc initNode(
    conf: WakuConf,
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
    if conf.webSocketConf.isSome() and conf.webSocketConf.get().secureConf.isSome():
      let wssConf = conf.webSocketConf.get().secureConf.get()
      (Opt.some(wssConf.keyPath), Opt.some(wssConf.certPath))
    else:
      (Opt.none(string), Opt.none(string))

  let nameResolver = newNameResolver(conf.dnsAddrsNameServers)

  # Build waku node instance
  var builder = WakuNodeBuilder.init()
  builder.withRng(rng)
  builder.withNodeKey(conf.nodeKey)
  builder.withRecord(record)
  builder.withNetworkConfiguration(netConfig)
  builder.withPeerStorage(pStorage, capacity = conf.peerStoreCapacity)
  builder.withSwitchConfiguration(
    maxConnections = Opt.some(conf.maxConnections.int),
    secureKey = secureKey,
    secureCert = secureCert,
    nameResolver = nameResolver,
    sendSignedPeerRecord = conf.relayPeerExchange,
      # We send our own signed peer record when peer exchange enabled
    agentString = Opt.some(conf.agentString),
  )
  builder.withColocationLimit(conf.colocationLimit)
  let natConf = natConfig(
    conf.endpointConf.natStrategy,
    conf.endpointConf.natDiscoveryTimeoutMs.int64.milliseconds,
  )
  if conf.endpointConf.extMultiAddrsOnly:
    ## libp2p announces this list as is. Port mapping would target listed
    ## ports that need not be bound, so leave it off.
    if natConf.isSome():
      info "Automatic NAT port mapping stays off under ext-multiaddr-only",
        natStrategy = $conf.endpointConf.natStrategy
  else:
    builder.withNatConfig(natConf)

  if conf.maxRelayPeers.isSome():
    let
      maxRelayPeers = conf.maxRelayPeers.get()
      maxConnections = conf.maxConnections
      # Calculate the ratio as percentages
      relayRatio = (maxRelayPeers.float / maxConnections.float) * 100
      serviceRatio = 100 - relayRatio

    builder.withPeerManagerConfig(
      maxConnections = conf.maxConnections,
      relayServiceRatio = $relayRatio & ":" & $serviceRatio,
      shardAware = conf.relayShardedPeerManagement,
    )
    warn "maxRelayPeers is deprecated, use relayServiceRatio instead",
      relayServiceRatio = $relayRatio & ":" & $serviceRatio
  else:
    builder.withPeerManagerConfig(
      maxConnections = conf.maxConnections,
      relayServiceRatio = conf.relayServiceRatio,
      shardAware = conf.relayShardedPeerManagement,
    )
  builder.withRateLimit(conf.rateLimit)
  builder.withCircuitRelay(relay)

  let node = ?builder.build().mapErr(
    proc(err: string): string =
      "failed to create waku node instance: " & err
  )

  ok(node)

## Mount protocols

func metricTopicLabels(conf: WakuConf): TopicLabels =
  ## Every shard the node is configured with; any other topic is labelled "other".
  var shards = conf.subscribeShards & conf.extraListenShards
  if conf.shardingConf.kind == AutoSharding:
    for shard in conf.shardingConf.shards:
      shards.add(shard)
  return TopicLabels.init(conf.clusterId, shards)

proc setupProtocols(
    node: WakuNode, conf: WakuConf
): Future[Result[void, string]] {.async.} =
  ## Setup configured protocols on an existing Waku v2 node.
  ## Optionally include persistent message storage.
  ## No protocols are started yet.

  node.mountMetadata(conf.clusterId, conf.subscribeShards).isOkOr:
    return err("failed to mount waku metadata protocol: " & error)

  var onFatalErrorAction = proc(msg: string) {.gcsafe, closure.} =
    ## Action to be taken when an internal error occurs during the node run.
    ## e.g. the connection with the database is lost and not recovered.
    error "Unrecoverable error occurred", error = msg
    quit(QuitFailure)

  #mount mix
  if conf.mixConf.isSome():
    let mixConf = conf.mixConf.get()
    var protection = Opt.none(SpamProtection)
    if mixConf.mixRlnConfig.isSome():
      node.wakuMixRln = ModuleRlnProtection.new(mixConf.mixRlnConfig.get(), rlnMixCall).valueOr:
        return err("failed to create Mix RLN adapter: " & error)
      protection = Opt.some(SpamProtection(node.wakuMixRln))
    elif conf.presetMix:
      # The preset turns Mix on for a node that sets no level, and gives it no
      # Mix RLN. That is how the preset runs, not a fault of this node.
      notice "Mix runs without Mix RLN, as the network preset does: no hop is rate limited"
    else:
      warn "Mix runs without Mix RLN: no hop is rate limited. Set mix-rln-registry-id, or turn mix off with mix=false"
    (
      await node.mountMix(
        conf.clusterId,
        mixConf.mixKey,
        mixConf.mixnodes,
        protection,
        allowAllAddresses = mixConf.allowAllAddresses,
        keyRotation = mixConf.keyRotation,
        cover = mixConf.coverConf(relay = conf.relay),
      )
    ).isOkOr:
      return err("failed to mount waku mix protocol: " & $error)

  # Setup service discovery
  if conf.kademliaDiscoveryConf.isSome():
    var kadConf = conf.kademliaDiscoveryConf.get()

    # Mix is not injected here: its key is advertised at runtime in the
    # delivery record (see advertiseSelf), so plugin-hosted kademlia gets it too.

    node.mountKademlia(kadConf).isOkOr:
      return err("failed to setup service discovery: " & error)

    node.attachDiscovery(ServicePeerDiscovery.create(node.wakuKademlia))
    # The ServicePeersRequest provider is set by WakuNode.start and cleared by
    # WakuNode.stop (startProvidersAndListeners / stopProvidersAndListeners).

  if conf.storeServiceConf.isSome():
    let storeServiceConf = conf.storeServiceConf.get()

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
          conf.clusterId,
          conf.subscribeShards,
          confStoreSync.rangeSec,
          confStoreSync.intervalSec,
          confStoreSync.relayJitterSec,
          int(conf.maxMessageSizeBytes),
        )
      ).isOkOr:
        return err("failed to mount waku store sync protocol: " & $error)

      if conf.remoteStoreNode.isSome():
        let storeNode = parsePeerInfo(conf.remoteStoreNode.get()).valueOr:
          return err("failed to set node waku store-sync peer: " & error)

        node.peerManager.addServicePeer(storeNode, WakuReconciliationCodec)
        node.peerManager.addServicePeer(storeNode, WakuTransferCodec)

  mountStoreClient(node, int(conf.maxMessageSizeBytes))
  if conf.remoteStoreNode.isSome():
    let storeNode = parsePeerInfo(conf.remoteStoreNode.get()).valueOr:
      return err("failed to set node waku store peer: " & error)
    node.peerManager.addServicePeer(storeNode, WakuStoreCodec)

  if conf.configuredStoreNodesOnly:
    var storePeers: seq[RemotePeerInfo]
    for storeNode in conf.presetStoreNodes:
      let storePeer = parsePeerInfo(storeNode).valueOr:
        return err("failed to parse store node " & storeNode & ": " & error)
      storePeers.add(storePeer)
    node.peerManager.setExclusivePeers(WakuStoreCodec, storePeers)

  if conf.storeServiceConf.isSome and conf.storeServiceConf.get().resume:
    node.setupStoreResume()

  if conf.shardingConf.kind == AutoSharding:
    node.mountAutoSharding(conf.clusterId, conf.shardingConf.shards).isOkOr:
      return err("failed to mount waku auto sharding: " & error)
  else:
    info "Auto sharding is disabled"

  for shardId in conf.extraListenShards:
    node.subscriptionManager.extraListenShards.add(
      $RelayShard(clusterId: conf.clusterId, shardId: shardId)
    )

  # Mount relay on all nodes
  var peerExchangeHandler = Opt.none(RoutingRecordsHandler)
  if conf.relayPeerExchange:
    proc handlePeerExchange(
        peer: PeerId, topic: string, peers: seq[RoutingRecordsPair]
    ) {.gcsafe.} =
      ## Handle peers received via gossipsub peer exchange
      # TODO: Only consider peers on pubsub topics we subscribe to
      let exchangedPeers = peers.filterIt(it.record.isSome())
        # only peers with populated records
        .mapIt(toRemotePeerInfo(it.record.get()))

      debug "adding exchanged peers",
        src = peer, topic = topic, numPeers = exchangedPeers.len

      for peer in exchangedPeers:
        # Peers added are filtered by the peer manager
        node.peerManager.addPeer(peer, PeerOrigin.PeerExchange)

    peerExchangeHandler = Opt.some(handlePeerExchange)

  let shards = conf.subscribeShards.mapIt(
    RelayShard(clusterId: conf.clusterId, shardId: uint16(it))
  )

  if conf.relay:
    debug "Setting max message size", num_bytes = conf.maxMessageSizeBytes

    (
      await mountRelay(
        node, peerExchangeHandler = peerExchangeHandler, int(conf.maxMessageSizeBytes)
      )
    ).isOkOr:
      return err("failed to mount waku relay protocol: " & $error)

    # Add validation keys to protected topics
    var subscribedProtectedShards: seq[ProtectedShard]
    for shardKey in conf.protectedShards:
      if shardKey.shard notin conf.subscribeShards:
        warn "protected shard not in subscribed shards, skipping adding validator",
          protectedShard = shardKey.shard, subscribedShards = shards
        continue
      subscribedProtectedShards.add(shardKey)
      notice "routing only signed traffic",
        protectedShard = shardKey.shard, publicKey = shardKey.key
    node.wakuRelay.addSignedShardsValidator(subscribedProtectedShards, conf.clusterId)

  if conf.rendezvous:
    await node.mountRendezvous(conf.clusterId, shards)
    await node.mountRendezvousClient(conf.clusterId)

  # Keepalive mounted on all nodes
  try:
    await mountLibp2pPing(node)
  except CatchableError:
    return err("failed to mount libp2p ping protocol: " & getCurrentExceptionMsg())

  # RLN backend selected by configuration source: each descriptor probes
  # whether its own source is present — host callbacks installed over the C
  # ABI (`logosdelivery_rln_set_plugin`) for the external backend, CLI/preset
  # configuration for the on-chain one. With no source present the node starts
  # without RLN.
  # Store sync asks the backend about messages that are as old as its range.
  let rlnHistoricRangeSec =
    if node.wakuStoreReconciliation.isNil():
      0'u64
    else:
      uint64(node.wakuStoreReconciliation.getEffectiveSyncRange().seconds)

  let rlnDescriptors = [
    rlnLezDescriptor(),
    rlnEvmDescriptor(
      conf.rlnEvmConf, onFatalErrorAction, node.brokerCtx, rlnHistoricRangeSec
    ),
  ]

  let selectedRln = selectRlnPlugin(rlnDescriptors, conf.rlnRelay).valueOr:
    return err("failed call selectRlnPlugin: " & $error)

  if selectedRln.isNone():
    info "No RLN backend configured; RLN is off"
  else:
    when defined(disable_rln):
      return
        err("the configuration enables RLN relay, but this build has -d:disable_rln")
    else:
      let descriptor = selectedRln.get()
      info "Mounting RLN backend", backend = descriptor.name
      let mounted = (await descriptor.mount()).valueOr:
        return err("failed to mount RLN backend" & $error)
      node.mountRln(
        mounted, RlnCommonConf(disableValidation: conf.rlnDisableValidation)
      )

  # NOTE Must be mounted after relay
  if conf.lightPush:
    try:
      (await mountLightPush(node, node.rateLimitSettings.getSetting(LIGHTPUSH))).isOkOr:
        return err("failed to mount waku lightpush protocol: " & $error)

      (await mountLegacyLightPush(node, node.rateLimitSettings.getSetting(LIGHTPUSH))).isOkOr:
        return err("failed to mount waku legacy lightpush protocol: " & $error)
    except CatchableError:
      return err("failed to mount waku lightpush protocol: " & getCurrentExceptionMsg())

  mountLightPushClient(node)
  mountLegacyLightPushClient(node)
  if conf.remoteLightPushNode.isSome():
    let lightPushNode = parsePeerInfo(conf.remoteLightPushNode.get()).valueOr:
      return err("failed to set node waku lightpush peer: " & error)
    node.peerManager.addServicePeer(lightPushNode, WakuLightPushCodec)
    node.peerManager.addServicePeer(lightPushNode, WakuLegacyLightPushCodec)

  # Filter setup. NOTE Must be mounted after relay
  if conf.filterServiceConf.isSome():
    let confFilter = conf.filterServiceConf.get()
    try:
      await mountFilter(
        node,
        subscriptionTimeout = chronos.seconds(confFilter.subscriptionTimeout),
        maxFilterPeers = confFilter.maxPeersToServe,
        maxFilterCriteriaPerPeer = confFilter.maxCriteria,
        rateLimitSetting = node.rateLimitSettings.getSetting(FILTER),
      )
    except CatchableError:
      return err("failed to mount waku filter protocol: " & getCurrentExceptionMsg())

  await node.mountFilterClient()
  if conf.remoteFilterNode.isSome():
    let filterNode = parsePeerInfo(conf.remoteFilterNode.get()).valueOr:
      return err("failed to set node waku filter peer: " & error)
    try:
      node.peerManager.addServicePeer(filterNode, WakuFilterSubscribeCodec)
    except CatchableError:
      return
        err("failed to mount waku filter client protocol: " & getCurrentExceptionMsg())

  # waku peer exchange setup
  if conf.peerExchangeService:
    try:
      await mountPeerExchange(
        node, Opt.some(conf.clusterId), node.rateLimitSettings.getSetting(PEEREXCHG)
      )
    except CatchableError:
      return
        err("failed to mount waku peer-exchange protocol: " & getCurrentExceptionMsg())

  if conf.remotePeerExchangeNode.isSome():
    let peerExchangeNode = parsePeerInfo(conf.remotePeerExchangeNode.get()).valueOr:
      return err("failed to set node waku peer-exchange peer: " & error)
    node.peerManager.addServicePeer(peerExchangeNode, WakuPeerExchangeCodec)

  if conf.peerExchangeDiscovery:
    await node.mountPeerExchangeClient()

  let metricTopics = metricTopicLabels(conf)
  node.peerManager.metricTopics = metricTopics
  if not node.wakuRelay.isNil():
    node.wakuRelay.metricTopics = metricTopics
  if not node.wakuArchive.isNil():
    node.wakuArchive.metricTopics = metricTopics
  if not node.wakuStoreClient.isNil():
    node.wakuStoreClient.metricTopics = metricTopics

  return ok()

## Start node

proc startNode*(
    node: WakuNode, conf: WakuConf, dynamicBootstrapNodes: seq[RemotePeerInfo] = @[]
): Future[Result[void, string]] {.async: (raises: []).} =
  ## Start a configured node and all mounted protocols.
  ## Connect to static nodes and start keep-alive.

  info "Running nwaku node", version = git_version

  try:
    await node.start()
  except CatchableError:
    return err("failed to start waku node: " & getCurrentExceptionMsg())

  # Backend work that needs a running node, such as the external backend's
  # membership check, its first call to the host. The backend handles its own
  # failures, so the node starts regardless; only cancellation stops startup.
  if node.rlnPlugin.isSome() and not node.rlnPlugin.get().onNodeStarted.isNil():
    try:
      await node.rlnPlugin.get().onNodeStarted()
    except CancelledError:
      return err("cancelled during the RLN backend start hook")

  # Connect to configured static nodes
  if conf.staticNodes.len > 0:
    try:
      await connectToNodes(node, conf.staticNodes, "static")
    except CatchableError:
      return err("failed to connect to static nodes: " & getCurrentExceptionMsg())

  # With `configuredStoreNodesOnly`, the store client health counts only the
  # configured store nodes that are connected. Do not wait for the dials, so
  # an unreachable store node does not make the start slow. `stop` cancels them.
  if conf.configuredStoreNodesOnly:
    node.storeNodesConnectFut =
      node.connectToNodes(conf.configuredStoreNodes(), "store")

  if dynamicBootstrapNodes.len > 0:
    info "Connecting to dynamic bootstrap peers"
    try:
      await connectToNodes(node, dynamicBootstrapNodes, "dynamic bootstrap")
    except CatchableError:
      return
        err("failed to connect to dynamic bootstrap nodes: " & getCurrentExceptionMsg())

  # retrieve px peers and add the to the peer store
  if conf.remotePeerExchangeNode.isSome():
    var desiredOutDegree = DefaultPXNumPeersReq
    if not node.wakuRelay.isNil() and node.wakuRelay.parameters.d.uint64() > 0:
      desiredOutDegree = node.wakuRelay.parameters.d.uint64()
    (await node.fetchPeerExchangePeers(desiredOutDegree)).isOkOr:
      debug "error while fetching peers from peer exchange", error = error

  # TODO: behavior described by comment is undesired. PX as client should be used in tandem with discv5.
  #
  # Use px to periodically get peers if discv5 is disabled, as discv5 nodes have their own
  # periodic loop to find peers and px returned peers actually come from discv5
  if conf.peerExchangeDiscovery and not conf.discv5Conf.isSome():
    node.startPeerExchangeLoop()

  # Protect static peers before `peerManager.start()` runs the first prune tick.
  if conf.staticNodes.len > 0:
    node.peerManager.startStaticPeersRedial(conf.staticNodes)

  # Maintain relay connections
  if conf.relay:
    node.peerManager.start()

  return ok()

proc setupNode*(
    wakuConf: WakuConf, rng: crypto.Rng = crypto.newRng(), relay: Relay
): Future[Result[WakuNode, string]] {.async.} =
  ## Libplum resolves an any strategy when the NAT service starts.
  wakuConf.endpointConf.natStrategy =
    await resolveNatStrategy(wakuConf.endpointConf.natStrategy)

  let netConfig = (
    await networkConfiguration(
      wakuConf.clusterId, wakuConf.endpointConf, wakuConf.discv5Conf,
      wakuConf.webSocketConf, wakuConf.quicConf, wakuConf.wakuFlags,
      wakuConf.dnsAddrsNameServers,
    )
  ).valueOr:
    error "failed to create internal config", error = error
    return err("failed to create internal config: " & error)

  let record = enrConfiguration(wakuConf, netConfig).valueOr:
    error "failed to create record", error = error
    return err("failed to create record: " & error)

  if isClusterMismatched(record, wakuConf.clusterId):
    error "cluster id mismatch configured shards"
    return err("cluster id mismatch configured shards")

  info "Setting up storage"

  ## Peer persistence
  var peerStore: Opt[WakuPeerStorage]
  if wakuConf.peerPersistence:
    peerStore = setupPeerStorage().valueOr:
      error "Setting up storage failed", error = "failed to setup peer store " & error
      return err("Setting up storage failed: " & error)

  info "Initializing node"

  let node = initNode(wakuConf, netConfig, rng, record, peerStore, relay).valueOr:
    error "Initializing node failed", error = error
    return err("Initializing node failed: " & error)

  info "Mounting protocols"

  try:
    (await node.setupProtocols(wakuConf)).isOkOr:
      error "Mounting protocols failed", error = error
      return err("Mounting protocols failed: " & error)
  except CatchableError:
    return err("Exception setting up protocols: " & getCurrentExceptionMsg())

  return ok(node)
