{.push raises: [].}

## The circuit-relay reservations of a node behind NAT.
## AutoRelay gets them and renews them.
## This module keeps their relays connected, and accepts STOP streams only from them.

import std/[sequtils, sets]
import
  chronicles,
  metrics,
  libp2p/[multiaddress, peerid, switch],
  libp2p/crypto/crypto,
  libp2p/services/autorelayservice
import ./circuit_relay_client, ./peer_manager

logScope:
  topics = "wakunode waku"

declarePublicGauge logos_delivery_circuit_relay_client_reservations,
  "relays that this node holds a circuit relay reservation on"

type
  OnRelaysSyncedCallback* = proc() {.gcsafe, raises: [].}
  OnHopLostCallback* = proc() {.gcsafe, raises: [].}

  RelayReservations* = ref object
    switch: Switch
    peerManager: PeerManager
    autoRelayService*: AutoRelayService
    maxRelays*: int
    onRelaysSynced: OnRelaysSyncedCallback
      ## Runs each time that `relays` can have a new result.
    onHopLost: OnHopLostCallback
      ## Runs when a relay with a reservation does not run its hop server.
    authorizedStopPeers: HashSet[PeerId] ## The relays of the last report from AutoRelay.
    reservedRelayPeers: HashSet[PeerId]
      ## The relays that the peer manager keeps connected.
      ## At most `maxRelays`, all of them in `authorizedStopPeers`.
    lastReservationAddrs: seq[MultiAddress]
      ## The relay routes of the last report from AutoRelay.

func inboundStopBudget(maxRelays: int): int =
  ## The STOP streams that the relays divide between them.
  const MaxShares = MaxClientInboundStop div MaxClientInboundStopPerPeer
  return clamp(maxRelays, 1, MaxShares) * MaxClientInboundStopPerPeer

func inboundStopShare(maxRelays, relayCount, activeUsers: int): int =
  ## Max concurrent STOP streams for one relay so no subset starves another.
  let fairShare = inboundStopBudget(maxRelays) div max(activeUsers, 1)
  let reserveCap = MaxClientInboundStop div max(max(maxRelays, relayCount), 1)
  return max(min(fairShare, min(MaxClientInboundStopPerPeer, reserveCap)), 1)

proc relays*(self: RelayReservations): HashSet[PeerId] =
  ## The relays that this node has a reservation on.
  # AutoRelay updates the addresses of the node before it reports a reservation.
  # That can take some seconds, and a circuit can arrive before the report.
  # Drop relays that lost `/hop` immediately without waiting for refresh throttle.
  return
    self.authorizedStopPeers.filterIt(self.switch.isConnectedHopPeer(it)) +
    self.switch.connectedHopRelays(self.autoRelayService.getAddresses()).toHashSet()

proc allowsInboundStop(self: RelayReservations, peerId: PeerId): bool =
  ## Whether `peerId` can open one more STOP stream to this node.
  let relays = self.relays()
  if peerId notin relays:
    return false
  # The relays that use STOP streams now divide the budget between them.
  # Thus one relay cannot take all the streams.
  # A peer that a relay only names has no stream, and does not count.
  let users = relays.countIt(self.switch.countInboundStops(it) > 0)
  let share = inboundStopShare(self.maxRelays, relays.len, users)
  return self.switch.countInboundStops(peerId) <= share

# TODO: workaround until nim-libp2p checks RelayClient.toRsvp addrs match relayPeerId.
# `newReservationStream` drops the addresses of other peers from a reservation.
# `connectedHopRelays` is the second check, for a peer that is no hop peer.
# Then read the relay of each reservation from AutoRelayService.
proc syncRelays(self: RelayReservations, routes: openArray[MultiAddress]) =
  ## Takes the relays of `routes`, the ones that AutoRelay has now.
  let claimed = self.switch.connectedHopRelays(routes)
  # The first relays stay, so a later relay cannot push them out.
  let byAge =
    claimed.filterIt(it in self.reservedRelayPeers) &
    claimed.filterIt(it notin self.reservedRelayPeers)
  let reserved = byAge[0 ..< min(self.maxRelays, byAge.len)].toHashSet()

  for peerId in self.reservedRelayPeers - reserved:
    self.peerManager.unprotect(peerId, CircuitRelayProtectionTag)
  for peerId in reserved - self.reservedRelayPeers:
    self.peerManager.protect(peerId, CircuitRelayProtectionTag)

  # No limit here: a relay that names other peers must not lock out a real relay.
  self.authorizedStopPeers = claimed.toHashSet()
  self.reservedRelayPeers = reserved
  logos_delivery_circuit_relay_client_reservations.set(reserved.len.int64)
  self.onRelaysSynced()

proc hasLostHop(self: RelayReservations): bool =
  ## Whether a relay is connected but does not run its hop server.
  # A relay can grant a reservation before its first Identify shows no hop.
  let outboundPeers = self.switch.connectedPeers(Direction.Out)
  return self.reservedRelayPeers.anyIt(
    it in outboundPeers and not self.switch.isConnectedHopPeer(it)
  )

proc onReservation(self: RelayReservations, addresses: seq[MultiAddress]) =
  if addresses != self.lastReservationAddrs:
    info "Circuit relay reservation changed", addrs = $addresses
    self.lastReservationAddrs = addresses
  else:
    # AutoRelay also reports each failed reservation, which can occur each 5 s.
    debug "Circuit relay reservation unchanged", addrs = $addresses
  # TODO: workaround until nim-libp2p AutoRelayService drops a relay without hop.
  # A relay that stops its hop server keeps its reservation here until it expires.
  # Then drop `hasLostHop` and `onHopLost`.
  # `syncRelays` forgets such a relay, so this check comes first.
  let lostHop = self.hasLostHop()
  self.syncRelays(addresses)
  if lostHop:
    self.onHopLost()

proc clear*(self: RelayReservations) =
  ## Forgets the relays, because the stop of AutoRelay does not report them.
  self.lastReservationAddrs = @[]
  self.syncRelays([])

proc new*(
    T: typedesc[RelayReservations],
    peerManager: PeerManager,
    relayClient: CircuitRelayClient,
    maxRelays: int,
    onRelaysSynced: OnRelaysSyncedCallback,
    onHopLost: OnHopLostCallback,
    rng: Rng,
): T =
  ## Creates the AutoRelay service, which starts only while the node is not reachable.
  ## `relayClient` then accepts the STOP streams of the relays.
  let self = T(
    switch: peerManager.switch,
    peerManager: peerManager,
    maxRelays: maxRelays,
    onRelaysSynced: onRelaysSynced,
    onHopLost: onHopLost,
  )
  self.autoRelayService = AutoRelayService.new(
    maxRelays,
    relayClient,
    proc(addresses: seq[MultiAddress]) {.gcsafe, raises: [].} =
      self.onReservation(addresses),
    rng,
  )
  relayClient.allowInboundStop = proc(peerId: PeerId): bool {.gcsafe, raises: [].} =
    return self.allowsInboundStop(peerId)
  return self

{.pop.}
