{.push raises: [].}

import
  std/[sequtils, strformat],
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
    factory/internal_config,
    factory/app_callbacks,
    persistency/persistency,
    waku_lightpush/client,
    waku_lightpush_legacy/client,
    waku_store/client,
  ],
  ./factory/waku_conf,
  ./factory/waku_state_info,
  ./waku_core/topics/shard_ids

# Surfaces the Kernel API interface to consumers of the Waku layer.
# `MessageSeenEvent` now lives in `events/kernel_events` (surfaced by the concentrator).
export kernel_api

# `WakuConf` holds the auto-sharding shards as `ShardIds`.
export shard_ids

logScope:
  topics = "wakunode waku"

# Git version in git describe format (defined at compile time)
const git_version* {.strdefine.} = "n/a"

const DefaultEnrReconcileInterval* = 5.seconds
  ## nim-eth has no hook on its own record writes, so the node polls.

type KadHost* {.pure.} = enum
  ## Where kademlia service discovery runs.
  None
  Undecided ## Plugin or in-process: the first `start` decides.
  InProcess
  Plugin

type Waku* = ref object ## Implements `KernelApi` (ops in `waku/api/*`).
  stateInfo*: WakuStateInfo
  conf*: WakuConf
  rng*: crypto.Rng

  key: crypto.PrivateKey

  wakuDiscv5*: WakuDiscoveryV5
    ## Set by discv5Discovery on start; kept for direct consumers
    ## (REST builder, ENR/address updates, FFI ops).
  discv5Discovery*: Discv5PeerDiscovery
  externalDiscovery*: ExternalServiceDiscovery
    ## Present when discovery is delegated to an external provider; the
    ## library layer installs its host transport.
  kadHost*: KadHost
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
  appCallbacks*: AppCallbacks

  brokerCtx*: BrokerContext

  persistency*: Persistency

proc setupSwitchServices*(
    node: WakuNode, conf: WakuConf, circuitRelay: Relay, rng: crypto.Rng
) =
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
    if conf.circuitRelayClient:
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
    conf: WakuConf,
    appCallbacks: AppCallbacks,
    healthMonitor: NodeHealthMonitor,
): Result[void, string] =
  if appCallbacks.isNil():
    info "No external callbacks to be set"
    return ok()

  if not appCallbacks.relayHandler.isNil():
    if node.wakuRelay.isNil():
      return err("Cannot configure relayHandler callback without Relay mounted")

    for shardId in conf.subscribeShards.deduplicate():
      let topic = $RelayShard(clusterId: conf.clusterId, shardId: shardId)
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
    T: type Waku, wakuConf: WakuConf, appCallbacks: AppCallbacks = nil
): Future[Result[Waku, string]] {.async.} =
  let rng = crypto.newRng()
  let brokerCtx = globalBrokerContext()

  logging.setupLog(wakuConf.logLevel, wakuConf.logFormat, wakuConf.logOutput).isOkOr:
    return err("could not set up logging in Waku.new: " & error)

  ?wakuConf.validate()
  wakuConf.logConf()

  let relay = newCircuitRelay(wakuConf.circuitRelayClient)

  let node = (await setupNode(wakuConf, rng, relay)).valueOr:
    error "Failed setting up node", error = $error
    return err("Failed setting up node: " & $error)

  let healthMonitor = NodeHealthMonitor.new(node, wakuConf.dnsAddrsNameServers)

  node.setupAppCallbacks(wakuConf, appCallbacks, healthMonitor).isOkOr:
    error "Failed setting up app callbacks", error = error
    return err("Failed setting up app callbacks: " & $error)

  var waku = Waku(
    stateInfo: WakuStateInfo.init(node, wakuConf),
    conf: wakuConf,
    rng: rng,
    key: wakuConf.nodeKey,
    node: node,
    healthMonitor: healthMonitor,
    appCallbacks: appCallbacks,
    brokerCtx: brokerCtx,
  )

  waku.node.setupSwitchServices(wakuConf, relay, rng)

  if wakuConf.discv5Conf.isSome():
    waku.discv5Discovery = Discv5PeerDiscovery.create(
      wakuConf.discv5Conf.get(), wakuConf.endpointConf.p2pListenAddress, rng
    )
    node.attachDiscovery(waku.discv5Discovery)

  if wakuConf.externalDiscoveryConf.isSome():
    let extConf = wakuConf.externalDiscoveryConf.get()
    waku.externalDiscovery = ExternalServiceDiscovery.create(
      wakuConf.clusterId, extConf.serviceLookupInterval, extConf.randomLookupInterval
    )
    if wakuConf.kademliaDiscoveryConf.isSome():
      waku.kadHost = KadHost.Undecided
    else:
      node.attachDiscovery(waku.externalDiscovery)
      waku.kadHost = KadHost.Plugin
  elif wakuConf.kademliaDiscoveryConf.isSome():
    waku.kadHost = KadHost.InProcess

  waku.provideNodeState()

  ## What a host must set up before `start` (a plugin, bootstrap peers). It is
  ## a pure function of this instance's config and captures nothing else, so
  ## unlike the node-state getters it stays registered across stop/start for
  ## the instance's lifetime: a host may query it while the node is stopped.
  discard GetDiscoveryRequirements.reprovideIt(waku.brokerCtx):
    let ext = wakuConf.externalDiscoveryConf
    ok(
      DiscoveryRequirements(
        isExternalServiceDiscoveryProvided: ext.isSome(),
        isPluginRequired: ext.isSome() and wakuConf.kademliaDiscoveryConf.isNone(),
        bootstrapNodes:
          if ext.isSome():
            ext.get().bootstrapNodes
          else:
            @[],
      )
    )

  ok(waku)

proc getRunningNetConfig(waku: Waku): Future[Result[NetConfig, string]] {.async.} =
  let conf = waku.conf
  let (tcpPort, websocketPort, quicPort) = getPorts(
    waku.node.switch.peerInfo.listenAddrs
  ).valueOr:
    return err("Could not retrieve ports: " & error)

  if tcpPort.isSome():
    conf.endpointConf.p2pTcpPort = tcpPort.get()

  if websocketPort.isSome() and conf.webSocketConf.isSome():
    conf.webSocketConf.get().port = websocketPort.get()

  if quicPort.isSome() and conf.quicConf.isSome():
    conf.quicConf.get().port = quicPort.get()

  # Rebuild NetConfig from the bound ports already read back into `conf`.
  let netConf = (
    await networkConfiguration(
      conf.clusterId, conf.endpointConf, conf.discv5Conf, conf.webSocketConf,
      conf.quicConf, conf.wakuFlags, conf.dnsAddrsNameServers,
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

  let record = enrConfiguration(waku.conf, netConf, seqNum + 1).valueOr:
    return err("ENR setup failed: " & error)

  if isClusterMismatched(record, waku.conf.clusterId):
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
    if waku.conf.dnsDiscoveryConf.isSome():
      let dnsDiscoveryConf = waku.conf.dnsDiscoveryConf.get()
      waku.dynamicBootstrapNodes = (
        await waku_dnsdisc.retrieveDynamicBootstrapNodes(
          dnsDiscoveryConf.enrTreeUrl, waku.conf.dnsAddrsNameServers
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
  ## Clear the GetPersistency provider and close the instance (joins any
  ## job worker threads). Idempotent; shared by `stop` and a failed `start`.
  GetPersistency.clearProvider(waku.brokerCtx)
  if not waku.persistency.isNil():
    waku.persistency.close()
    waku.persistency = nil

proc stop*(waku: Waku): Future[Result[void, string]] {.async: (raises: []).} =
  if not waku.node.started:
    debug "stop: attempting to stop node that isn't running"

  try:
    waku.healthMonitor.setOverallHealth(HealthStatus.SHUTTING_DOWN)

    waku.closePersistency()

    if not waku.metricsServer.isNil():
      await waku.metricsServer.close()
      waku.metricsServer = nil

    # discv5 (as attached IPeerDiscovery backend) is stopped by node.stop()

    if not waku.node.isNil() and not waku.node.wakuPeerExchange.isNil():
      await waku.node.wakuPeerExchange.stopCacheRefresh()

    if not waku.node.isNil():
      await waku.node.stopMixRln()
      await waku.node.stop()

    if not waku.dnsRetryLoopHandle.isNil():
      await waku.dnsRetryLoopHandle.cancelAndWait()

    if not waku.enrReconcileLoopHandle.isNil():
      await waku.enrReconcileLoopHandle.cancelAndWait()

    if not waku.healthMonitor.isNil():
      await waku.healthMonitor.stopHealthMonitor()

    ## Clear all providers registered in start() so a later start() can re-set them.
    RequestConnectionStatus.clearProvider(waku.brokerCtx)
    RequestProtocolHealth.clearProvider(waku.brokerCtx)
    RequestHealthReport.clearProvider(waku.brokerCtx)
    ## Node-state getters: provided again by the next start(). Cleared after
    ## node.stop() because discovery backends read them while stopping.
    ## GetDiscoveryRequirements stays (see new): it is config-only.
    waku.clearNodeState()
  except Exception:
    error "Waku stop failed", error = getCurrentExceptionMsg()
    return err("waku stop failed: " & getCurrentExceptionMsg())

  return ok()

proc runKademliaInProcess(
    waku: Waku
): Future[Result[void, string]] {.async: (raises: []).} =
  ## Settles an undecided kademlia host on in-process, before or after the
  ## node's switch has started.
  let node = waku.node
  let kadConf = waku.conf.kademliaDiscoveryConf.get()
  if node.started:
    (await node.mountKademliaOnStartedSwitch(kadConf)).isOkOr:
      return err(error)
  else:
    node.mountKademlia(kadConf).isOkOr:
      return err(error)

  let backend = ServicePeerDiscovery.create(node.wakuKademlia)
  node.attachDiscovery(backend)
  waku.kadHost = KadHost.InProcess
  if node.started:
    (await backend.startDiscovery()).isOkOr:
      return err(error)
    node.provideServicePeers()
  return ok()

proc start*(waku: Waku): Future[Result[void, string]] {.async: (raises: []).} =
  if waku.node.started:
    debug "start: waku node already started"
    return ok()

  info "Retrieve dynamic bootstrap nodes"
  let conf = waku.conf

  ## Create this node's Persistency instance and provide it under the node's
  ## BrokerContext first, so any later startup stage can restore persisted
  ## state through it. Inert until the first openJob. The defer below tears
  ## it down again on every one of start's error return paths.
  waku.persistency = Persistency.new(conf.localStoragePath).valueOr:
    error "Failed to initialize persistency instance", error = $error
    return err("Failed to initialize persistency instance: " & $error)
  discard GetPersistency.reprovideIt(waku.brokerCtx):
    ok(waku.persistency)

  var startSucceeded = false
  defer:
    if not startSucceeded:
      if waku.node.started:
        # Stop the node, so the next start does not return early as "already started".
        (await waku.stop()).isOkOr:
          error "Failed to stop after a failed start", error = error
      else:
        # The node did not start, but mix RLN, the DNS retry loop and the
        # persistency can run, and the node state is provided.
        await waku.node.stopMixRln()
        if not waku.dnsRetryLoopHandle.isNil():
          await waku.dnsRetryLoopHandle.cancelAndWait()
        waku.closePersistency()
        waku.clearNodeState()

  # Cleared by a previous stop(). Provided after the defer, so that every
  # failed start clears it again.
  waku.provideNodeState()

  if conf.dnsDiscoveryConf.isSome():
    let dnsDiscoveryConf = waku.conf.dnsDiscoveryConf.get()
    let dynamicBootstrapNodesRes =
      try:
        await waku_dnsdisc.retrieveDynamicBootstrapNodes(
          dnsDiscoveryConf.enrTreeUrl, waku.conf.dnsAddrsNameServers
        )
      except CatchableError as exc:
        Result[seq[RemotePeerInfo], string].err(
          "Retrieving dynamic bootstrap nodes failed: " & exc.msg
        )

    if dynamicBootstrapNodesRes.isErr():
      info "Retrieving dynamic bootstrap nodes failed, starting retry loop",
        error = dynamicBootstrapNodesRes.error
      waku.dnsRetryLoopHandle = waku.startDnsDiscoveryRetryLoop()
    else:
      waku.dynamicBootstrapNodes = dynamicBootstrapNodesRes.get()

  if not waku.node.wakuMixRln.isNil():
    try:
      (await waku.node.startMixRln()).isOkOr:
        return err(error)
    except CancelledError:
      return err("Mix RLN startup cancelled")

  if waku.kadHost == KadHost.Undecided and not waku.externalDiscovery.hasPlugin():
    info "No service discovery plugin registered, kademlia runs in-process"
    (await waku.runKademliaInProcess()).isOkOr:
      return err("failed to run kademlia in-process: " & error)

  (await startNode(waku.node, waku.conf, waku.dynamicBootstrapNodes)).isOkOr:
    return err("error while calling startNode: " & $error)

  let bound = getPorts(waku.node.switch.peerInfo.listenAddrs).valueOr:
    return err("failed to read bound ports from switch: " & $error)
  waku.node.ports.tcp = bound.tcpPort.get(Port(0)).uint16
  waku.node.ports.webSocket = bound.websocketPort.get(Port(0)).uint16
  waku.node.ports.quic = bound.quicPort.get(Port(0)).uint16

  ## Discv5
  if not waku.discv5Discovery.isNil():
    ## Normally already started by node.start() through the attached
    ## discovery backends; startDiscovery is idempotent and surfaces a
    ## start failure that the node start path only logged.
    (await waku.discv5Discovery.startDiscovery()).isOkOr:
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
      waku.conf.discv5Conf.get().udpPort = Port(discoveryInfo.boundPorts[0])

  ## Set the callback before the explicit refresh in updateWaku,
  ## so a commit in between reaches the ENR.
  waku.node.onCommittedAddresses = proc() {.gcsafe, raises: [].} =
    refreshEnrAddrs(waku.node, waku.key, waku.wakuDiscv5).isOkOr:
      error "failed to refresh ENR multiaddrs", error = $error
      return
    waku.logEnrReachability()

  ## External service discovery
  case waku.kadHost
  of KadHost.Undecided:
    ## A plugin that fails to start falls back to in-process kademlia.
    let pluginStart = await waku.externalDiscovery.startDiscovery()
    if pluginStart.isOk():
      waku.node.attachDiscovery(waku.externalDiscovery)
      waku.kadHost = KadHost.Plugin
      info "Kademlia runs on the service discovery plugin"
    else:
      warn "Service discovery plugin failed to start, kademlia runs in-process",
        error = pluginStart.error
      (await waku.runKademliaInProcess()).isOkOr:
        return err("failed to run kademlia in-process: " & error)
  of KadHost.Plugin:
    ## Required here: the plugin is registered at runtime, so a node can reach
    ## start with none installed -- and it would then run believing it has
    ## discovery while having none at all. Same idempotent re-call as discv5
    ## above, to turn the node start path's logged failure into a hard one.
    (await waku.externalDiscovery.startDiscovery()).isOkOr:
      return err("failed to start external service discovery: " & error)
  of KadHost.InProcess:
    if not waku.externalDiscovery.isNil() and waku.externalDiscovery.hasPlugin():
      info "Kademlia stays in-process for this node, the registered plugin is not used"
  of KadHost.None:
    discard

  ## Update waku data that is set dynamically on node start
  try:
    (await updateWaku(waku)).isOkOr:
      return err("Error in start: " & $error)
  except CatchableError:
    return err("Caught exception in start: " & getCurrentExceptionMsg())

  waku.node.subscriptionManager.subscribeConfiguredShards(
    waku.conf.clusterId, waku.conf.subscribeShards
  ).isOkOr:
    return err("failed to subscribe relay to configured shards: " & $error)

  waku.logEnrReachability()

  if not waku.wakuDiscv5.isNil():
    waku.enrReconcileLoopHandle = waku.enrReconcileLoop()

  ## Announce ourselves on the delivery network. After the shard subscriptions,
  ## not before: an advertisement is only useful if the shards it claims are
  ## the ones we are actually on.
  ## The node advertises again when its record changes: a new mix key, or a Mix
  ## membership that arrives or ends later.
  if waku.conf.wakuFlags.isServiceNode():
    let provided = GetSelfAdvert.provideIt(waku.node.advertCtx):
      return ok(
        deliveryAdvertPart(
          waku.conf, waku.node.getShardsGetter(waku.conf.subscribeShards)()
        )
      )
    let provider = provided.valueOr:
      return err("failed to provide the delivery advertisement: " & error)
    waku.node.keepAdvertProvider(provider)
  await waku.node.startRecordAdvertising()

  ## Health Monitor
  waku.healthMonitor.startHealthMonitor().isOkOr:
    return err("failed to start health monitor: " & $error)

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

  if conf.metricsServerConf.isSome():
    try:
      let (server, port) = (
        await waku_metrics.startMetricsServerAndLogging(conf.metricsServerConf.get())
      ).valueOr:
        return err("Starting monitoring and external interfaces failed: " & error)
      waku.metricsServer = server
      waku.node.ports.metrics = port.uint16
      waku.conf.metricsServerConf.get().httpPort = port
    except CatchableError:
      return err(
        "Caught exception starting monitoring and external interfaces failed: " &
          getCurrentExceptionMsg()
      )
  waku.healthMonitor.setOverallHealth(HealthStatus.READY)

  startSucceeded = true
  return ok()

{.pop.}
