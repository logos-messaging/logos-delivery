{.push raises: [].}

## The circuit-relay v2 hop server of a node.
## It runs while the peers in other networks can reach this node.

import
  std/[sequtils, tables],
  std/times as std_times,
  chronos,
  chronicles,
  results,
  libp2p/[multiaddress, multistream, peerid, peerinfo, switch, varint, wire],
  libp2p/protocols/protocol,
  libp2p/protocols/connectivity/relay/
    [messages, relay, relay_metrics, utils as relay_utils],
  libp2p/protocols/connectivity/autonat/types as autonat_types,
  libp2p/stream/connection
import
  logos_delivery/conf/node/circuit_relay_conf,
  ./peer_manager/stream_teardown,
  ./prefixed_stream,
  ./waku_switch

logScope:
  topics = "waku circuit relay"

const
  DefaultHopHandshakeTimeout = chronos.seconds(10)
  RejectHopWriteTimeout = chronos.seconds(1)
  DefaultHopOffReportDelay = chronos.minutes(1)
    ## Three peers give AutoNAT v1 a result, but four must report the public address.
    ## So a node that connects to its first peers can be reachable with no address yet.

type CircuitRelayHopService* = ref object of Service
  conf: CircuitRelayHopConf
  hasExternalAddress: bool
  maxConnections: int
  reachability: NetworkReachability
  hopHandshakeTimeout: chronos.Duration
  hopOffReportDelay: chronos.Duration
  switch: Switch
  hopRelay: Relay
  leftHandler: PeerEventHandler
  disconnectHandler: ConnEventHandler
  addressObserver: PeerInfoObserver
  reservationHolders: Table[PeerId, Moment]
    ## Each peer that holds a reservation, with the time when it expires.
  activeConnects: int
  activeHopHandlers: Table[uint64, Future[void]]
  nextHopHandlerId: uint64
  hopMounted: bool
  started: bool
  syncFut: Future[void]
  hopOffReport: Future[void]

proc new*(
    T: typedesc[CircuitRelayHopService],
    conf: CircuitRelayHopConf,
    hasExternalAddress: bool,
    maxConnections = 0,
): T =
  return T(
    conf: conf,
    hasExternalAddress: hasExternalAddress,
    maxConnections: maxConnections,
    reachability: NetworkReachability.Unknown,
    hopHandshakeTimeout: DefaultHopHandshakeTimeout,
    hopOffReportDelay: DefaultHopOffReportDelay,
  )

func announcesUsableAddress(self: CircuitRelayHopService): bool =
  ## A reservation gives the announced addresses of this node to the peer that asks.
  ## Without a public one, no peer in a different network can use the reservation.
  ## A node that listens only on loopback serves the peers on its own host.
  let peerInfo = self.switch.peerInfo
  if peerInfo.addrs.anyIt(it.isPublicMA() and not it.isCircuitRelayMA()):
    return true
  return peerInfo.listenAddrs.len > 0 and peerInfo.listenAddrs.allIt(it.isLoopbackMA())

func shouldServe(self: CircuitRelayHopService): bool =
  ## An external address that the operator configured has priority over AutoNAT.
  if self.hasExternalAddress:
    return true
  return
    self.reachability == NetworkReachability.Reachable and self.announcesUsableAddress()

proc hasActiveReservation*(self: CircuitRelayHopService, peerId: PeerId): bool =
  ## Whether `peerId` holds a reservation that this node serves now.
  if not self.hopMounted or peerId notin self.reservationHolders:
    return false
  return Moment.now() < self.reservationHolders.getOrDefault(peerId)

proc pruneExpiredReservations(self: CircuitRelayHopService) =
  let now = Moment.now()
  let expired = toSeq(self.reservationHolders.pairs).filterIt(it[1] <= now)
  for (holder, _) in expired:
    self.reservationHolders.del(holder)

func effectiveMaxReservations(self: CircuitRelayHopService): int =
  ## Keeps non-evictable reservation holders below half the inbound budget.
  let reserve = outboundReserve(self.maxConnections)
  if reserve == 0:
    return self.conf.maxCircuits
  return min(self.conf.maxCircuits, max(1, (self.maxConnections - reserve) div 2))

proc recordReservation(self: CircuitRelayHopService, peerId: PeerId) =
  self.pruneExpiredReservations()
  if peerId notin self.reservationHolders and
      self.reservationHolders.len >= self.effectiveMaxReservations():
    return
  self.reservationHolders[peerId] =
    Moment.now() + chronos.seconds(self.conf.reservationTtlSec.int64)

proc rejectHop(stream: Stream, status: StatusV2) {.async: (raises: [CancelledError]).} =
  let reply =
    HopMessage(msgType: Opt.some(HopMessageType.Status), status: Opt.some(status))
  var wrote = false
  try:
    await stream.writeLp(reply.encode()).wait(RejectHopWriteTimeout)
    wrote = true
  except CancelledError as e:
    await noCancel stream.reset()
    raise e
  except AsyncTimeoutError, LPStreamError:
    discard
  if wrote:
    await noCancel stream.closeWithEofOrReset(CloseWithEofTimeout)
  else:
    await noCancel stream.reset()

func grantsReservation(answer: openArray[byte]): bool =
  ## False until `answer` has the full length-prefixed message.
  var prefixLen: int
  var messageLen: uint64
  if PB.getUVarint(answer, prefixLen, messageLen).isErr():
    return false
  if messageLen > uint64(answer.len - prefixLen):
    return false
  let rawMessage = answer[prefixLen ..< prefixLen + messageLen.int]
  let message = HopMessage.decode(rawMessage).valueOr:
    return false
  return
    message.msgType == Opt.some(HopMessageType.Status) and
    message.status == Opt.some(StatusV2.Ok)

# TODO: workaround until nim-libp2p exposes Relay.hasReservation(peerId).
# Relay.rsvp is private, so this observer finds the reservation in the answer of Relay.
# Then drop `reservationHolders` and the observer, and ask hopRelay.
proc newReservationObserver(
    self: CircuitRelayHopService, peerId: PeerId
): WriteObserver =
  var answer: seq[byte]
  return proc(data: openArray[byte]) {.gcsafe, raises: [].} =
    answer.add(data)
    if answer.grantsReservation():
      self.recordReservation(peerId)

proc handleHopStream(
    self: CircuitRelayHopService, stream: Stream, proto: string
) {.async: (raises: [CancelledError]).} =
  ## Reads the request of `stream`, and then gives the stream to `hopRelay`.
  if not self.hopMounted:
    await stream.reset()
    return
  # TODO: workaround until nim-libp2p bounds readLp in Relay.handleHopStreamV2.
  # Reset silent HOP streams on timeout so idle peers cannot use all the streams.
  # Then use the handler of hopRelay as it is.
  let rawHop =
    try:
      await stream.readLp(self.hopRelay.msgSize).wait(self.hopHandshakeTimeout)
    except AsyncTimeoutError:
      debug "Circuit-relay hop handshake timed out", peerId = shortLog(stream.peerId)
      await stream.reset()
      return
    except LPStreamError as e:
      trace "Circuit-relay hop handshake read failed",
        peerId = shortLog(stream.peerId), error = e.msg
      await stream.reset()
      return
  # TODO: workaround until nim-libp2p checks the connection in handleReserve.
  # Relay ends the reservation of a peer when the peer leaves.
  # A request that Relay reads after that would hold a reservation until it expires.
  # Then check only `hopMounted` here.
  if not self.hopMounted or not self.switch.isConnected(stream.peerId):
    await stream.reset()
    return
  let parsedHop = HopMessage.decode(rawHop)
  let isReserve =
    parsedHop.isOk() and parsedHop.get().msgType == Opt.some(HopMessageType.Reserve)
  let isConnect =
    parsedHop.isOk() and parsedHop.get().msgType == Opt.some(HopMessageType.Connect)
  if isReserve:
    self.pruneExpiredReservations()
    if stream.peerId notin self.reservationHolders:
      let reserve = outboundReserve(self.maxConnections)
      if self.reservationHolders.len >= self.effectiveMaxReservations() or (
        reserve > 0 and
        self.switch.connManager.availableSlots(Direction.In) <
        min(reserve, MinAutoNatHeadroom)
      ):
        debug "Refusing reservation to preserve switch slot headroom",
          peerId = shortLog(stream.peerId)
        libp2p_relay_reservation_attempts.inc(labelValues = ["limit"])
        await rejectHop(stream, StatusV2.ResourceLimitExceeded)
        return
  if isConnect:
    # TODO: workaround until nim-libp2p rejects self-connect and enforces maxCircuit.
    let dst = parsedHop.get().peer
    if dst.isSome() and dst.get().peerId == stream.peerId:
      debug "Refusing self-targeted circuit-relay connect",
        peerId = shortLog(stream.peerId)
      await rejectHop(stream, StatusV2.MalformedMessage)
      return
    if self.activeConnects >= self.conf.maxCircuits:
      debug "Refusing circuit-relay connect at maxCircuits",
        peerId = shortLog(stream.peerId), activeConnects = self.activeConnects
      libp2p_relay_connections.inc(labelValues = ["limit"])
      await rejectHop(stream, StatusV2.ResourceLimitExceeded)
      return
  let onWrite =
    if isReserve:
      self.newReservationObserver(stream.peerId)
    else:
      nil
  let replayStream = PrefixedStream.new(stream, encodePrefixedLp(rawHop), onWrite)
  let relayHandler = self.hopRelay.handler
  let fut = relayHandler(replayStream, proto)
  self.nextHopHandlerId.inc()
  let handlerId = self.nextHopHandlerId
  self.activeHopHandlers[handlerId] = fut
  if isConnect:
    self.activeConnects.inc()
  try:
    await fut
  finally:
    if isConnect:
      self.activeConnects.dec()
    self.activeHopHandlers.del(handlerId)
    if not replayStream.isClosed:
      await noCancel replayStream.close()

# TODO: workaround until nim-libp2p clears Relay.rsvp and unregisters Left on stop.
# nim-libp2p-mix must also stop iterating the live `ms.handlers` (`exit_layer.nim:96`).
# Until then, one Relay and one handler stay for the life of the switch.
# Then allocate a fresh Relay per mountHop() and use switch.tryMount/unmount directly.
proc ensureHopHandler(self: CircuitRelayHopService, switch: Switch) =
  if not self.hopRelay.isNil():
    return
  self.hopRelay = Relay.new(
    reservationTTL = std_times.initDuration(seconds = self.conf.reservationTtlSec.int64),
    limitDuration = self.conf.limitDurationSec,
    limitData = self.conf.limitDataBytes,
    maxCircuit = self.conf.maxCircuits,
    maxCircuitPerPeer = self.conf.circuitsPerPeer(),
    circuitRelayV1 = false,
  )
  self.hopRelay.setup(switch)
  let hopWrapper = LPProtocol.new(
    codecs = @[relay_utils.RelayV2HopCodec],
    handler = proc(
        stream: Stream, proto: string
    ): Future[void] {.async: (raises: [CancelledError], raw: true).} =
      return self.handleHopStream(stream, proto),
    maxIncomingStreamsTotal = max(self.conf.maxCircuits * 2, 64),
    # Each circuit keeps its stream open, so one more stream lets a peer renew.
    maxIncomingStreamsPerPeer = max(self.conf.circuitsPerPeer(), 8) + 1,
  )
  # TODO: workaround until nim-libp2p-mix copies `ms.handlers` before it iterates.
  # Mix ExitLayer iterates switch.ms.handlers, so the list must not change at runtime.
  # The matcher enables and disables hop, and the handler stays in the list.
  # Then mount and unmount hopWrapper on the switch.
  switch.ms.handlers.add(
    HandlerHolder(
      protos: @[],
      protocol: hopWrapper,
      match: proc(proto: string): bool {.gcsafe, raises: [].} =
        return self.hopMounted and proto == relay_utils.RelayV2HopCodec,
    )
  )

proc mountHop(self: CircuitRelayHopService) {.async: (raises: [CancelledError]).} =
  if self.hopMounted:
    return
  if not self.hopRelay.started:
    await self.hopRelay.start()
  self.hopMounted = true
  if relay_utils.RelayV2HopCodec notin self.switch.peerInfo.protocols:
    self.switch.peerInfo.protocols.add(relay_utils.RelayV2HopCodec)
  # This call also runs `scheduleSync`, so `hopMounted` must already be true.
  self.switch.peerInfo.notifyObservers()
  info "Circuit-relay hop server enabled",
    codec = relay_utils.RelayV2HopCodec,
    limitDurationSec = self.conf.limitDurationSec,
    limitDataBytes = self.conf.limitDataBytes,
    maxCircuits = self.conf.maxCircuits,
    maxCircuitsPerPeer = self.conf.circuitsPerPeer(),
    reservationTtlSec = self.conf.reservationTtlSec

proc unmountHop(self: CircuitRelayHopService) {.async: (raises: []).} =
  let wasMounted = self.hopMounted
  self.hopMounted = false
  if wasMounted:
    self.switch.peerInfo.protocols.keepItIf(it != relay_utils.RelayV2HopCodec)
    self.switch.peerInfo.notifyObservers()
  let active = toSeq(self.activeHopHandlers.values)
  self.activeHopHandlers.clear()
  if active.len > 0:
    await noCancel allFutures(active.mapIt(it.cancelAndWait()))
  # `reservationHolders` stays, because Relay also keeps its reservations.
  if self.hopRelay.started:
    await self.hopRelay.stop()
  if wasMounted:
    info "Circuit-relay hop server disabled", codec = relay_utils.RelayV2HopCodec

proc syncState(self: CircuitRelayHopService) {.async: (raises: []).} =
  try:
    while self.started and self.shouldServe() != self.hopMounted:
      if self.shouldServe():
        await self.mountHop()
      else:
        await self.unmountHop()
  except CancelledError:
    return

proc scheduleSync(self: CircuitRelayHopService) =
  if not self.started:
    return
  if not self.syncFut.isNil() and not self.syncFut.finished():
    return
  self.syncFut = self.syncState()

func isReachableWithoutAddress(self: CircuitRelayHopService): bool =
  return
    self.started and self.reachability == NetworkReachability.Reachable and
    not self.shouldServe()

proc reportHopOff(self: CircuitRelayHopService) {.async: (raises: []).} =
  ## A healthy node can also be reachable without an address for a moment.
  ## So the node tells the operator only when this lasts for `hopOffReportDelay`.
  try:
    await sleepAsync(self.hopOffReportDelay)
  except CancelledError:
    return
  if self.isReachableWithoutAddress():
    info "Circuit-relay hop server stays off until this node announces a public " &
      "address or a DNS name"

proc syncHopOffReport(self: CircuitRelayHopService) =
  if self.isReachableWithoutAddress():
    if self.hopOffReport.isNil():
      self.hopOffReport = self.reportHopOff()
  elif not self.hopOffReport.isNil():
    self.hopOffReport.cancelSoon()
    self.hopOffReport = nil

proc onReachabilityChanged*(
    self: CircuitRelayHopService, reachability: NetworkReachability
) =
  if self.reachability == reachability:
    return
  self.reachability = reachability
  self.scheduleSync()
  self.syncHopOffReport()

method start*(
    self: CircuitRelayHopService, switch: Switch
) {.async: (raises: [CancelledError, LPError]).} =
  if self.started:
    return
  self.switch = switch
  self.ensureHopHandler(switch)
  self.leftHandler = proc(
      peerId: PeerId, event: PeerEvent
  ) {.async: (raises: [CancelledError]).} =
    self.reservationHolders.del(peerId)
    # TODO: workaround until nim-libp2p clears Relay.rsvp on stop.
    # The Left handler of Relay counts old reservations also while hop is disabled.
    # Then drop this reset of the gauge.
    if not self.hopMounted:
      libp2p_relay_reservations_active.set(0)
  switch.connManager.addPeerEventHandler(self.leftHandler, PeerEventKind.Left)
  self.disconnectHandler = proc(
      peerId: PeerId, event: ConnEvent
  ) {.async: (raises: [CancelledError]).} =
    if not switch.isConnected(peerId):
      self.reservationHolders.del(peerId)
  switch.addConnEventHandler(self.disconnectHandler, ConnEventKind.Disconnected)
  self.addressObserver = proc(peerInfo: PeerInfo) {.gcsafe, raises: [].} =
    # AutoNAT can report `Reachable` before this node announces its public address.
    self.scheduleSync()
    self.syncHopOffReport()
  switch.peerInfo.addObserver(self.addressObserver)
  self.started = true
  if self.shouldServe():
    await self.mountHop()
  self.syncHopOffReport()

method stop*(
    self: CircuitRelayHopService, switch: Switch
) {.async: (raises: [CancelledError]).} =
  if not self.started:
    return
  self.started = false
  switch.connManager.removePeerEventHandler(self.leftHandler, PeerEventKind.Left)
  self.leftHandler = nil
  switch.removeConnEventHandler(self.disconnectHandler, ConnEventKind.Disconnected)
  self.disconnectHandler = nil
  switch.peerInfo.removeObserver(self.addressObserver)
  self.addressObserver = nil
  if not self.syncFut.isNil():
    await noCancel self.syncFut.cancelAndWait()
    self.syncFut = nil
  if not self.hopOffReport.isNil():
    await noCancel self.hopOffReport.cancelAndWait()
    self.hopOffReport = nil
  await noCancel self.unmountHop()
  self.reservationHolders.clear()
  self.reachability = NetworkReachability.Unknown
  self.switch = nil

{.pop.}
