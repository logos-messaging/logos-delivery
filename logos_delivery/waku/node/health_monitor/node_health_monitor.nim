{.push raises: [].}

import
  results,
  std/[sets, random, sequtils, json, strutils, tables],
  chronos,
  chronicles,
  libp2p/protocols/rendezvous,
  libp2p/protocols/pubsub,
  libp2p/protocols/pubsub/rpc/messages,
  libp2p_mix/pool,
  logos_delivery/api/types,
  logos_delivery/api/events/kernel_events,
  # EventConnectionStatusChange
  logos_delivery/waku/[
    waku_relay,
    waku_mix,
    api/events/health_events,
    api/events/peer_events,
    rln,
    rln/rln_plugin,
    node/waku_node,
    node/node_telemetry,
    node/peer_manager,
    node/waku_node/ping,
    node/health_monitor/online_monitor,
    node/health_monitor/health_status,
    node/health_monitor/health_report,
    node/health_monitor/connection_status,
    node/health_monitor/mix_readiness,
    node/health_monitor/protocol_health,
    node/health_monitor/event_loop_monitor,
    requests/health_requests,
  ]

## This module is aimed to check the state of the "self" Waku Node

# randomize initializes sdt/random's random number generator
# if not called, the outcome of randomization procedures will be the same in every run
random.randomize()

type ConnectionStatusAdjuster* = proc(
  status: ConnectionStatus, protocols: seq[ProtocolHealth]
): ConnectionStatus {.gcsafe, raises: [].}
  # Allows an upper layer to adjust the computed connection status based on additional criteria.

type SendBudgetProvider* = proc(): Opt[RateLimitBudget] {.gcsafe, raises: [].}
  ## The budget of the current epoch, none while nothing limits the sends.

type NodeHealthMonitor* = ref object
  nodeHealth: HealthStatus
  node: WakuNode
  onlineMonitor*: OnlineMonitor
  keepAliveFut: Future[void]
  healthLoopFut: Future[void]
  eventLoopMonitorFut: Future[void]
  healthUpdateEvent: AsyncEvent
  connection: ConnectionState ## as last reported
  onConnectionStatusChange*: ConnectionStatusChangeHandler
  cachedProtocols: seq[ProtocolHealth]
    ## state of each protocol to report.
    ## calculated on last event that can change any protocol's state so fetching a report is fast.
  strength: Table[WakuProtocol, int]
    ## latest known connectivity strength (e.g. connected peer count) metric for each protocol.
    ## if it doesn't make sense for the protocol in question, this is set to zero.
  relayPeersOnAllShards: bool
    ## each subscribed shard has a connected relay peer, in its mesh or not.
  relayObserver: PubSubObserver
  peerEventListener: WakuPeerEventListener
  shardHealthListener: EventShardTopicHealthChangeListener
  mixMembershipListener: MixMembershipChangedEventListener
  rateLimitListener: RateLimitStatusChangedEventListener
  eventLoopLagExceeded: bool
    ## set to true when the chronos event loop lag exceeds the severe threshold,
    ## causing the node health to be reported as EVENT_LOOP_LAGGING until lag recovers.
  adjustConnectionStatus*: ConnectionStatusAdjuster
    ## lets an upper layer tighten the computed status; set before start
  sendBudget*: SendBudgetProvider
    ## the upper layer's budget for sends, nil without one; set before start

const Offline = ConnectionState(
  status: ConnectionStatus.Disconnected,
  send: SendAvailability(reason: Opt.some(UnavailableReason.NoPeers)),
  receive: ReceiveAvailability(reason: Opt.some(UnavailableReason.NoPeers)),
)

proc publishProtocolHealth(hm: NodeHealthMonitor, protocols: seq[ProtocolHealth]) =
  ## Stores the records of one pass. Emits `EventProtocolHealthChange` for
  ## each protocol whose status changed. A change of the description alone
  ## emits no event.
  let previous = hm.cachedProtocols
  hm.cachedProtocols = protocols
  for current in protocols:
    if previous.anyIt(it.protocol == current.protocol and it.health == current.health):
      continue
    EventProtocolHealthChange.emit(hm.node.brokerCtx, current)

func reportedProtocolHealth*(
    hm: NodeHealthMonitor, protocol: WakuProtocol
): ProtocolHealth =
  ## The record the last pass stored for `protocol`. Before the first pass
  ## the status is `NOT_MOUNTED`.
  for p in hm.cachedProtocols:
    if p.protocol == $protocol:
      return p
  return ProtocolHealth.init(protocol)

func getHealth*(report: HealthReport, kind: WakuProtocol): ProtocolHealth =
  for h in report.protocolsHealth:
    if h.protocol == $kind:
      return h
  # Shouldn't happen, but if it does, then assume protocol is not mounted
  return ProtocolHealth.init(kind)

proc countCapablePeers(hm: NodeHealthMonitor, codec: string): int =
  if isNil(hm.node.peerManager):
    return 0

  return hm.node.peerManager.getCapablePeersCount(codec)

proc countSelectablePeers(hm: NodeHealthMonitor, codec: string): int =
  if isNil(hm.node.peerManager):
    return 0

  return hm.node.peerManager.getSelectablePeersCount(codec)

proc getRelayHealth(hm: NodeHealthMonitor): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.RelayProtocol)

  hm.relayPeersOnAllShards = false
  if isNil(hm.node.wakuRelay):
    hm.strength[WakuProtocol.RelayProtocol] = 0
    return p.notMounted()

  let relayPeers = hm.node.wakuRelay.getConnectedPubSubPeers(pubsubTopic = "").valueOr:
    hm.strength[WakuProtocol.RelayProtocol] = 0
    return p.notMounted()

  hm.strength[WakuProtocol.RelayProtocol] = hm.node.wakuRelay.getMinMeshSize()
  hm.relayPeersOnAllShards = hm.node.wakuRelay.hasPeersOnAllShards()
  if relayPeers.len == 0:
    return p.notReady("No connected peers")

  return p.ready()

proc getRlnRelayHealth(hm: NodeHealthMonitor): Future[ProtocolHealth] {.async.} =
  var p = ProtocolHealth.init(WakuProtocol.RlnRelayProtocol)
  let plugin = hm.node.rlnPlugin.valueOr:
    return p.notMounted()
  if not plugin.status.isNil():
    let status = plugin.status()
    case status.state
    of RateLimitState.Ready:
      return p.ready()
    of RateLimitState.Pending:
      return p.synchronizing()
    of RateLimitState.ActionRequired, RateLimitState.Failed:
      return p.notReady(
        if status.detail.len > 0:
          status.detail
        else:
          $status.state
      )
  if plugin.isReady.isNil():
    return p.notReady("The mounted RLN backend does not report its readiness")

  const FutIsReadyTimout = 5.seconds

  let isReadyStateFut = plugin.isReady()
  if not await isReadyStateFut.withTimeout(FutIsReadyTimout):
    return p.notReady("Ready state check timed out")

  try:
    if not isReadyStateFut.completed():
      return p.notReady("Ready state check timed out")
    elif isReadyStateFut.read():
      return p.ready()

    return p.synchronizing()
  except:
    error "exception reading state: " & getCurrentExceptionMsg()
    return p.notReady("State cannot be determined")

proc getLightpushHealth(
    hm: NodeHealthMonitor, relayHealth: HealthStatus
): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.LightpushProtocol)

  if isNil(hm.node.wakuLightPush):
    hm.strength[WakuProtocol.LightpushProtocol] = 0
    return p.notMounted()

  let peerCount = countCapablePeers(hm, WakuLightPushCodec)
  hm.strength[WakuProtocol.LightpushProtocol] = peerCount

  if relayHealth == HealthStatus.READY:
    return p.ready()

  return p.notReady("Node has no relay peers to fullfill push requests")

proc getLegacyLightpushHealth(
    hm: NodeHealthMonitor, relayHealth: HealthStatus
): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.LegacyLightpushProtocol)

  if isNil(hm.node.wakuLegacyLightPush):
    hm.strength[WakuProtocol.LegacyLightpushProtocol] = 0
    return p.notMounted()

  let peerCount = countCapablePeers(hm, WakuLegacyLightPushCodec)
  hm.strength[WakuProtocol.LegacyLightpushProtocol] = peerCount

  if relayHealth == HealthStatus.READY:
    return p.ready()

  return p.notReady("Node has no relay peers to fullfill push requests")

proc getFilterHealth(hm: NodeHealthMonitor, relayHealth: HealthStatus): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.FilterProtocol)

  if isNil(hm.node.wakuFilter):
    hm.strength[WakuProtocol.FilterProtocol] = 0
    return p.notMounted()

  let peerCount = countCapablePeers(hm, WakuFilterSubscribeCodec)
  hm.strength[WakuProtocol.FilterProtocol] = peerCount

  if relayHealth == HealthStatus.READY:
    return p.ready()

  return p.notReady("Relay is not ready, filter will not be able to sort out messages")

proc getStoreHealth(hm: NodeHealthMonitor): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.StoreProtocol)

  if isNil(hm.node.wakuStore):
    hm.strength[WakuProtocol.StoreProtocol] = 0
    return p.notMounted()

  let peerCount = countCapablePeers(hm, WakuStoreCodec)
  hm.strength[WakuProtocol.StoreProtocol] = peerCount
  return p.ready()

proc getLightpushClientHealth(hm: NodeHealthMonitor): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.LightpushClientProtocol)

  if isNil(hm.node.wakuLightpushClient):
    hm.strength[WakuProtocol.LightpushClientProtocol] = 0
    return p.notMounted()

  let peerCount = countCapablePeers(hm, WakuLightPushCodec)
  hm.strength[WakuProtocol.LightpushClientProtocol] = peerCount

  if peerCount > 0:
    return p.ready()
  return p.notReady("No Lightpush service peer available yet")

proc getLegacyLightpushClientHealth(hm: NodeHealthMonitor): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.LegacyLightpushClientProtocol)

  if isNil(hm.node.wakuLegacyLightpushClient):
    hm.strength[WakuProtocol.LegacyLightpushClientProtocol] = 0
    return p.notMounted()

  let peerCount = countCapablePeers(hm, WakuLegacyLightPushCodec)
  hm.strength[WakuProtocol.LegacyLightpushClientProtocol] = peerCount

  if peerCount > 0:
    return p.ready()
  return p.notReady("No Lightpush service peer available yet")

proc getFilterClientHealth(hm: NodeHealthMonitor): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.FilterClientProtocol)

  if isNil(hm.node.wakuFilterClient):
    hm.strength[WakuProtocol.FilterClientProtocol] = 0
    return p.notMounted()

  if isNil(hm.node.wakuRelay):
    let edgeRes = RequestEdgeFilterPeerCount.request(hm.node.brokerCtx)
    if edgeRes.isOk():
      let peerCount = edgeRes.get().peerCount
      if peerCount > 0:
        hm.strength[WakuProtocol.FilterClientProtocol] = peerCount
        return p.ready()
    else:
      debug "Failed to request edge filter peer count", error = edgeRes.error
      return p.notReady("Failed to request edge filter peer count: " & edgeRes.error)

  let peerCount = countCapablePeers(hm, WakuFilterSubscribeCodec)
  hm.strength[WakuProtocol.FilterClientProtocol] = peerCount

  if peerCount > 0:
    return p.ready()
  return p.notReady("No Filter service peer available yet")

proc getStoreClientHealth(hm: NodeHealthMonitor): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.StoreClientProtocol)

  if isNil(hm.node.wakuStoreClient):
    hm.strength[WakuProtocol.StoreClientProtocol] = 0
    return p.notMounted()

  let peerCount = countSelectablePeers(hm, WakuStoreCodec)
  hm.strength[WakuProtocol.StoreClientProtocol] = peerCount

  if peerCount > 0 or not isNil(hm.node.wakuStore):
    return p.ready()

  return p.notReady(
    "No Store service peer available yet, neither Store service set up for the node"
  )

proc getPeerExchangeHealth(hm: NodeHealthMonitor): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.PeerExchangeProtocol)

  if isNil(hm.node.wakuPeerExchange):
    hm.strength[WakuProtocol.PeerExchangeProtocol] = 0
    return p.notMounted()

  let peerCount = countCapablePeers(hm, WakuPeerExchangeCodec)
  hm.strength[WakuProtocol.PeerExchangeProtocol] = peerCount

  return p.ready()

proc getRendezvousHealth(hm: NodeHealthMonitor): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.RendezvousProtocol)

  if isNil(hm.node.wakuRendezvous):
    hm.strength[WakuProtocol.RendezvousProtocol] = 0
    return p.notMounted()

  let peerCount = countCapablePeers(hm, RendezVousCodec)
  hm.strength[WakuProtocol.RendezvousProtocol] = peerCount
  if peerCount == 0:
    return p.notReady("No Rendezvous peers are available yet")

  return p.ready()

proc hasMixExit(hm: NodeHealthMonitor): bool =
  ## Mirrors `selectMixLightpushPeer`, minus its per-message shard filter.
  ## Returns true if one node in the mix pool is capable of serving lightpush to exit through.
  let pool = hm.node.wakuMix.nodePool
  let slotted = hm.node.peerManager.serviceSlots.getOrDefault(WakuLightPushCodec)
  if not slotted.isNil() and pool.get(slotted.peerId).isSome():
    return true
  let peerStore = hm.node.switch.peerStore
  return pool.peerIds().anyIt(
      peerStore[ProtoBook][it].contains(WakuLightPushCodec) and pool.get(it).isSome()
    )

proc getMixHealth(hm: NodeHealthMonitor): ProtocolHealth =
  var p = ProtocolHealth.init(WakuProtocol.MixProtocol)
  hm.strength[WakuProtocol.MixProtocol] = hm.node.getMixNodePoolSize()

  let unusable = hm.node.mixUnusable()
  if unusable == MixUnusable.NotMounted:
    return p.notMounted()
  if unusable != MixUnusable.None:
    return p.notReady(unusable.reason())

  if not hm.hasMixExit():
    return p.notReady("No mix pool member serves lightpush to exit through")

  return p.ready()

proc getSyncProtocolHealthInfo*(
    hm: NodeHealthMonitor, protocol: WakuProtocol
): ProtocolHealth =
  ## Get ProtocolHealth for a given protocol that can provide it synchronously
  ##
  case protocol
  of WakuProtocol.RelayProtocol:
    return hm.getRelayHealth()
  of WakuProtocol.StoreProtocol:
    return hm.getStoreHealth()
  of WakuProtocol.FilterProtocol:
    return hm.getFilterHealth(hm.getRelayHealth().health)
  of WakuProtocol.LightpushProtocol:
    return hm.getLightpushHealth(hm.getRelayHealth().health)
  of WakuProtocol.LegacyLightpushProtocol:
    return hm.getLegacyLightpushHealth(hm.getRelayHealth().health)
  of WakuProtocol.PeerExchangeProtocol:
    return hm.getPeerExchangeHealth()
  of WakuProtocol.RendezvousProtocol:
    return hm.getRendezvousHealth()
  of WakuProtocol.MixProtocol:
    return hm.getMixHealth()
  of WakuProtocol.StoreClientProtocol:
    return hm.getStoreClientHealth()
  of WakuProtocol.FilterClientProtocol:
    return hm.getFilterClientHealth()
  of WakuProtocol.LightpushClientProtocol:
    return hm.getLightpushClientHealth()
  of WakuProtocol.LegacyLightpushClientProtocol:
    return hm.getLegacyLightpushClientHealth()
  of WakuProtocol.RlnRelayProtocol:
    # Could waitFor here but we don't want to block the main thread.
    # Could also return a cached value from a previous check.
    var p = ProtocolHealth.init(protocol)
    return p.notReady("RLN Relay health check is async")

proc getProtocolHealthInfo*(
    hm: NodeHealthMonitor, protocol: WakuProtocol
): Future[ProtocolHealth] {.async.} =
  ## Get ProtocolHealth for a given protocol
  ##
  case protocol
  of WakuProtocol.RlnRelayProtocol:
    return await hm.getRlnRelayHealth()
  else:
    return hm.getSyncProtocolHealthInfo(protocol)

proc getSyncAllProtocolHealthInfo(hm: NodeHealthMonitor): seq[ProtocolHealth] =
  ## Get ProtocolHealth for the subset of protocols that can provide it synchronously
  ##
  var protocols: seq[ProtocolHealth] = @[]
  let relayHealth = hm.getRelayHealth()
  protocols.add(relayHealth)

  protocols.add(hm.getLightpushHealth(relayHealth.health))
  protocols.add(hm.getLegacyLightpushHealth(relayHealth.health))
  protocols.add(hm.getFilterHealth(relayHealth.health))
  protocols.add(hm.getStoreHealth())
  protocols.add(hm.getPeerExchangeHealth())
  protocols.add(hm.getRendezvousHealth())
  protocols.add(hm.getMixHealth())

  protocols.add(hm.getLightpushClientHealth())
  protocols.add(hm.getLegacyLightpushClientHealth())
  protocols.add(hm.getStoreClientHealth())
  protocols.add(hm.getFilterClientHealth())
  return protocols

proc getAllProtocolHealthInfo(
    hm: NodeHealthMonitor
): Future[seq[ProtocolHealth]] {.async.} =
  ## Get ProtocolHealth for all protocols
  ##
  var protocols = hm.getSyncAllProtocolHealthInfo()

  let rlnHealth = await hm.getRlnRelayHealth()
  protocols.add(rlnHealth)

  return protocols

proc calculateConnectionState*(
    protocols: seq[ProtocolHealth],
    strength: Table[WakuProtocol, int], ## latest connectivity strength (e.g. peer count) for a protocol
    dLowOpt: Opt[int], ## minimum relay peers for Connected status if in Core (Relay) mode
    relayPeersOnAllShards = false, ## each subscribed shard has a peer, in its mesh or not
): ConnectionStatus =
  var
    relayCount = 0
    relayReady = false
    lightpushCount = 0
    filterCount = 0

  for p in protocols:
    let kind =
      try:
        parseEnum[WakuProtocol](p.protocol)
      except ValueError:
        continue

    if p.health != HealthStatus.READY:
      continue

    let strength = strength.getOrDefault(kind, 0)

    if kind in RelayProtocols:
      relayReady = true
      relayCount = max(relayCount, strength)
    elif kind in LightpushClientProtocols:
      lightpushCount = max(lightpushCount, strength)
    elif kind in FilterClientProtocols:
      filterCount = max(filterCount, strength)

  debug "calculateConnectionState",
    relayCount, relayPeersOnAllShards, lightpushCount, filterCount

  # Relay connectivity should be a sufficient check in Core mode.
  # "Store peers" are relay peers because incoming messages in
  # the relay are input to the store server.
  # But if Store server (or client, even) is not mounted as well, this logic assumes
  # the user knows what they're doing.

  if dLowOpt.isSome():
    if relayCount >= dLowOpt.get():
      return ConnectionStatus.Connected
    # With no mesh peer, a peer on each shard still gossips its messages to this
    # node and takes its flood published messages.
    if relayCount > 0 or (relayReady and relayPeersOnAllShards):
      return ConnectionStatus.PartiallyConnected
    # A Core node receives only through Relay, so its edge peers don't count.
    return ConnectionStatus.Disconnected

  # Relay is not mounted, so check Edge connectivity.

  let canSend = lightpushCount > 0
  let canReceive = filterCount > 0

  let meetsMinimum = canSend and canReceive

  if not meetsMinimum:
    return ConnectionStatus.Disconnected

  let isEdgeRobust =
    (lightpushCount >= HealthyThreshold) and (filterCount >= HealthyThreshold)

  if isEdgeRobust:
    return ConnectionStatus.Connected

  return ConnectionStatus.PartiallyConnected

proc calculateConnectionState*(hm: NodeHealthMonitor): ConnectionStatus =
  let dLow =
    if isNil(hm.node.wakuRelay):
      Opt.none(int)
    else:
      Opt.some(hm.node.wakuRelay.parameters.dLow)
  let status = calculateConnectionState(
    hm.cachedProtocols, hm.strength, dLow, hm.relayPeersOnAllShards
  )
  if hm.adjustConnectionStatus.isNil():
    return status
  return hm.adjustConnectionStatus(status, hm.cachedProtocols)

func reaches(hm: NodeHealthMonitor, services: set[WakuProtocol]): bool =
  ## True when a mounted client of `services` has a peer.
  for service in services:
    if hm.strength.getOrDefault(service, 0) > 0 and
        hm.cachedProtocols.anyIt(
          it.protocol == $service and it.health == HealthStatus.READY
        ):
      return true
  return false

proc hasLightpushServiceNode(hm: NodeHealthMonitor): bool =
  ## True when a service node is configured for lightpush. The node connects to
  ## it only at the first send, so it isn't among the connected peers before.
  return
    not hm.node.wakuLightpushClient.isNil() and not hm.node.peerManager.isNil() and
    hm.node.peerManager.slotPeer(WakuLightPushCodec).isSome()

func unavailableReason(state: RateLimitState): Opt[UnavailableReason] =
  case state
  of RateLimitState.Ready:
    Opt.none(UnavailableReason)
  of RateLimitState.Pending:
    Opt.some(UnavailableReason.RateLimitPending)
  of RateLimitState.ActionRequired:
    Opt.some(UnavailableReason.RateLimitActionRequired)
  of RateLimitState.Failed:
    Opt.some(UnavailableReason.RateLimitFailed)

proc calculateConnection(hm: NodeHealthMonitor): ConnectionState =
  ## The connection status, with what the rate-limit backend and the budget
  ## leave of it for sends and receives. A missing peer hides the other
  ## reasons, because nothing can be sent without one.
  let status = hm.calculateConnectionState()
  let online = status != ConnectionStatus.Disconnected
  let isEdge = hm.node.wakuRelay.isNil()
  # The status is `Disconnected` for an edge node that has only one of the two.
  # An adjusted status speaks for the sends alone.
  let canSend =
    online or (
      isEdge and hm.adjustConnectionStatus.isNil() and
      (hm.reaches(LightpushClientProtocols) or hm.hasLightpushServiceNode())
    )
  let canReceive = online or (isEdge and hm.reaches(FilterClientProtocols))
  let rateLimit = hm.node.rlnPlugin.rateLimitStatus()

  var connection = ConnectionState(status: status)
  if not hm.sendBudget.isNil():
    connection.send.budget = hm.sendBudget()
  if not canSend:
    connection.send.reason = Opt.some(UnavailableReason.NoPeers)
  elif rateLimit.state != RateLimitState.Ready:
    connection.send.reason = rateLimit.state.unavailableReason()
    connection.send.detail = rateLimit.detail
  elif connection.send.budget.isSome() and connection.send.budget.get().remaining == 0:
    connection.send.reason = Opt.some(UnavailableReason.RateLimitExhausted)

  if not canReceive:
    connection.receive.reason = Opt.some(UnavailableReason.NoPeers)
  elif rateLimit.state == RateLimitState.Failed:
    connection.receive.reason = Opt.some(UnavailableReason.RateLimitFailed)
    connection.receive.detail = rateLimit.detail
  return connection

proc notifyRateLimitChange*(hm: NodeHealthMonitor) =
  ## Tells the monitor that what `sendBudget` gives ran out or came back.
  if not hm.healthUpdateEvent.isNil():
    hm.healthUpdateEvent.fire()

proc getNodeHealthReport*(hm: NodeHealthMonitor): Future[HealthReport] {.async.} =
  ## Get a HealthReport that includes all protocols
  ##
  var report: HealthReport

  if hm.nodeHealth == HealthStatus.INITIALIZING or
      hm.nodeHealth == HealthStatus.SHUTTING_DOWN:
    report.nodeHealth = hm.nodeHealth
    report.connectionStatus = ConnectionStatus.Disconnected
    return report

  if hm.cachedProtocols.len == 0:
    hm.publishProtocolHealth(await hm.getAllProtocolHealthInfo())
    hm.connection = hm.calculateConnection()

  report.nodeHealth =
    if hm.eventLoopLagExceeded: HealthStatus.EVENT_LOOP_LAGGING else: HealthStatus.READY
  report.connectionStatus = hm.connection.status
  report.protocolsHealth = hm.cachedProtocols
  return report

proc getSyncNodeHealthReport*(hm: NodeHealthMonitor): HealthReport =
  ## Get a HealthReport that includes the subset of protocols that inform health synchronously
  ##
  var report: HealthReport

  if hm.nodeHealth == HealthStatus.INITIALIZING or
      hm.nodeHealth == HealthStatus.SHUTTING_DOWN:
    report.nodeHealth = hm.nodeHealth
    report.connectionStatus = ConnectionStatus.Disconnected
    return report

  if hm.cachedProtocols.len == 0:
    hm.publishProtocolHealth(hm.getSyncAllProtocolHealthInfo())
    hm.connection = hm.calculateConnection()

  report.nodeHealth =
    if hm.eventLoopLagExceeded: HealthStatus.EVENT_LOOP_LAGGING else: HealthStatus.READY
  report.connectionStatus = hm.connection.status
  report.protocolsHealth = hm.cachedProtocols
  return report

proc getConnection*(hm: NodeHealthMonitor): ConnectionState =
  ## The state `EventConnectionStatusChange` last reported, with the budget of now.
  discard hm.getSyncNodeHealthReport()
  if hm.nodeHealth in {HealthStatus.INITIALIZING, HealthStatus.SHUTTING_DOWN}:
    return Offline
  var connection = hm.connection
  if not hm.sendBudget.isNil():
    connection.send.budget = hm.sendBudget()
  return connection

proc onRelayMsg(
    hm: NodeHealthMonitor, peer: PubSubPeer, msg: var RPCMsg
) {.gcsafe, raises: [].} =
  ## Inspect Relay events for health-update relevance in Core (Relay) mode.
  ##
  ## For Core (Relay) mode, the connectivity health state is mostly determined
  ## by the relay protocol state (it is the dominant factor), and we know
  ## that a peer Relay can only affect this Relay's health if there is a
  ## subscription change or a mesh (GRAFT/PRUNE) change.
  ##

  if msg.subscriptions.len == 0:
    if msg.control.isNone():
      return
    let ctrl = msg.control.get()
    if ctrl.graft.len == 0 and ctrl.prune.len == 0:
      return

  hm.healthUpdateEvent.fire()

proc waitForHealthUpdate(hm: NodeHealthMonitor) {.async.} =
  ## Also returns when a mesh peer that could still refuse a GRAFT starts to
  ## count: a peer that accepts a GRAFT sends nothing back, so no event marks it.
  let next =
    if isNil(hm.node.wakuRelay):
      Opt.none(Moment)
    else:
      hm.node.wakuRelay.nextGraftConfirmation()
  if next.isNone():
    await hm.healthUpdateEvent.wait()
    return
  discard await hm.healthUpdateEvent.wait().withTimeout(
    next.get() - Moment.now() + 10.milliseconds
  )

proc healthLoop(hm: NodeHealthMonitor) {.async.} =
  ## Re-evaluate the global health state of the node when notified of a potential change,
  ## and call back the application if an actual change from the last notified state happened.
  info "Health monitor loop start"
  while true:
    try:
      await hm.waitForHealthUpdate()
      hm.healthUpdateEvent.clear()

      hm.publishProtocolHealth(await hm.getAllProtocolHealthInfo())

      # A `MixPubKeyBook` change wakes this loop, so the gauge follows the pool
      # as it fills, with no traffic. The loop publishes it, so a health read, as
      # from the REST endpoint, has no side effect.
      if not isNil(hm.node.wakuMix):
        hm.node.wakuMix.updatePoolSize(
          hm.strength.getOrDefault(WakuProtocol.MixProtocol, 0)
        )

      let previous = hm.connection
      hm.connection = hm.calculateConnection()

      if not hm.connection.sameAvailability(previous):
        debug "connection change",
          oldstatus = previous.status,
          newstatus = hm.connection.status,
          send = hm.connection.send.reason,
          receive = hm.connection.receive.reason

        EventConnectionStatusChange.emit(
          hm.node.brokerCtx, hm.connection.status, hm.connection.send,
          hm.connection.receive,
        )

      if hm.connection.status != previous.status and
          not hm.onConnectionStatusChange.isNil():
        await hm.onConnectionStatusChange(hm.connection.status)
    except CancelledError:
      break
    except Exception as e:
      error "HealthMonitor: error in update loop", error = e.msg

    # safety cooldown to protect from edge cases
    await sleepAsync(100.milliseconds)

  info "Health monitor loop end"

proc selectRandomPeersForKeepalive(
    node: WakuNode, outPeers: seq[PeerId], numRandomPeers: int
): Future[seq[PeerId]] {.async.} =
  ## Select peers for random keepalive, prioritizing mesh peers

  if isNil(node.wakuRelay):
    return selectRandomPeers(outPeers, numRandomPeers)

  let meshPeers = node.wakuRelay.getPeersInMesh().valueOr:
    debug "Failed getting peers in mesh for ping", error = error
    # Fallback to random selection from all outgoing peers
    return selectRandomPeers(outPeers, numRandomPeers)

  trace "Mesh peers for keepalive", meshPeers = meshPeers

  # Get non-mesh peers and shuffle them
  var nonMeshPeers = outPeers.filterIt(it notin meshPeers)
  shuffle(nonMeshPeers)

  # Combine mesh peers + random non-mesh peers up to numRandomPeers total
  let numNonMeshPeers = max(0, numRandomPeers - len(meshPeers))
  let selectedNonMeshPeers = nonMeshPeers[0 ..< min(len(nonMeshPeers), numNonMeshPeers)]

  let selectedPeers = meshPeers & selectedNonMeshPeers
  trace "Selected peers for keepalive", selected = selectedPeers
  return selectedPeers

proc keepAliveLoop(
    node: WakuNode,
    randomPeersKeepalive: chronos.Duration,
    allPeersKeepAlive: chronos.Duration,
    numRandomPeers = 10,
) {.async.} =
  # Calculate how many random peer cycles before pinging all peers
  let randomToAllRatio =
    int(allPeersKeepAlive.seconds() / randomPeersKeepalive.seconds())
  var countdownToPingAll = max(0, randomToAllRatio - 1)

  # Sleep detection configuration
  let sleepDetectionInterval = 3 * randomPeersKeepalive

  # Failure tracking
  var consecutiveIterationFailures = 0
  const maxAllowedConsecutiveFailures = 2

  var lastTimeExecuted = Moment.now()

  while true:
    trace "Running keepalive loop"
    await sleepAsync(randomPeersKeepalive)

    if not node.started:
      continue

    let currentTime = Moment.now()

    # Check for sleep detection
    if currentTime - lastTimeExecuted > sleepDetectionInterval:
      warn "Keep alive hasn't been executed recently. Killing all connections"
      await node.peerManager.disconnectAllPeers()
      lastTimeExecuted = currentTime
      consecutiveIterationFailures = 0
      continue

    # Check for consecutive failures
    if consecutiveIterationFailures > maxAllowedConsecutiveFailures:
      warn "Too many consecutive ping failures, node likely disconnected. Killing all connections",
        consecutiveIterationFailures, maxAllowedConsecutiveFailures
      await node.peerManager.disconnectAllPeers()
      consecutiveIterationFailures = 0
      lastTimeExecuted = currentTime
      continue

    # Determine which peers to ping
    let outPeers = node.peerManager.connectedPeers()[1]
    let peersToPing =
      if countdownToPingAll > 0:
        await selectRandomPeersForKeepalive(node, outPeers, numRandomPeers)
      else:
        outPeers

    let numPeersToPing = len(peersToPing)

    if countdownToPingAll > 0:
      trace "Pinging random peers",
        count = numPeersToPing, countdownToPingAll = countdownToPingAll
      countdownToPingAll.dec()
    else:
      trace "Pinging all peers", count = numPeersToPing
      countdownToPingAll = max(0, randomToAllRatio - 1)

    # Execute keepalive pings
    let successfulPings = await parallelPings(node, peersToPing)

    if successfulPings != numPeersToPing:
      logos_delivery_node_errors.inc(
        amount = numPeersToPing - successfulPings, labelValues = ["keep_alive_failure"]
      )

    trace "Keepalive results",
      attemptedPings = numPeersToPing, successfulPings = successfulPings

    # Update failure tracking
    if numPeersToPing > 0 and successfulPings == 0:
      consecutiveIterationFailures.inc()
      debug "All pings failed", consecutiveFailures = consecutiveIterationFailures
    else:
      consecutiveIterationFailures = 0

    lastTimeExecuted = currentTime

# 2 minutes default - 20% of the default chronosstream timeout duration
proc startKeepalive*(
    hm: NodeHealthMonitor,
    randomPeersKeepalive = 10.seconds,
    allPeersKeepalive = 2.minutes,
): Result[void, string] =
  # Validate input parameters
  if randomPeersKeepalive.isZero() or allPeersKeepAlive.isZero():
    error "startKeepalive: allPeersKeepAlive and randomPeersKeepalive must be greater than 0",
      randomPeersKeepalive = $randomPeersKeepalive,
      allPeersKeepAlive = $allPeersKeepAlive
    return err(
      "startKeepalive: allPeersKeepAlive and randomPeersKeepalive must be greater than 0"
    )

  if allPeersKeepAlive < randomPeersKeepalive:
    error "startKeepalive: allPeersKeepAlive can't be less than randomPeersKeepalive",
      allPeersKeepAlive = $allPeersKeepAlive,
      randomPeersKeepalive = $randomPeersKeepalive
    return
      err("startKeepalive: allPeersKeepAlive can't be less than randomPeersKeepalive")

  info "starting keepalive",
    randomPeersKeepalive = randomPeersKeepalive, allPeersKeepalive = allPeersKeepalive

  hm.keepAliveFut = hm.node.keepAliveLoop(randomPeersKeepalive, allPeersKeepalive)
  return ok()

proc setOverallHealth*(hm: NodeHealthMonitor, health: HealthStatus) =
  hm.nodeHealth = health

proc onMixPoolChange(hm: NodeHealthMonitor) =
  if hm.node.wakuMix.isNil() or hm.healthUpdateEvent.isNil():
    return
  hm.healthUpdateEvent.fire()

proc startHealthMonitor*(hm: NodeHealthMonitor): Result[void, string] =
  hm.onlineMonitor.startOnlineMonitor()

  if isNil(hm.node.peerManager):
    return err("startHealthMonitor: no node peerManager to monitor")

  if not isNil(hm.node.wakuRelay):
    hm.relayObserver = PubSubObserver(
      # onRecv runs when other peers graft or prune this node
      onRecv: proc(peer: PubSubPeer, msgs: var RPCMsg) {.gcsafe, raises: [].} =
        hm.onRelayMsg(peer, msgs),
      # onSend runs when this node grafts or prunes other peers
      onSend: proc(peer: PubSubPeer, msgs: var RPCMsg) {.gcsafe, raises: [].} =
        hm.onRelayMsg(peer, msgs),
    )
    hm.node.wakuRelay.addObserver(hm.relayObserver)

  hm.peerEventListener = WakuPeerEvent.listen(
    hm.node.brokerCtx,
    proc(evt: WakuPeerEvent): Future[void] {.async: (raises: []), gcsafe.} =
      ## Recompute health on any peer changing anything (join, leave, identify, metadata update)
      hm.healthUpdateEvent.fire(),
  ).valueOr:
    return err("Failed to subscribe to peer events: " & error)

  hm.shardHealthListener = EventShardTopicHealthChange.listen(
    hm.node.brokerCtx,
    proc(
        evt: EventShardTopicHealthChange
    ): Future[void] {.async: (raises: []), gcsafe.} =
      hm.healthUpdateEvent.fire(),
  ).valueOr:
    return err("Failed to subscribe to shard health events: " & error)

  hm.mixMembershipListener = MixMembershipChangedEvent.listen(
    hm.node.brokerCtx,
    proc(evt: MixMembershipChangedEvent): Future[void] {.async: (raises: []), gcsafe.} =
      hm.healthUpdateEvent.fire(),
  ).valueOr:
    return err("Failed to subscribe to Mix membership events: " & error)

  hm.rateLimitListener = RateLimitStatusChangedEvent.listen(
    hm.node.brokerCtx,
    proc(
        evt: RateLimitStatusChangedEvent
    ): Future[void] {.async: (raises: []), gcsafe.} =
      hm.healthUpdateEvent.fire(),
  ).valueOr:
    return err("Failed to subscribe to rate-limit status events: " & error)

  hm.healthUpdateEvent = newAsyncEvent()
  hm.healthUpdateEvent.fire()

  hm.healthLoopFut = hm.healthLoop()
  hm.eventLoopMonitorFut = eventLoopMonitorLoop(
    proc(lagTooHigh: bool) {.gcsafe, raises: [].} =
      hm.eventLoopLagExceeded = lagTooHigh
      hm.healthUpdateEvent.fire()
  )

  hm.startKeepalive().isOkOr:
    return err("startHealthMonitor: failed starting keep alive: " & error)

  return ok()

proc stopHealthMonitor*(hm: NodeHealthMonitor) {.async.} =
  if not isNil(hm.onlineMonitor):
    await hm.onlineMonitor.stopOnlineMonitor()

  if not isNil(hm.keepAliveFut):
    await hm.keepAliveFut.cancelAndWait()

  if not isNil(hm.healthLoopFut):
    await hm.healthLoopFut.cancelAndWait()

  if not isNil(hm.eventLoopMonitorFut):
    await hm.eventLoopMonitorFut.cancelAndWait()

  await WakuPeerEvent.dropListener(hm.node.brokerCtx, hm.peerEventListener)
  await EventShardTopicHealthChange.dropListener(
    hm.node.brokerCtx, hm.shardHealthListener
  )
  await MixMembershipChangedEvent.dropListener(
    hm.node.brokerCtx, hm.mixMembershipListener
  )
  await RateLimitStatusChangedEvent.dropListener(
    hm.node.brokerCtx, hm.rateLimitListener
  )

  if not isNil(hm.node.wakuRelay) and not isNil(hm.relayObserver):
    hm.node.wakuRelay.removeObserver(hm.relayObserver)

proc new*(
    T: type NodeHealthMonitor, node: WakuNode, dnsNameServers: seq[IpAddress] = @[]
): T =
  let om = OnlineMonitor.init(dnsNameServers)
  om.setPeerStoreToOnlineMonitor(node.switch.peerStore)
  om.addOnlineStateObserver(node.peerManager.getOnlineStateObserver())
  let hm = T(
    nodeHealth: INITIALIZING,
    node: node,
    onlineMonitor: om,
    connection: Offline,
    strength: initTable[WakuProtocol, int](),
  )
  # Mix peers are learnt from discovery without any peer event, so without this
  # a filled (or drained) pool would wait for an unrelated trigger to show up.
  node.switch.peerStore[MixPubKeyBook].addHandler(
    proc(peerId: PeerId) {.gcsafe, raises: [].} =
      hm.onMixPoolChange()
  )
  # ENR discovery and identify learn a pool peer's lightpush (its exit role)
  # through ProtoBook alone, without writing its mix key.
  node.switch.peerStore[ProtoBook].addHandler(
    proc(peerId: PeerId) {.gcsafe, raises: [].} =
      if peerId in node.switch.peerStore[MixPubKeyBook]:
        hm.onMixPoolChange()
  )
  return hm
