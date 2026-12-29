{.push raises: [].}

import std/[sequtils, strutils]
import chronos, results
import
  libp2p/dial,
  libp2p/dialer,
  libp2p/switch,
  libp2p/connmanager,
  libp2p/peerid,
  libp2p/multiaddress,
  libp2p/stream/connection,
  libp2p/muxers/muxer,
  libp2p/transports/transport,
  libp2p/transports/quictransport

export dialer

const QuicDialTimeout* = 3.seconds
  ## Budget for an outgoing quic handshake before libp2p moves on to the next
  ## address. An unreachable quic address otherwise stalls for lsquic's 10s
  ## handshake timeout, which is the peer manager's whole dial budget.

proc isQuic(ma: MultiAddress): bool =
  "/quic-v1" in $ma

proc sortQuicFirst(addrs: seq[MultiAddress]): seq[MultiAddress] =
  ## Keeps a single quic address when there is something to fall back to, so a
  ## peer listing several dead quic addresses costs one QuicDialTimeout.
  let quicAddrs = addrs.filterIt(it.isQuic())
  let otherAddrs = addrs.filterIt(not it.isQuic())
  if quicAddrs.len > 0 and otherAddrs.len > 0:
    return quicAddrs[0 .. 0] & otherAddrs
  return quicAddrs & otherAddrs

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

const DialCancelled = "dial cancelled: the node is stopping or paused"
const DialOverCap = "dial refused: the paused node holds its most connections"

type DeliveryDialer* = ref object of Dialer
  ## Logos Delivery dial policy layer. Replaces the switch dialer, so connect
  ## and dial go through here. Dials quic addresses before tcp, and bounds the
  ## quic handshake so tcp is still tried when quic does not answer.
  aborted: bool
  abortEvent: AsyncEvent
  conns: ConnManager
  connCap: int ## 0 when no cap is set.
  capExemptProtos: seq[string]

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
  dialer.conns = switch.connManager
  switch.dialer = dialer

proc abortDials*(switch: Switch) =
  ## Fails the dials in flight and the next ones. A protocol that stops with the
  ## switch waits, under `noCancel`, for the dials it started, and a dial to a
  ## peer that stalls outlasts the whole shutdown. A paused edge node aborts its
  ## dials too, so that no loop connects it again.
  if switch.dialer of DeliveryDialer:
    let dialer = DeliveryDialer(switch.dialer)
    dialer.aborted = true
    dialer.abortEvent.fire()

proc resumeDials*(switch: Switch) =
  if switch.dialer of DeliveryDialer:
    let dialer = DeliveryDialer(switch.dialer)
    dialer.aborted = false
    dialer.abortEvent.clear()

proc capConnections*(switch: Switch, maxConns: int, exemptProtos: seq[string]) =
  ## Refuses a dial that opens a connection once `maxConns` peers are connected,
  ## unless the dial is for one of `exemptProtos`. A dial to a connected peer
  ## opens no connection, so it goes through. Inbound connections are not
  ## counted against the cap.
  if switch.dialer of DeliveryDialer:
    let dialer = DeliveryDialer(switch.dialer)
    dialer.connCap = maxConns
    dialer.capExemptProtos = exemptProtos

proc uncapConnections*(switch: Switch) =
  if switch.dialer of DeliveryDialer:
    let dialer = DeliveryDialer(switch.dialer)
    dialer.connCap = 0
    dialer.capExemptProtos = @[]

proc overCap(self: DeliveryDialer, peerId: PeerId, protos: openArray[string]): bool =
  if self.connCap <= 0 or self.conns.connCount(peerId) > 0:
    return false
  if protos.anyIt(it in self.capExemptProtos):
    return false
  return self.conns.connectedPeers().len >= self.connCap

func dialsAborted*(switch: Switch): bool =
  ## True from `abortDials` until `resumeDials`.
  return switch.dialer of DeliveryDialer and DeliveryDialer(switch.dialer).aborted

proc finishesBeforeAbort(
    self: DeliveryDialer, dial: FutureBase
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## False once `abortDials` ran first: the dial is cancelled and left to wind
  ## down on its own.
  let aborted = self.abortEvent.wait()
  try:
    discard await race(dial, aborted)
  except CancelledError as e:
    dial.cancelSoon()
    aborted.cancelSoon()
    raise e
  aborted.cancelSoon()
  if not dial.finished():
    dial.cancelSoon()
    return false
  return true

method connect*(
    self: DeliveryDialer,
    peerId: PeerId,
    addrs: seq[MultiAddress],
    forceDial = false,
    reuseConnection = true,
    dir = Direction.Out,
    bypassBackoff = false,
) {.async: (raises: [DialFailedError, CancelledError]).} =
  # A dial cancelled after it started can leave the remote holding a connection
  # this node never stored, which then refuses the dial after `resumeDials`.
  if self.aborted:
    raise newException(DialFailedError, DialCancelled)
  if self.overCap(peerId, []):
    raise newException(DialFailedError, DialOverCap)
  let dial = procCall Dialer(self).connect(
    peerId, sortQuicFirst(addrs), forceDial, reuseConnection, dir, bypassBackoff
  )
  if not await self.finishesBeforeAbort(dial):
    raise newException(DialFailedError, DialCancelled)
  await dial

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
  if self.aborted:
    raise newException(DialFailedError, DialCancelled)
  if self.overCap(peerId, protos):
    raise newException(DialFailedError, DialOverCap)
  let dial = procCall Dialer(self).dial(peerId, sortQuicFirst(addrs), protos, forceDial)
  var returned = false
  defer:
    if not returned:
      dial.resetLateDial()
  if not await self.finishesBeforeAbort(dial):
    raise newException(DialFailedError, DialCancelled)
  returned = true
  return await dial
