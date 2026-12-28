{.push raises: [].}

import std/sequtils
import chronos, results
import
  libp2p/dial,
  libp2p/dialer,
  libp2p/switch,
  libp2p/peerid,
  libp2p/multiaddress,
  libp2p/wire,
  libp2p/stream/connection,
  libp2p/muxers/muxer,
  libp2p/protocols/connectivity/relay/utils as relay_utils,
  libp2p/transports/transport,
  libp2p/transports/quictransport
from libp2p/protocols/connectivity/dcutr/core import DcutrCodec
from libp2p/protocols/connectivity/relay/relay import isRelayed
import ../net/[net_config, relay_route], ./circuit_relay_client

export dialer

const QuicDialTimeout* = 3.seconds
  ## Budget for an outgoing quic handshake before libp2p moves on to the next
  ## address. An unreachable quic address otherwise stalls for lsquic's 10s
  ## handshake timeout, which is the peer manager's whole dial budget.

proc sortQuicGroup(
    addrs: openArray[MultiAddress], keepOneQuicPerHost: bool
): seq[MultiAddress] =
  ## Puts one quic address first, and keeps the order of the other addresses.
  ## Each host keeps one quic address when there is something to fall back to.
  ## So a host that lists several dead quic addresses costs one QuicDialTimeout.
  ## A host is the peer itself, or the relay of a circuit relay route.
  ## When the first address goes over a relay, the routes over other relays come next.
  ## The first relay can be down, and a tcp dial to it can use all the dial time.
  let quicAddrs = addrs.filterIt(it.isQuicAddress())
  if quicAddrs.len == 0:
    return @addrs
  if not keepOneQuicPerHost and quicAddrs.len == addrs.len:
    return @addrs
  let firstRelay = quicAddrs[0].relayOf()
  var
    hosts = @[firstRelay]
    otherRelays, others: seq[MultiAddress]
  for address in addrs:
    let relay = address.relayOf()
    if address.isQuicAddress():
      if relay in hosts:
        continue
      hosts.add(relay)
    if firstRelay.isSome() and relay.isSome() and relay != firstRelay:
      otherRelays.add(address)
    else:
      others.add(address)
  return quicAddrs[0 .. 0] & otherRelays & others

proc sortQuicFirst*(addrs: openArray[MultiAddress]): seq[MultiAddress] =
  ## Dials direct addresses before relay routes.
  ## Inside each group, keeps one QUIC address per host when fallback exists.
  let direct = addrs.filterIt(not it.isCircuitRelayMA())
  let relayed = addrs.filterIt(it.isCircuitRelayMA())
  let directHasFallback = direct.anyIt(not it.isQuicAddress())
  let relayedHasFallback =
    directHasFallback or relayed.anyIt(not it.isQuicAddress()) or
    relayed.mapIt(it.relayOf()).deduplicate().len > 1
  return
    sortQuicGroup(direct, directHasFallback) & sortQuicGroup(
      relayed, relayedHasFallback
    )

type QuicDialBudget = ref object of Transport
  ## The dialer's view of the quic transport: bounds the outgoing handshake
  ## only. Identify and metadata then run on an established connection, outside
  ## the budget. The switch keeps the unwrapped transport for listening.
  quic: Transport
  dialTimeout: Duration

method handles*(
    self: QuicDialBudget, address: MultiAddress
): bool {.gcsafe, raises: [].} =
  self.quic.handles(address)

method dial*(
    self: QuicDialBudget,
    hostname: string,
    address: MultiAddress,
    peerId: Opt[PeerId] = Opt.none(PeerId),
    dir: Direction = Direction.Out,
): Future[RawConn] {.async: (raises: [transport.TransportError, CancelledError]).} =
  # An inbound-direction dial is DCUtR's hole punch, which loops until DCUtR
  # cancels it.
  if dir != Direction.Out:
    return await self.quic.dial(hostname, address, peerId, dir)
  try:
    return await self.quic.dial(hostname, address, peerId, dir).wait(self.dialTimeout)
  except AsyncTimeoutError as e:
    raise newException(
      TransportDialError, "quic dial timed out after " & $self.dialTimeout, e
    )

method upgrade*(
    self: QuicDialBudget, conn: RawConn, peerId: Opt[PeerId]
): Future[Muxer] {.async: (raises: [CancelledError, LPError], raw: true).} =
  self.quic.upgrade(conn, peerId)

const DialCancelled = "dial cancelled: the switch is stopping"

type DeliveryDialer* = ref object of Dialer
  ## Logos Delivery dial policy layer. Replaces the switch dialer, so connect
  ## and dial go through here. Dials quic addresses before tcp, and bounds the
  ## quic handshake so tcp is still tried when quic does not answer.
  ## Opens new streams on the direct connection that replaced a relayed one.
  abortEvent: AsyncEvent
  connections: ConnManager ## `Dialer` has the same one in a private field.

proc install*(
    T: typedesc[DeliveryDialer], switch: Switch, quicDialTimeout = QuicDialTimeout
) =
  let transports = switch.transports.mapIt(
    if it of QuicTransport:
      Transport(QuicDialBudget(quic: it, dialTimeout: quicDialTimeout))
    else:
      it
  )
  let dialer = DeliveryDialer(
    DeliveryDialer.new(
      switch.peerInfo.peerId, switch.connManager, switch.peerStore, transports,
      switch.ms, switch.nameResolver,
    )
  )
  dialer.abortEvent = newAsyncEvent()
  dialer.connections = switch.connManager
  switch.dialer = dialer

proc abortDials*(switch: Switch) =
  ## Fails the dials in flight and the next ones. A protocol that stops with the
  ## switch waits, under `noCancel`, for the dials it started, and a dial to a
  ## peer that stalls outlasts the whole shutdown.
  if switch.dialer of DeliveryDialer:
    DeliveryDialer(switch.dialer).abortEvent.fire()

proc resumeDials*(switch: Switch) =
  if switch.dialer of DeliveryDialer:
    DeliveryDialer(switch.dialer).abortEvent.clear()

proc finishesBeforeAbort(
    self: DeliveryDialer, dial: FutureBase
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## False once `abortDials` ran first, including before the call: the event
  ## then stays set, so the dial is cancelled at once and left to wind down on
  ## its own.
  let aborted = self.abortEvent.wait()
  try:
    discard await race(dial, aborted)
  except CancelledError as e:
    dial.cancelSoon()
    # Wait for inner dial cleanup (such as `dialLock` release) unless shutdown aborts.
    if not dial.finished() and not self.abortEvent.isSet():
      try:
        discard await noCancel race(dial, aborted)
      except CancelledError:
        discard
    aborted.cancelSoon()
    raise e
  aborted.cancelSoon()
  if not dial.finished():
    dial.cancelSoon()
    return false
  return true

proc dialOn*(
    dialer: Dialer, muxer: Muxer, protos: seq[string]
): Future[Stream] {.async: (raises: [DialFailedError, CancelledError]).} =
  ## Opens a stream on the connection of `muxer`.
  ## `dial` selects the connection itself.
  try:
    let stream = await muxer.newStream()
    return await dialer.negotiateStream(stream, protos)
  except DialFailedError as e:
    raise e
  except LPError as e:
    raise newException(DialFailedError, "failed dial on the connection: " & e.msg, e)

# TODO: workaround until nim-libp2p prefers a direct connection for new streams.
# `selectMuxer` takes the oldest outbound connection, which is the relayed one.
# Then drop `upgradedMuxer` and the `dial` without addresses.
proc upgradedMuxer(self: DeliveryDialer, peerId: PeerId, protos: seq[string]): Muxer =
  ## The direct connection that replaced a relayed one, or nil.
  ## DCUtR closes the relayed one soon, and each stream on it ends.
  # A DCUtR stream is valid only on the relayed connection.
  if DcutrCodec in protos:
    return nil
  var relayed, direct: Muxer
  for muxer in self.connections.getConnections(peerId).valueOr(@[]):
    if muxer.connection.isRelayed():
      if relayed.isNil() or muxer.connection.openedAt > relayed.connection.openedAt:
        relayed = muxer
    elif not muxer.connection.closed():
      if direct.isNil() or muxer.connection.openedAt > direct.connection.openedAt:
        direct = muxer
  # An older direct connection replaced nothing, and it can be dead.
  if relayed.isNil() or direct.isNil() or
      direct.connection.openedAt <= relayed.connection.openedAt:
    return nil
  return direct

# TODO: workaround until nim-libp2p looks for a connection before its dial lock.
# `Dialer.dial` waits for each dial to the peer, also when a connection is open.
# A hole punch is such a dial, and it can last for 15 s.
# Then drop this proc.
proc openMuxer(self: DeliveryDialer, peerId: PeerId): Muxer =
  ## The connection that libp2p selects for a new stream, or nil if none is open.
  let muxer = self.connections.selectMuxer(peerId)
  if muxer.isNil() or muxer.connection.closed():
    return nil
  return muxer

method connect*(
    self: DeliveryDialer,
    peerId: PeerId,
    addrs: seq[MultiAddress],
    forceDial = false,
    reuseConnection = true,
    dir = Direction.Out,
    bypassBackoff = false,
) {.async: (raises: [DialFailedError, CancelledError]).} =
  if self.abortEvent.isSet():
    raise newException(DialFailedError, DialCancelled)
  let dial = procCall Dialer(self).connect(
    peerId, sortQuicFirst(addrs), forceDial, reuseConnection, dir, bypassBackoff
  )
  if not await self.finishesBeforeAbort(dial):
    raise newException(DialFailedError, DialCancelled)
  await dial

method connect*(
    self: DeliveryDialer, address: MultiAddress, allowUnknownPeerId = false
): Future[PeerId] {.async: (raises: [DialFailedError, CancelledError]).} =
  if self.abortEvent.isSet():
    raise newException(DialFailedError, DialCancelled)
  let dial = procCall Dialer(self).connect(address, allowUnknownPeerId)
  if not await self.finishesBeforeAbort(dial):
    raise newException(DialFailedError, DialCancelled)
  return await dial

proc resetLateDial(dial: Future[Stream]) =
  ## A cancelled dial can still open its stream, and then no caller gets it.
  proc resetLate(_: pointer) {.gcsafe, raises: [].} =
    if dial.completed():
      asyncSpawn dial.value().reset()

  dial.addCallback(resetLate)

method dial*(
    self: DeliveryDialer,
    peerId: PeerId,
    addrs: seq[MultiAddress],
    protos: seq[string],
    forceDial = false,
): Future[Stream] {.async: (raises: [DialFailedError, CancelledError]).} =
  if self.abortEvent.isSet():
    raise newException(DialFailedError, DialCancelled)
  var muxer = self.upgradedMuxer(peerId, protos)
  if muxer.isNil() and not forceDial:
    muxer = self.openMuxer(peerId)
  let dial =
    if muxer.isNil():
      procCall Dialer(self).dial(peerId, sortQuicFirst(addrs), protos, forceDial)
    else:
      self.dialOn(muxer, protos)
  var returned = false
  defer:
    if not returned:
      dial.resetLateDial()
  if not await self.finishesBeforeAbort(dial):
    raise newException(DialFailedError, DialCancelled)
  returned = true
  let stream = await dial
  # Only a reservation asks for the v2 hop codec without the v1 codec.
  # `RelayTransport` lists both codecs, and its answer has no addresses.
  if relay_utils.RelayV2HopCodec in protos and relay_utils.RelayV1Codec notin protos:
    return newReservationStream(stream, peerId)
  return stream

method dial*(
    self: DeliveryDialer, peerId: PeerId, protos: seq[string]
): Future[Stream] {.async: (raises: [DialFailedError, CancelledError]).} =
  if self.abortEvent.isSet():
    raise newException(DialFailedError, DialCancelled)
  let upgraded = self.upgradedMuxer(peerId, protos)
  let dial =
    if not upgraded.isNil():
      self.dialOn(upgraded, protos)
    else:
      procCall Dialer(self).dial(peerId, protos)
  var returned = false
  defer:
    if not returned:
      dial.resetLateDial()
  if not await self.finishesBeforeAbort(dial):
    raise newException(DialFailedError, DialCancelled)
  returned = true
  return await dial
