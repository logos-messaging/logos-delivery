{.push raises: [].}

## Applies the AutoNAT result to a node: its roles, its transports and AutoRelay.

import std/tables
import
  chronos,
  chronicles,
  results,
  libp2p/[multiaddress, peerid, peerstore, switch],
  libp2p/protocols/connectivity/autonat/types as autonat_types,
  libp2p/protocols/connectivity/relay/utils as relay_utils,
  libp2p/services/[autorelayservice, reachabilityobservers]
import ../discovery/autonat_service, ../net/[reachability, relay_route]

logScope:
  topics = "waku reachability"

const DefaultMinAutoRelayRefreshInterval = chronos.seconds(30)

type
  OnReachabilityCallback* =
    proc(reachability: NetworkReachability) {.gcsafe, raises: [].}
  OnAutoRelayStoppedCallback* = proc() {.gcsafe, raises: [].}

  ReachabilityService* = ref object of Service
    autonatService: DualAutonatService
    autoRelayService: AutoRelayService
    hasExternalAddress: bool
    dcutrEnabled: bool
    forceReachability: Opt[ForceReachability]
    onReachability: OnReachabilityCallback
    onAutoRelayStopped: OnAutoRelayStoppedCallback
    externalUnreachableReported: bool
    statusHandler: reachabilityobservers.ReachabilityHandler
    leftHandler: PeerEventHandler
    protoBookSwitch: Switch
    peerHopSupport: Table[PeerId, bool]
    desiredReachability: Opt[NetworkReachability]
    appliedReachability: Opt[NetworkReachability]
    minAutoRelayRefreshInterval: Duration
    nextAutoRelayRefresh: Moment ## The earliest time of the next refresh.
    refreshTimerFut: Future[void]
    autoRelayRestartRequested: bool
    syncFut: Future[void]
    started: bool

proc new*(
    T: typedesc[ReachabilityService],
    autonatService: DualAutonatService,
    autoRelayService: AutoRelayService = nil,
    hasExternalAddress = false,
    dcutrEnabled = false,
    forceReachability = Opt.none(ForceReachability),
    onReachability: OnReachabilityCallback = nil,
    onAutoRelayStopped: OnAutoRelayStoppedCallback = nil,
    minAutoRelayRefreshInterval = DefaultMinAutoRelayRefreshInterval,
): T =
  return T(
    autonatService: autonatService,
    autoRelayService: autoRelayService,
    hasExternalAddress: hasExternalAddress,
    dcutrEnabled: dcutrEnabled,
    forceReachability: forceReachability,
    onReachability: onReachability,
    onAutoRelayStopped: onAutoRelayStopped,
    minAutoRelayRefreshInterval: minAutoRelayRefreshInterval,
  )

proc notifyReachability(self: ReachabilityService, reachability: NetworkReachability) =
  if not self.onReachability.isNil():
    self.onReachability(reachability)

# TODO: workaround until nim-libp2p TcpTransport can fall back to a free port.
# A `NotReachable` TcpTransport binds its listen port, and a failed bind fails the dial.
# Then set the reachability of the transports also without DCUtR.
proc setTransportReachability(
    self: ReachabilityService, switch: Switch, reachability: NetworkReachability
) =
  ## A `NotReachable` TCP transport dials from its listen port, as a hole punch needs.
  ## Without DCUtR, the transports keep `Unknown` and dial from a free port.
  if not self.dcutrEnabled:
    return
  for transport in switch.transports:
    transport.networkReachability = reachability

proc startAutoRelay(self: ReachabilityService, switch: Switch) {.async: (raises: []).} =
  if self.autoRelayService.isNil() or self.autoRelayService.isRunning():
    return
  try:
    await noCancel self.autoRelayService.start(switch)
  except LPError as e:
    debug "Could not start AutoRelay", error = e.msg

proc stopAutoRelay(self: ReachabilityService, switch: Switch) {.async: (raises: []).} =
  if not self.refreshTimerFut.isNil():
    self.refreshTimerFut.cancelSoon()
    self.refreshTimerFut = nil
  if self.autoRelayService.isNil() or not self.autoRelayService.isRunning():
    return
  await noCancel self.autoRelayService.stop(switch)
  if not self.onAutoRelayStopped.isNil():
    self.onAutoRelayStopped()

func hasPendingSync(self: ReachabilityService): bool =
  ## Whether `syncReachability` has a result or a restart to apply.
  return
    self.desiredReachability != self.appliedReachability or
    self.autoRelayRestartRequested

# TODO: workaround until nim-libp2p guards nil runner in AutoRelayService.stop().
# AutoRelayService.start sets running before peerInfo.update() finishes setting runner.
# Keep syncReachability serialization, then drop the noCancel/join stop() crash guard.
proc syncReachability(
    self: ReachabilityService, switch: Switch
) {.async: (raises: []).} =
  while self.started and self.hasPendingSync():
    let restartRequested = self.autoRelayRestartRequested
    self.autoRelayRestartRequested = false
    let target = self.desiredReachability.valueOr:
      return
    let changed = self.appliedReachability != Opt.some(target)
    let isPublic = target == NetworkReachability.Reachable

    if isPublic or self.hasExternalAddress:
      # AutoRelay stops first, so that the callback sees no relay address.
      await self.stopAutoRelay(switch)
      if not self.started:
        return
      if isPublic:
        self.setTransportReachability(switch, target)
      if changed:
        self.notifyReachability(target)
    else:
      # The callback runs first, so that it sees the change before a reservation.
      self.setTransportReachability(switch, target)
      if changed:
        self.notifyReachability(target)
      if restartRequested:
        await self.stopAutoRelay(switch)
        if not self.started:
          return
      await self.startAutoRelay(switch)

    self.appliedReachability = Opt.some(target)

proc scheduleSync(self: ReachabilityService, switch: Switch) =
  if self.syncFut.isNil() or self.syncFut.finished():
    self.syncFut = self.syncReachability(switch)

proc restartAutoRelay(self: ReachabilityService, switch: Switch) =
  self.nextAutoRelayRefresh = Moment.now() + self.minAutoRelayRefreshInterval
  self.autoRelayRestartRequested = true
  self.scheduleSync(switch)

proc canRefreshAutoRelay(self: ReachabilityService): bool =
  return
    self.started and not self.autoRelayService.isNil() and
    self.autoRelayService.isRunning()

proc deferAutoRelayRefresh(
    self: ReachabilityService, switch: Switch, delay: Duration
) {.async: (raises: []).} =
  try:
    await sleepAsync(delay)
  except CancelledError:
    return
  if self.canRefreshAutoRelay():
    self.restartAutoRelay(switch)

proc requestAutoRelayRefresh*(self: ReachabilityService, switch: Switch) =
  ## Restarts AutoRelay, at most one time in each `minAutoRelayRefreshInterval`.
  if not self.canRefreshAutoRelay():
    return
  let now = Moment.now()
  if now >= self.nextAutoRelayRefresh:
    self.restartAutoRelay(switch)
  elif self.refreshTimerFut.isNil() or self.refreshTimerFut.finished():
    # A dropped request can leave a stale route, so an early request waits.
    self.refreshTimerFut =
      self.deferAutoRelayRefresh(switch, self.nextAutoRelayRefresh - now)

# TODO: workaround until nim-libp2p AutoRelayService watches ProtoBook HOP updates.
# IdentifyPush updates ProtoBook without emitting PeerEvent.Identified or Left.
# A refresh restarts AutoRelay, which also drops the healthy relay routes for a moment.
# That occurs at most one time in 30 s, `DefaultMinAutoRelayRefreshInterval`.
# Then drop handleProtoBookChanged and peerHopSupport tracking.
proc handleProtoBookChanged(self: ReachabilityService, switch: Switch, peerId: PeerId) =
  if not self.started or self.autoRelayService.isNil():
    return
  # Only connected peers have an entry, and the Left event deletes it.
  if not switch.isConnected(peerId) or peerId notin switch.peerStore[ProtoBook]:
    self.peerHopSupport.del(peerId)
    return
  let hasHop = relay_utils.RelayV2HopCodec in switch.peerStore[ProtoBook][peerId]
  let hadEntry = peerId in self.peerHopSupport
  let hadHop = self.peerHopSupport.getOrDefault(peerId, false)
  self.peerHopSupport[peerId] = hasHop
  if not hadEntry or hadHop == hasHop or not self.autoRelayService.isRunning():
    return

  let reservedPeers = extractRelayPeerIds(self.autoRelayService.getAddresses())
  if not hasHop and peerId in reservedPeers:
    debug "Reserved relay stopped its hop server, so AutoRelay restarts",
      peerId = shortLog(peerId)
    self.requestAutoRelayRefresh(switch)
  elif hasHop and reservedPeers.len == 0 and
      peerId in switch.connectedPeers(Direction.Out):
    debug "Connected peer started its hop server, so AutoRelay restarts",
      peerId = shortLog(peerId)
    self.requestAutoRelayRefresh(switch)

proc reportExternalUnreachable(
    self: ReachabilityService, switch: Switch, reachability: NetworkReachability
) =
  ## Logs one time, until AutoNAT reports the configured address as reachable.
  ## AutoNAT v1 tests only the IP address of the outbound connection.
  ## A healthy node with more than one public address can thus get `NotReachable`.
  if not self.hasExternalAddress:
    return
  if reachability == NetworkReachability.Reachable:
    self.externalUnreachableReported = false
  elif not self.externalUnreachableReported:
    self.externalUnreachableReported = true
    notice "Configured external address reported unreachable by AutoNAT. " &
      "A Mix node withdraws its advert, and an enabled hop server keeps running",
      addresses = switch.peerInfo.addrs

proc applyReachability(
    self: ReachabilityService, switch: Switch, reachability: NetworkReachability
) {.async: (raises: [CancelledError]).} =
  self.reportExternalUnreachable(switch, reachability)
  self.desiredReachability = Opt.some(reachability)
  self.scheduleSync(switch)
  await self.syncFut.join()

method start*(
    self: ReachabilityService, switch: Switch
) {.async: (raises: [CancelledError, LPError]).} =
  if self.started:
    return
  self.started = true
  self.peerHopSupport.clear()

  if self.protoBookSwitch != switch:
    switch.peerStore[ProtoBook].addHandler(
      proc(peerId: PeerId) {.gcsafe, raises: [].} =
        self.handleProtoBookChanged(switch, peerId)
    )
    self.protoBookSwitch = switch

  self.leftHandler = proc(
      peerId: PeerId, event: PeerEvent
  ) {.async: (raises: [CancelledError]).} =
    self.peerHopSupport.del(peerId)
  switch.connManager.addPeerEventHandler(self.leftHandler, PeerEventKind.Left)

  var isComplete = false
  defer:
    # A start that fails or is cancelled must not block the next start.
    if not isComplete:
      await noCancel self.stop(switch)

  self.forceReachability.ifValue(forced):
    await self.applyReachability(switch, forced.toNetworkReachability())
  else:
    self.statusHandler = proc(
        networkReachability: NetworkReachability,
        confidence: Opt[float],
        dialBackAddr: Opt[MultiAddress],
    ) {.async: (raises: [CancelledError]).} =
      await self.applyReachability(switch, networkReachability)
    if not self.autonatService.reachabilityObservers.add(self.statusHandler):
      debug "Reachability observer already registered"
    await self.autonatService.start(switch)
  isComplete = true

method stop*(
    self: ReachabilityService, switch: Switch
) {.async: (raises: [CancelledError]).} =
  if not self.started:
    return
  self.started = false

  switch.connManager.removePeerEventHandler(self.leftHandler, PeerEventKind.Left)
  self.leftHandler = nil

  if not self.statusHandler.isNil():
    if not self.autonatService.reachabilityObservers.remove(self.statusHandler):
      debug "Reachability observer was not registered"
    self.statusHandler = nil

  await noCancel self.autonatService.stop(switch)

  if not self.refreshTimerFut.isNil():
    await noCancel self.refreshTimerFut.cancelAndWait()
    self.refreshTimerFut = nil

  if not self.syncFut.isNil():
    await noCancel self.syncFut.join()
    self.syncFut = nil
  self.desiredReachability = Opt.none(NetworkReachability)
  self.appliedReachability = Opt.none(NetworkReachability)
  self.nextAutoRelayRefresh = Moment()
  self.autoRelayRestartRequested = false
  self.externalUnreachableReported = false
  self.peerHopSupport.clear()

  await self.stopAutoRelay(switch)
  self.setTransportReachability(switch, NetworkReachability.Unknown)
