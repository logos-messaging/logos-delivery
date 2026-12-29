{.push raises: [].}

import
  std/[sequtils, strformat, strutils],
  results,
  chronicles,
  chronos,
  libp2p/protocols/connectivity/relay/relay,
  libp2p/protocols/connectivity/relay/client,
  libp2p/protocols/connectivity/autonat/types as autonat_types,
  libp2p/crypto/crypto,
  libp2p/protocols/pubsub/gossipsub,
  libp2p/protocols/ping,
  libp2p/services/autorelayservice,
  libp2p/services/hpservice,
  libp2p/peerid,
  libp2p/wire,
  eth/p2p/discoveryv5/enr,
  eth/p2p/discoveryv5/node as discv5_node,
  eth/net/utils,
  presto,
  metrics,
  metrics/chronos_httpserver,
  brokers/broker_context,
  logos_delivery/api/types,
  logos_delivery/api/kernel_api,
  logos_delivery/waku/[
    waku_core,
    waku_node,
    waku_archive,
    rln,
    waku_store,
    waku_filter_v2,
    waku_relay/protocol,
    waku_enr/sharding,
    common/logging,
    node/delivery_dialer,
    node/peer_manager,
    node/health_monitor,
    node/enr_addresses,
    net/net_config,
    node/waku_metrics,
    node/subscription_manager,
    node/waku_node/mix_rln,
    discovery/waku_dnsdisc,
    discovery/waku_discv5,
    discovery/discv5_peer_discovery,
    discovery/external_service_discovery,
    discovery/service_discovery,
    discovery/self_advertisement,
    discovery/autonat_service,
    waku_peer_exchange/protocol,
    requests/health_requests,
    requests/node_state_requests,
    factory/node_factory,
    waku_enr/capabilities,
    factory/app_callbacks,
    persistency/persistency,
    waku_lightpush/client,
    waku_lightpush_legacy/client,
    waku_store/client,
  ],
  logos_delivery/conf/kernel_conf,
  ./factory/waku_state_info,
  ./waku_core/topics/shard_ids

# Surfaces the Kernel API interface to consumers of the Waku layer.
# `MessageSeenEvent` now lives in `events/kernel_events` (surfaced by the concentrator).
export kernel_api

# `KernelConf` holds the auto-sharding shards as `ShardIds`.
export shard_ids

logScope:
  topics = "wakunode waku"

# Git version in git describe format (defined at compile time)
const git_version* {.strdefine.} = "n/a"

const DefaultEnrReconcileInterval* = 5.seconds
  ## nim-eth has no hook on its own record writes, so the node polls.

type Waku* = ref object ## Implements `KernelApi` (ops in `waku/api/*`).
  stateInfo*: WakuStateInfo
  conf*: KernelConf ## Validated, with the node key set.
  rng*: crypto.Rng

  key: crypto.PrivateKey

  wakuDiscv5*: WakuDiscoveryV5
    ## Set by discv5Discovery on start; kept for direct consumers
    ## (REST builder, ENR/address updates, FFI ops).
  discv5Discovery*: Discv5PeerDiscovery
  externalDiscovery*: ExternalServiceDiscovery
    ## Present when discovery is delegated to an external provider; the
    ## library layer installs its host transport.
  dynamicBootstrapNodes*: seq[RemotePeerInfo]
  dnsRetryLoopHandle: Future[void]
  networkConnLoopHandle: Future[void]
  enrReconcileLoopHandle*: Future[void]
  enrReconcileInterval*: Duration = DefaultEnrReconcileInterval
  enrReachable: bool = true
    ## Whether the record last carried a host. Only a change is worth a log.

  node*: WakuNode

  healthMonitor*: NodeHealthMonitor

  metricsServer*: MetricsHttpServerRef
  metricsLogHandle: Future[void]
  transportPaused: bool
  loopsPaused: bool
  appCallbacks*: AppCallbacks

  brokerCtx*: BrokerContext

  persistency*: Persistency

func isEdge*(waku: Waku): bool =
  ## True for an edge node with filter client and no relay or server protocols.
  not waku.isNil() and not waku.node.isNil() and waku.node.wakuRelay.isNil() and
    not waku.node.wakuFilterClient.isNil() and waku.node.wakuStore.isNil() and
    waku.node.wakuArchive.isNil() and waku.node.wakuStoreResume.isNil() and
    waku.node.wakuStoreReconciliation.isNil() and waku.node.wakuStoreTransfer.isNil() and
    waku.node.wakuFilter.isNil() and waku.node.wakuLightPush.isNil() and
    waku.node.wakuLegacyLightPush.isNil() and waku.node.wakuRendezvous.isNil()

func isEdgePaused*(waku: Waku): bool =
  ## True while transport is paused or tearing down for pause.
  not waku.isNil() and waku.transportPaused

func isKeepReceivingPaused*(waku: Waku): bool =
  ## True while periodic background loops are paused with filter receiving active.
  not waku.isNil() and waku.loopsPaused

proc beginPause*(waku: Waku) =
  ## Rejects new sends, kernel network ops, and outbound dials synchronously.
  if waku.isNil():
    return
  waku.transportPaused = true
  if not waku.node.isNil() and not waku.node.switch.isNil():
    waku.node.switch.abortDials()

proc setupSwitchServices*(
    node: WakuNode, conf: KernelConf, circuitRelay: Relay, rng: crypto.Rng
) =
  if not conf.nodeConf.transport.circuitRelayClient and
      not conf.wakuFlags().isServiceNode():
    ## AutoNAT's verdict only decides whether a mix hop advertises itself. A
    ## node that serves nothing (an edge node) is no hop, so AutoNAT would
    ## only add traffic, which wakes a mobile device.
    return

  proc onReservation(addresses: seq[MultiAddress]) {.gcsafe, raises: [].} =
    ## This callback only logs the change. When a reservation drops, libp2p
    ## keeps peerInfo unchanged and the route stays until the next update.
    info "circuit relay reservation change", addrs = $addresses

  # AutoNAT's verdict decides whether this node advertises its mix key.
  let autonatService = getAutonatService(
    rng,
    proc(reachability: NetworkReachability) {.gcsafe, raises: [].} =
      node.setMixReachability(reachability),
  )
  let newService =
    if conf.nodeConf.transport.circuitRelayClient:
      ## The node assumes it is behind NAT.
      ## It requests circuit-relay reservations to stay reachable.
      const MaxNumRelayServers = 2
      let autoRelayService = AutoRelayService.new(
        MaxNumRelayServers, RelayClient(circuitRelay), onReservation, rng
      )
      Service(HPService.new(autonatService, autoRelayService))
    else:
      Service(autonatService)

  # Switch.start configures and starts every service that is in this list, so
  # the service must be added before the node starts.
  node.switch.services.add(newService)

## Initialisation

proc newCircuitRelay(isRelayClient: bool): Relay =
  # TODO: Does it mean it's a circuit-relay server when it's false?
  if isRelayClient:
    return RelayClient.new()
  return Relay.new()

proc setupAppCallbacks(
    node: WakuNode,
    conf: KernelConf,
    appCallbacks: AppCallbacks,
    healthMonitor: NodeHealthMonitor,
): Result[void, string] =
  if appCallbacks.isNil():
    info "No external callbacks to be set"
    return ok()

  if not appCallbacks.relayHandler.isNil():
    if node.wakuRelay.isNil():
      return err("Cannot configure relayHandler callback without Relay mounted")

    let subscribeShards = conf.subscribeShards().valueOr:
      return err("could not derive the shards of the relay handler: " & error)
    for shardId in subscribeShards.deduplicate():
      let topic = $RelayShard(clusterId: conf.networkConf.clusterId, shardId: shardId)
      node.subscribe((kind: PubsubSub, topic: topic), appCallbacks.relayHandler).isOkOr:
        return err(fmt"Could not subscribe {topic}: " & $error)

  if not appCallbacks.topicHealthChangeHandler.isNil():
    if node.wakuRelay.isNil():
      return
        err("Cannot configure topicHealthChangeHandler callback without Relay mounted")
    node.wakuRelay.onTopicHealthChange = appCallbacks.topicHealthChangeHandler

  if not appCallbacks.connectionChangeHandler.isNil():
    if node.peerManager.isNil():
      return
        err("Cannot configure connectionChangeHandler callback with empty peer manager")
    node.peerManager.onConnectionChange = appCallbacks.connectionChangeHandler

  if not appCallbacks.connectionStatusChangeHandler.isNil():
    if healthMonitor.isNil():
      return
        err("Cannot configure connectionStatusChangeHandler with empty health monitor")

    healthMonitor.onConnectionStatusChange = appCallbacks.connectionStatusChangeHandler

  return ok()

proc provideNodeState(waku: Waku) =
  ## Node-state getters for loosely-coupled components (discovery backends).
  ## Provided at `new` and again at every `start` (discovery backends read them
  ## while starting); `stop` clears them so a stopped node hands out no state.
  ## reprovideIt: replace-or-insert, idempotent across restarts.
  discard GetNodeSwitch.reprovideIt(waku.brokerCtx):
    ok(waku.node.switch)
  discard GetNodePeerManager.reprovideIt(waku.brokerCtx):
    ok(waku.node.peerManager)
  discard GetNodeEnr.reprovideIt(waku.brokerCtx):
    ok(waku.node.enr)
  discard GetNodeKey.reprovideIt(waku.brokerCtx):
    ok(waku.key)
  discard GetNodePeerInfo.reprovideIt(waku.brokerCtx):
    ok(waku.node.switch.peerInfo)
  discard GetDynamicBootstrapNodes.reprovideIt(waku.brokerCtx):
    ok(waku.dynamicBootstrapNodes)

proc clearNodeState(waku: Waku) =
  GetNodeSwitch.clearProvider(waku.brokerCtx)
  GetNodePeerManager.clearProvider(waku.brokerCtx)
  GetNodeEnr.clearProvider(waku.brokerCtx)
  GetNodeKey.clearProvider(waku.brokerCtx)
  GetNodePeerInfo.clearProvider(waku.brokerCtx)
  GetDynamicBootstrapNodes.clearProvider(waku.brokerCtx)

proc new*(
    T: type Waku, conf: KernelConf, appCallbacks: AppCallbacks = nil
): Future[Result[Waku, string]] {.async.} =
  let rng = crypto.newRng()
  let brokerCtx = globalBrokerContext()

  # Validate before `setupLog`: logging is process-wide, so a rejected config
  # must not mutate it for live nodes.
  conf.validate().isOkOr:
    return err("invalid kernel config: " & error)

  let log = conf.nodeConf.log
  logging.setupLog(log.level, log.format, log.output).isOkOr:
    return err("could not set up logging in Waku.new: " & error)

  var conf = conf
  conf.nodeConf.ensureNodeKey(rng).isOkOr:
    return err("could not set the node key: " & error)
  conf.logConf()

  let discv5Conf = conf.discv5Conf().valueOr:
    return err("could not derive the discv5 config: " & error)
  let externalDiscoveryConf = conf.externalDiscoveryConf().valueOr:
    return err("could not derive the external discovery config: " & error)

  let relay = newCircuitRelay(conf.nodeConf.transport.circuitRelayClient)

  let node = (await setupNode(conf, rng, relay)).valueOr:
    error "Failed setting up node", error = $error
    return err("Failed setting up node: " & $error)

  let healthMonitor =
    NodeHealthMonitor.new(node, conf.nodeConf.transport.dnsNameServers)

  node.setupAppCallbacks(conf, appCallbacks, healthMonitor).isOkOr:
    error "Failed setting up app callbacks", error = error
    return err("Failed setting up app callbacks: " & $error)

  var waku = Waku(
    stateInfo: WakuStateInfo.init(node, conf),
    conf: conf,
    rng: rng,
    key: conf.nodeConf.nodeKey.get(),
    node: node,
    healthMonitor: healthMonitor,
    appCallbacks: appCallbacks,
    brokerCtx: brokerCtx,
  )

  waku.node.setupSwitchServices(conf, relay, rng)

  if discv5Conf.isSome():
    waku.discv5Discovery =
      Discv5PeerDiscovery.create(discv5Conf.get(), conf.nodeConf.transport.address, rng)
    node.attachDiscovery(waku.discv5Discovery)

  if externalDiscoveryConf.isSome():
    let extConf = externalDiscoveryConf.get()
    waku.externalDiscovery = ExternalServiceDiscovery.create(
      conf.networkConf.clusterId, extConf.serviceLookupInterval,
      extConf.randomLookupInterval,
    )
    node.attachDiscovery(waku.externalDiscovery)

  waku.provideNodeState()

  ## What a host must set up before `start` (a plugin, bootstrap peers). It is
  ## a pure function of this instance's config and captures nothing else, so
  ## unlike the node-state getters it stays registered across stop/start for
  ## the instance's lifetime: a host may query it while the node is stopped.
  discard GetDiscoveryRequirements.reprovideIt(waku.brokerCtx):
    let ext = externalDiscoveryConf
    ok(
      DiscoveryRequirements(
        isExternalServiceDiscoveryProvided: ext.isSome(),
        bootstrapNodes:
          if ext.isSome():
            ext.get().bootstrapNodes
          else:
            @[],
      )
    )

  ok(waku)

proc getRunningNetConfig(waku: Waku): Future[Result[NetConfig, string]] {.async.} =
  ## The NetConfig of the running node: the configured transport with the ports
  ## it bound. The node's config stays as given.
  let (tcpPort, websocketPort, quicPort) = getPorts(
    waku.node.switch.peerInfo.listenAddrs
  ).valueOr:
    return err("Could not retrieve ports: " & error)

  var transport = waku.conf.nodeConf.transport
  if tcpPort.isSome():
    transport.tcpPort = tcpPort.get()

  if websocketPort.isSome() and transport.websocket.isSome():
    transport.websocket.get().port = websocketPort.get()

  if quicPort.isSome() and transport.quic:
    transport.quicPort = Opt.some(quicPort.get())

  var discv5UdpPort = waku.conf.discv5UdpPort()
  if discv5UdpPort.isSome() and waku.node.ports.discv5Udp != 0:
    discv5UdpPort = Opt.some(Port(waku.node.ports.discv5Udp))

  let netConf = (
    await transport.netConfig(
      waku.conf.networkConf.clusterId, discv5UdpPort, waku.conf.wakuFlags()
    )
  ).valueOr:
    return err("Could not update NetConfig: " & error)

  return ok(netConf)

proc updateEnr(waku: Waku): Future[Result[void, string]] {.async.} =
  let netConf: NetConfig = (await getRunningNetConfig(waku)).valueOr:
    return err("error calling updateNetConfig: " & $error)
  ## discv5 bumped the seed record it was given, and a peer that cached the
  ## higher number ignores a lower one.
  var seqNum = waku.node.enr.seqNum
  if not waku.wakuDiscv5.isNil():
    seqNum = max(seqNum, waku.wakuDiscv5.protocol.localNode.record.seqNum)

  let record = waku.conf.enrRecord(netConf, seqNum + 1).valueOr:
    return err("ENR setup failed: " & error)

  if isClusterMismatched(record, waku.conf.networkConf.clusterId):
    return err("cluster-id mismatch configured shards")

  waku.node.enr = record
  waku.node.updateEnrConfiguredEndpoint(netConf)

  return ok()

proc recordEndpoint(record: enr.Record): Opt[discv5_node.Address] =
  ## The discv5 endpoint the record advertises, if it advertises one.
  let typed = record.toTyped().valueOr:
    return Opt.none(discv5_node.Address)
  if typed.ip.isNone() or typed.udp.isNone():
    return Opt.none(discv5_node.Address)
  return
    Opt.some(discv5_node.Address(ip: ipv4(typed.ip.get()), port: Port(typed.udp.get())))

proc captureLearnedEndpoint(node: WakuNode, wakuDiscv5: WakuDiscoveryV5) =
  ## discv5 writes the host it learned into its own record and tells nobody.
  ## Every write that can replace that record reads it first, or the update
  ## is gone before the next reconcile tick can see it. A shard update also
  ## writes the record, so only a moved endpoint counts as learning.
  let live = wakuDiscv5.protocol.localNode.record
  if live == node.enr:
    return
  let liveEndpoint = recordEndpoint(live)
  if liveEndpoint == recordEndpoint(node.enr):
    return
  node.enrLearnedEndpoint = liveEndpoint.map(
    proc(a: discv5_node.Address): DiscoveryEndpoint =
      (ip: a.ip, udp: a.port)
  )

proc refreshEnrAddrs*(
    node: WakuNode, key: crypto.PrivateKey, wakuDiscv5: WakuDiscoveryV5
): Result[void, string] =
  ## With discv5, update its live record and copy the result back. A host
  ## discv5 learned from its peers stays the host of the record.
  if wakuDiscv5.isNil():
    return node.enr.updateEnrAddresses(key, node.enrAddresses(), node.enrBaseline())

  node.captureLearnedEndpoint(wakuDiscv5)

  let local = wakuDiscv5.protocol.localNode
  ## Not `local.address`: the line below writes it from the record we are
  ## about to write, so reading it back would feed our own host in as though
  ## peers had voted for it, and no later address could ever replace it.
  ?local.record.updateEnrAddresses(
    key, node.enrAddresses(), node.enrBaseline(), node.enrLearnedEndpoint
  )
  node.enr = local.record
  local.address = recordEndpoint(local.record)
  return ok()

proc reconcileEnrAddrs*(
    node: WakuNode, key: crypto.PrivateKey, wakuDiscv5: WakuDiscoveryV5
): Result[bool, string] =
  ## discv5 writes the host it learned into its own record, with the `tcp`
  ## the record had, and tells nobody. Writing again pairs that host with a
  ## `tcp` that fits it. True when it wrote.
  if wakuDiscv5.isNil() or wakuDiscv5.protocol.localNode.record == node.enr:
    return ok(false)
  ?refreshEnrAddrs(node, key, wakuDiscv5)
  return ok(true)

proc logEnrReachability(waku: Waku) =
  ## Without an address the record advertises nothing anyone can dial. That is
  ## a normal edge-node state, so it is a notice, and only on a change.
  let reachable = waku.node.enr.hasDialableAddress()
  if reachable == waku.enrReachable:
    return
  waku.enrReachable = reachable
  if reachable:
    notice "ENR now advertises a reachable host", enr = waku.node.enr.toURI()
  else:
    notice "ENR carries no reachable host, so peers cannot dial this node. " &
      "Set --nat, --ext-ip, --dns4-domain-name or --ext-multiaddr to advertise one"

proc enrReconcileLoop(waku: Waku): Future[void] {.async.} =
  while true:
    await sleepAsync(waku.enrReconcileInterval)
    let written = reconcileEnrAddrs(waku.node, waku.key, waku.wakuDiscv5).valueOr:
      error "failed to reconcile the ENR with the discv5 record", error = error
      continue
    if written:
      info "ENR reconciled with the discv5 record", enr = waku.node.enr.toURI()
      waku.logEnrReachability()

proc updateWaku(waku: Waku): Future[Result[void, string]] {.async.} =
  (await updateEnr(waku)).isOkOr:
    return err("error calling updateEnr: " & $error)

  if not waku.wakuDiscv5.isNil():
    ## Copy the startup ENR into the live discv5 record once. Shard updates
    ## and multiaddr refreshes then update that record in place. The seed
    ## also gave discv5 its own address; the rebuild replaces that too.
    waku.wakuDiscv5.protocol.localNode.record = waku.node.enr
    waku.wakuDiscv5.protocol.localNode.address = Opt.none(discv5_node.Address)
    ## Seeding is not learning: from here on, a record that moved is discv5's.
    waku.node.enrLearnedEndpoint = Opt.none(DiscoveryEndpoint)

  ?refreshEnrAddrs(waku.node, waku.key, waku.wakuDiscv5)

  return ok()

proc startDnsDiscoveryRetryLoop(waku: Waku): Future[void] {.async.} =
  while true:
    await sleepAsync(30.seconds)
    let dnsDiscoveryConf = waku.conf.dnsDiscoveryConf().valueOr:
      debug "Deriving the DNS discovery config failed", error = error
      continue
    if dnsDiscoveryConf.isSome():
      let dnsDiscoveryConf = dnsDiscoveryConf.get()
      waku.dynamicBootstrapNodes = (
        await waku_dnsdisc.retrieveDynamicBootstrapNodes(
          dnsDiscoveryConf.enrTreeUrl, waku.conf.nodeConf.transport.dnsNameServers
        )
      ).valueOr:
        debug "Retrieving dynamic bootstrap nodes failed", error = error
        continue

    if not waku.wakuDiscv5.isNil():
      let dynamicBootstrapEnrs =
        waku.dynamicBootstrapNodes.filterIt(it.hasUdpPort()).mapIt(it.enr.get().toUri())
      var discv5BootstrapEnrs: seq[enr.Record]
      # parse enrURIs from the configuration and add the resulting ENRs to the discv5BootstrapEnrs seq
      for enrUri in dynamicBootstrapEnrs:
        addBootstrapNode(enrUri, discv5BootstrapEnrs)

      waku.wakuDiscv5.updateBootstrapRecords(
        waku.wakuDiscv5.protocol.bootstrapRecords & discv5BootstrapEnrs
      )

    info "Connecting to dynamic bootstrap peers"
    try:
      await connectToNodes(waku.node, waku.dynamicBootstrapNodes, "dynamic bootstrap")
    except CatchableError:
      debug "Failed to connect to dynamic bootstrap nodes",
        error = getCurrentExceptionMsg()
    return

proc closePersistency(waku: Waku) =
  ## Clears the GetPersistency provider and joins any persistency worker threads.
  ## Idempotent and shared by `stop` and a failed `start`.
  GetPersistency.clearProvider(waku.brokerCtx)
  if not waku.persistency.isNil():
    waku.persistency.close()
    waku.persistency = nil

proc clearStopProviders(waku: Waku) =
  ## Clears providers dropped by `stop` so a later `start` can re-set them.
  ## GetDiscoveryRequirements stays until `close`.
  RequestConnectionStatus.clearProvider(waku.brokerCtx)
  RequestProtocolHealth.clearProvider(waku.brokerCtx)
  RequestHealthReport.clearProvider(waku.brokerCtx)
  waku.clearNodeState()

proc stopPeriodicWakuLoops(waku: Waku) {.async: (raises: []).} =
  ## Stops Waku metrics log, DNS retry, ENR reconcile, PX cache, and Mix RLN loops.
  if not waku.metricsLogHandle.isNil():
    await waku.metricsLogHandle.cancelAndWait()
    waku.metricsLogHandle = nil

  if not waku.dnsRetryLoopHandle.isNil():
    await waku.dnsRetryLoopHandle.cancelAndWait()
    waku.dnsRetryLoopHandle = nil

  if not waku.enrReconcileLoopHandle.isNil():
    await waku.enrReconcileLoopHandle.cancelAndWait()
    waku.enrReconcileLoopHandle = nil

  if not waku.node.isNil() and not waku.node.wakuPeerExchange.isNil():
    await waku.node.wakuPeerExchange.stopCacheRefresh()

  if not waku.node.isNil():
    await waku.node.stopMixRln()

  waku.wakuDiscv5 = nil

proc closeDiscoveryBackends(waku: Waku) =
  ## Clears discovery BrokerImplement providers and event listeners.
  ## Prevents destroyed nodes from staying rooted on recycled worker threads.
  if waku.node.isNil():
    return
  for discovery in waku.node.discoveries:
    if discovery of Discv5PeerDiscovery:
      Discv5PeerDiscovery(discovery).close()
    elif discovery of ExternalServiceDiscovery:
      ExternalServiceDiscovery(discovery).clearPluginProviders()
      ExternalServiceDiscovery(discovery).close()
    elif discovery of ServicePeerDiscovery:
      ServicePeerDiscovery(discovery).close()
    else:
      error "Unhandled discovery backend on close", ctx = $discovery.brokerCtx
  waku.node.discoveries.setLen(0)

proc stopWakuLoops(waku: Waku) {.async: (raises: []).} =
  ## Stops Waku-level loops, health monitor, and Prometheus metrics HTTP server.
  await waku.stopPeriodicWakuLoops()

  if not waku.metricsServer.isNil():
    try:
      await noCancel waku.metricsServer.close()
    except CatchableError as e:
      error "Failed to close metrics server", error = e.msg
    waku.metricsServer = nil

  if not waku.healthMonitor.isNil():
    await waku.healthMonitor.stopHealthMonitor()

proc stopTransport(waku: Waku) {.async: (raises: []).} =
  ## Stops transport sockets, discovery, metrics, and health monitor loops.
  ## Keeps subscriptions, persistency, and node-state providers for restart.
  await waku.stopWakuLoops()

  if not waku.node.isNil():
    try:
      await noCancel waku.node.stopTransport()
    except CatchableError as e:
      error "Failed to stop WakuNode transport", error = e.msg

  waku.wakuDiscv5 = nil

proc flushPersistency(
    waku: Waku
): Future[Result[void, string]] {.async: (raises: []).} =
  ## Drains queued persistency writes and checkpoints WAL across all open stores.
  if waku.isNil():
    return ok()
  var errors: seq[string]
  if not waku.persistency.isNil():
    try:
      (await noCancel waku.persistency.flush()).isOkOr:
        errors.add("persistency: " & $error)
    except CatchableError as e:
      errors.add("persistency: " & e.msg)
  if not waku.node.isNil() and not waku.node.peerManager.isNil() and
      not waku.node.peerManager.storage.isNil():
    waku.node.peerManager.storage.checkpoint().isOkOr:
      errors.add("peer storage: " & error)
  if errors.len > 0:
    return err("failed to flush persistency: " & errors.join("; "))
  return ok()

proc pauseTransport*(waku: Waku): Future[Result[void, string]] {.async: (raises: []).} =
  ## Stops transport sockets and loops, marks health paused, and flushes SQLite.
  waku.beginPause()
  waku.loopsPaused = false
  await waku.stopTransport()
  if not waku.healthMonitor.isNil():
    waku.healthMonitor.setPaused(true)
    try:
      await noCancel waku.healthMonitor.refreshHealth()
    except CatchableError as e:
      error "Failed to refresh health state on pause", error = e.msg
  return await waku.flushPersistency()

proc pauseForKeepReceiving*(
    waku: Waku
): Future[Result[void, string]] {.async: (raises: []).} =
  ## Stops periodic background loops while keeping Switch and filter receiving up.
  await waku.stopPeriodicWakuLoops()
  if not waku.metricsServer.isNil():
    try:
      await noCancel waku.metricsServer.close()
    except CatchableError as e:
      error "Failed to close metrics server", error = e.msg
    waku.metricsServer = nil
  if not waku.healthMonitor.isNil():
    await noCancel waku.healthMonitor.pausePeriodicLoops()
  if not waku.node.isNil():
    await noCancel waku.node.pauseBackgroundLoops()
  waku.loopsPaused = true
  if not waku.healthMonitor.isNil():
    try:
      await noCancel waku.healthMonitor.refreshHealth()
    except CatchableError as e:
      error "Failed to refresh health state on pause", error = e.msg
  return await waku.flushPersistency()

proc ensureMetricsRunning(
    waku: Waku
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  if waku.conf.nodeConf.metrics.isNone():
    return ok()
  let configuredMetrics = waku.conf.nodeConf.metrics.get()
  var metricsConf = configuredMetrics
  # Reuse the first bound port when free; fall back to Port(0) for auto-port configs.
  if waku.node.ports.metrics != 0:
    metricsConf.httpPort = Port(waku.node.ports.metrics)
  try:
    if waku.metricsServer.isNil():
      var started = await waku_metrics.startMetricsServer(
        metricsConf.httpAddress, metricsConf.httpPort
      )
      if started.isErr() and configuredMetrics.httpPort == Port(0) and
          waku.node.ports.metrics != 0:
        started =
          await waku_metrics.startMetricsServer(configuredMetrics.httpAddress, Port(0))
      let (server, port) = started.valueOr:
        return err("Starting monitoring and external interfaces failed: " & error)
      waku.metricsServer = server
      waku.node.ports.metrics = port.uint16
    if waku.metricsLogHandle.isNil():
      waku.metricsLogHandle = waku_metrics.startMetricsLogLoop()
  except CancelledError as exc:
    raise exc
  except CatchableError:
    return err(
      "Caught exception starting monitoring and external interfaces failed: " &
        getCurrentExceptionMsg()
    )
  return ok()

proc startTransport(
    waku: Waku, blockingBootstrap = true
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Starts transport sockets, discovery, health monitor, and metrics.
  ## Rolls back to stopped transport on error or cancellation.
  var transportStarted = false
  defer:
    if not transportStarted:
      await noCancel waku.stopTransport()

  let dnsDiscoveryConf = waku.conf.dnsDiscoveryConf().valueOr:
    return err("could not derive the DNS discovery config: " & error)
  if dnsDiscoveryConf.isSome() and waku.dynamicBootstrapNodes.len == 0:
    waku.dnsRetryLoopHandle = waku.startDnsDiscoveryRetryLoop()

  if not waku.node.wakuMixRln.isNil():
    ?(await waku.node.startMixRln(blockingCheck = blockingBootstrap))

  (
    await startNode(
      waku.node,
      waku.conf,
      waku.dynamicBootstrapNodes,
      blockingBootstrap = blockingBootstrap,
    )
  ).isOkOr:
    return err("error while calling startNode: " & $error)

  let bound = getPorts(waku.node.switch.peerInfo.listenAddrs).valueOr:
    return err("failed to read bound ports from switch: " & $error)
  waku.node.ports.tcp = bound.tcpPort.get(Port(0)).uint16
  waku.node.ports.webSocket = bound.websocketPort.get(Port(0)).uint16
  waku.node.ports.quic = bound.quicPort.get(Port(0)).uint16

  ## Discv5
  if not waku.discv5Discovery.isNil():
    ## Idempotent re-call surfaces any start failure that node.start() only logged.
    (await waku.discv5Discovery.startDiscoveryCancellable()).isOkOr:
      return err("failed to start waku discovery v5: " & error)

    waku.wakuDiscv5 = waku.discv5Discovery.inner

    if not waku.node.wakuPeerExchange.isNil():
      waku.node.wakuPeerExchange.startCacheRefresh(
        waku.wakuDiscv5.randomWalk(), waku.wakuDiscv5.discv5Ping()
      )

    let discoveryInfo = (await waku.discv5Discovery.backendInfo()).valueOr:
      return err("failed to read discv5 backend info: " & error)
    if discoveryInfo.boundPorts.len > 0:
      waku.node.ports.discv5Udp = discoveryInfo.boundPorts[0]

  ## Set the callback before updateWaku so an interim commit reaches the ENR.
  waku.node.onCommittedAddresses = proc() {.gcsafe, raises: [].} =
    refreshEnrAddrs(waku.node, waku.key, waku.wakuDiscv5).isOkOr:
      error "Failed to refresh ENR multiaddrs", error = $error
      return
    waku.logEnrReachability()

  ## External service discovery
  if not waku.externalDiscovery.isNil():
    ## Configured means required; turn any logged node.start() failure into an error.
    (await waku.externalDiscovery.startDiscoveryCancellable()).isOkOr:
      return err("failed to start external service discovery: " & error)

  ## Update waku data that is set dynamically on node start
  try:
    (await updateWaku(waku)).isOkOr:
      return err("Error in start: " & $error)
  except CancelledError as exc:
    raise exc
  except CatchableError:
    return err("Caught exception in start: " & getCurrentExceptionMsg())

  let subscribeShards = waku.conf.subscribeShards().valueOr:
    return err("could not derive the subscribed shards: " & error)
  waku.node.subscriptionManager.subscribeConfiguredShards(
    waku.conf.networkConf.clusterId, subscribeShards
  ).isOkOr:
    return err("failed to subscribe relay to configured shards: " & $error)

  waku.logEnrReachability()

  if not waku.wakuDiscv5.isNil():
    waku.enrReconcileLoopHandle = waku.enrReconcileLoop()

  ## Announce ourselves on the delivery network after shard subscriptions.
  ## The node advertises again whenever its mix key or membership record changes.
  if waku.conf.wakuFlags().isServiceNode():
    let provided = GetSelfAdvert.provideIt(waku.node.advertCtx):
      return
        ok(deliveryAdvertPart(waku.conf, waku.node.getShardsGetter(subscribeShards)()))
    let provider = provided.valueOr:
      return err("failed to provide the delivery advertisement: " & error)
    waku.node.keepAdvertProvider(provider)
  await waku.node.startRecordAdvertising()

  ## Health Monitor
  waku.healthMonitor.setPaused(false)
  waku.healthMonitor.startHealthMonitor().isOkOr:
    return err("failed to start health monitor: " & $error)

  ?(await waku.ensureMetricsRunning())
  waku.healthMonitor.setOverallHealth(HealthStatus.READY)

  transportStarted = true
  return ok()

proc resumeTransport*(
    waku: Waku
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Restarts transport with non-blocking bootstrap and rolls back to paused on failure.
  var resumed = false
  defer:
    if not resumed:
      (await noCancel waku.pauseTransport()).isOkOr:
        debug "Rollback pause after failed resumeTransport failed", error = error
  ?(await waku.startTransport(blockingBootstrap = false))
  waku.transportPaused = false
  waku.loopsPaused = false
  resumed = true
  return ok()

proc resumeFromKeepReceiving*(
    waku: Waku
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Restarts periodic loops and discovery without dropping filter connections.
  var resumed = false
  defer:
    if not resumed:
      (await noCancel waku.pauseForKeepReceiving()).isOkOr:
        debug "Rollback pause after failed resumeFromKeepReceiving failed",
          error = error

  let staticNodes = waku.conf.staticNodes().valueOr:
    return err("could not read static nodes on resume: " & error)
  let discv5Conf = waku.conf.discv5Conf().valueOr:
    return err("could not read discv5 config on resume: " & error)
  let dnsDiscoveryConf = waku.conf.dnsDiscoveryConf().valueOr:
    return err("could not derive the DNS discovery config: " & error)
  if dnsDiscoveryConf.isSome() and waku.dynamicBootstrapNodes.len == 0:
    waku.dnsRetryLoopHandle = waku.startDnsDiscoveryRetryLoop()

  if not waku.node.wakuMixRln.isNil():
    ?(await waku.node.startMixRln(blockingCheck = false))

  ?(await waku.node.resumeBackgroundLoops())

  if waku.conf.protocolsConf.store.configuredStoreNodesOnly:
    waku.node.storeNodesConnectFut =
      waku.node.connectToNodes(waku.conf.configuredStoreNodes(), "store")

  waku.node.bootstrapConnectFut = connectBootstrapNodesBackground(
    waku.node, waku.conf, staticNodes, waku.dynamicBootstrapNodes
  )

  if discv5Conf.isNone():
    waku.node.startPeerExchangeLoop()

  if staticNodes.len > 0:
    waku.node.peerManager.startStaticPeersRedial(staticNodes)

  if waku.conf.protocolsConf.relay:
    waku.node.peerManager.start()

  if not waku.discv5Discovery.isNil():
    (await waku.discv5Discovery.startDiscoveryCancellable()).isOkOr:
      return err("failed to start waku discovery v5: " & error)
    waku.wakuDiscv5 = waku.discv5Discovery.inner
    if not waku.node.wakuPeerExchange.isNil():
      waku.node.wakuPeerExchange.startCacheRefresh(
        waku.wakuDiscv5.randomWalk(), waku.wakuDiscv5.discv5Ping()
      )
    let discoveryInfo = (await waku.discv5Discovery.backendInfo()).valueOr:
      return err("failed to read discv5 backend info: " & error)
    if discoveryInfo.boundPorts.len > 0:
      waku.node.ports.discv5Udp = discoveryInfo.boundPorts[0]

  if not waku.externalDiscovery.isNil():
    (await waku.externalDiscovery.startDiscoveryCancellable()).isOkOr:
      return err("failed to start external service discovery: " & error)

  try:
    (await updateWaku(waku)).isOkOr:
      return err("Error in resume: " & $error)
  except CancelledError as exc:
    raise exc
  except CatchableError:
    return err("Caught exception in resume: " & getCurrentExceptionMsg())

  waku.logEnrReachability()

  if not waku.wakuDiscv5.isNil():
    waku.enrReconcileLoopHandle = waku.enrReconcileLoop()

  await waku.node.startRecordAdvertising()

  waku.healthMonitor.setPaused(false)
  waku.healthMonitor.resumePeriodicLoops().isOkOr:
    return err("failed to resume health monitor: " & error)

  ?(await waku.ensureMetricsRunning())

  waku.healthMonitor.setOverallHealth(HealthStatus.READY)
  waku.transportPaused = false
  waku.loopsPaused = false
  resumed = true
  return ok()

proc resumeToKeepReceiving*(
    waku: Waku
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Wakes a silent-paused edge node directly into keep-receiving pause mode.
  var transitioned = false
  defer:
    if not transitioned:
      waku.node.switch.uncapConnections()
      waku.node.switch.disableQuicDials(false)
      waku.beginPause()
      waku.loopsPaused = false
      await noCancel waku.stopTransport()

  waku.node.switch.disableQuicDials(true)
  (
    await startNode(
      waku.node,
      waku.conf,
      waku.dynamicBootstrapNodes,
      blockingBootstrap = true,
      periodicLoops = false,
    )
  ).isOkOr:
    return err("error while calling startNode: " & $error)

  let bound = getPorts(waku.node.switch.peerInfo.listenAddrs).valueOr:
    return err("failed to read bound ports from switch: " & $error)
  waku.node.ports.tcp = bound.tcpPort.get(Port(0)).uint16
  waku.node.ports.webSocket = bound.websocketPort.get(Port(0)).uint16
  waku.node.ports.quic = bound.quicPort.get(Port(0)).uint16

  waku.node.onCommittedAddresses = proc() {.gcsafe, raises: [].} =
    refreshEnrAddrs(waku.node, waku.key, waku.wakuDiscv5).isOkOr:
      error "Failed to refresh ENR multiaddrs", error = $error
      return
    waku.logEnrReachability()

  try:
    (await updateWaku(waku)).isOkOr:
      return err("Error in keepReceiving start: " & $error)
  except CancelledError as exc:
    raise exc
  except CatchableError:
    return err("Caught exception in keepReceiving start: " & getCurrentExceptionMsg())

  await waku.node.subscriptionManager.enterKeepReceivingEdgeFilter()

  waku.healthMonitor.setPaused(false)
  waku.healthMonitor.startHealthMonitor(periodicLoops = false).isOkOr:
    return err("failed to start health monitor: " & $error)
  waku.healthMonitor.setOverallHealth(HealthStatus.READY)

  waku.transportPaused = false
  waku.loopsPaused = true
  try:
    await noCancel waku.healthMonitor.refreshHealth()
  except CatchableError as e:
    error "Failed to refresh health state on keepReceiving wake", error = e.msg

  let flushRes = await noCancel waku.flushPersistency()
  transitioned = true
  return flushRes

proc stop*(
    waku: Waku
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  if not waku.node.isNil() and not waku.node.started and not waku.transportPaused:
    debug "stop: attempting to stop node that isn't running"

  try:
    if not waku.healthMonitor.isNil():
      waku.healthMonitor.setOverallHealth(HealthStatus.SHUTTING_DOWN)
      waku.healthMonitor.setPaused(false)

    waku.closePersistency()

    if not waku.metricsLogHandle.isNil():
      await waku.metricsLogHandle.cancelAndWait()
      waku.metricsLogHandle = nil

    if not waku.metricsServer.isNil():
      await waku.metricsServer.close()
      waku.metricsServer = nil

    waku.wakuDiscv5 = nil

    if not waku.node.isNil() and not waku.node.wakuPeerExchange.isNil():
      await waku.node.wakuPeerExchange.stopCacheRefresh()

    if not waku.node.isNil():
      await waku.node.stopMixRln()
      await waku.node.stop()
    waku.transportPaused = false
    waku.loopsPaused = false

    await waku.stopWakuLoops()

    ## Node-state getters: provided again by the next start(). Cleared after
    ## node.stop() because discovery backends read them while stopping.
    waku.clearStopProviders()
  except CancelledError as e:
    raise e
  except CatchableError as e:
    error "Waku stop failed", error = e.msg
    return err("waku stop failed: " & e.msg)

  return ok()

proc releaseResources(waku: Waku) {.async: (raises: []).} =
  ## Stops background loops, clears providers, and closes discovery and peer storage.
  await waku.stopWakuLoops()
  waku.wakuDiscv5 = nil
  waku.transportPaused = false
  waku.loopsPaused = false
  if not waku.node.isNil() and not waku.node.wakuArchive.isNil():
    await waku.node.wakuArchive.stopWait()
  waku.clearStopProviders()
  GetDiscoveryRequirements.clearProvider(waku.brokerCtx)
  waku.closeDiscoveryBackends()
  if not waku.node.isNil():
    waku.node.rlnPlugin.reset()
    if not waku.node.peerManager.isNil() and not waku.node.peerManager.storage.isNil():
      waku.node.peerManager.storage.close()

proc close*(
    waku: Waku
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Stops a node that will not start again and closes its storage drivers.
  ## Also clears instance-lifetime providers and closes discovery backends.
  defer:
    await noCancel waku.releaseResources()

  var errors: seq[string]
  (await waku.stop()).isOkOr:
    errors.add(error)

  if not waku.node.isNil() and not waku.node.wakuArchive.isNil():
    try:
      (await waku.node.wakuArchive.close()).isOkOr:
        errors.add("failed to close archive driver: " & error)
    except CancelledError as e:
      raise e
    except CatchableError as e:
      errors.add("failed to close archive driver: " & e.msg)

  if errors.len > 0:
    return err(errors.join("; "))
  return ok()

proc start*(waku: Waku): Future[Result[void, string]] {.async: (raises: []).} =
  if waku.transportPaused:
    return err("cannot start while node is paused")
  if waku.node.started:
    debug "start: waku node already started"
    return ok()

  info "Retrieve dynamic bootstrap nodes"

  ## Create Persistency and provide it first so startup can restore state.
  ## It stays inert until the first openJob, and the defer closes it on error.
  waku.persistency = Persistency.new(waku.conf.nodeConf.storagePath).valueOr:
    error "Failed to initialize persistency instance", error = $error
    return err("Failed to initialize persistency instance: " & $error)
  discard GetPersistency.reprovideIt(waku.brokerCtx):
    ok(waku.persistency)

  var startSucceeded = false
  defer:
    if not startSucceeded:
      await noCancel waku.stopWakuLoops()
      waku.wakuDiscv5 = nil
      if not waku.node.isNil():
        try:
          await noCancel waku.node.stop()
        except CatchableError as e:
          error "Failed to stop node after failed start", error = e.msg
      waku.clearStopProviders()
      waku.closePersistency()

  # Provide node state after the defer so every failed start clears it again.
  waku.provideNodeState()

  # Remount configured RLN after a prior `stop()` freed the previous instance.
  try:
    (await waku.node.mountConfiguredRln(waku.conf)).isOkOr:
      return err(error)
  except CatchableError as e:
    return err("failed to mount RLN backend: " & e.msg)

  let dnsDiscoveryConf = waku.conf.dnsDiscoveryConf().valueOr:
    return err("could not derive the DNS discovery config: " & error)
  if dnsDiscoveryConf.isSome():
    let dnsDiscoveryConf = dnsDiscoveryConf.get()
    let dynamicBootstrapNodesRes =
      try:
        await waku_dnsdisc.retrieveDynamicBootstrapNodes(
          dnsDiscoveryConf.enrTreeUrl, waku.conf.nodeConf.transport.dnsNameServers
        )
      except CancelledError:
        return err("Waku startup cancelled")
      except CatchableError as exc:
        Result[seq[RemotePeerInfo], string].err(
          "Retrieving dynamic bootstrap nodes failed: " & exc.msg
        )

    if dynamicBootstrapNodesRes.isErr():
      info "Retrieving dynamic bootstrap nodes failed, starting retry loop",
        error = dynamicBootstrapNodesRes.error
      waku.dynamicBootstrapNodes = @[]
    else:
      waku.dynamicBootstrapNodes = dynamicBootstrapNodesRes.get()

  try:
    (await waku.startTransport(blockingBootstrap = true)).isOkOr:
      return err(error)
  except CancelledError:
    return err("Waku startup cancelled")

  ## Setup RequestConnectionStatus provider

  RequestConnectionStatus.setProvider(
    waku.brokerCtx,
    proc(): Result[RequestConnectionStatus, string] =
      try:
        let healthReport = waku.healthMonitor.getSyncNodeHealthReport()
        return
          ok(RequestConnectionStatus(connectionStatus: healthReport.connectionStatus))
      except CatchableError:
        err("Failed to read health report: " & getCurrentExceptionMsg()),
  ).isOkOr:
    error "Failed to set RequestConnectionStatus provider", error = error

  ## Setup RequestProtocolHealth provider

  RequestProtocolHealth.setProvider(
    waku.brokerCtx,
    proc(
        protocol: WakuProtocol
    ): Future[Result[RequestProtocolHealth, string]] {.async.} =
      try:
        let protocolHealthStatus =
          await waku.healthMonitor.getProtocolHealthInfo(protocol)
        return ok(RequestProtocolHealth(healthStatus: protocolHealthStatus))
      except CatchableError:
        return err("Failed to get protocol health: " & getCurrentExceptionMsg()),
  ).isOkOr:
    error "Failed to set RequestProtocolHealth provider", error = error

  ## Setup RequestHealthReport provider

  RequestHealthReport.setProvider(
    waku.brokerCtx,
    proc(): Future[Result[RequestHealthReport, string]] {.async.} =
      try:
        let report = await waku.healthMonitor.getNodeHealthReport()
        return ok(RequestHealthReport(healthReport: report))
      except CatchableError:
        return err("Failed to get health report: " & getCurrentExceptionMsg()),
  ).isOkOr:
    error "Failed to set RequestHealthReport provider", error = error

  startSucceeded = true
  return ok()

{.pop.}
