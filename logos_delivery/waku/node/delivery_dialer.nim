{.push raises: [].}

import std/[sequtils, strutils]
import chronos, results
import
  libp2p/dial,
  libp2p/dialer,
  libp2p/switch,
  libp2p/connmanager,
  libp2p/peerid,
  libp2p/peerinfo,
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

const MaxPausedConnections* = 3
  ## Maximum peer connections kept while an edge node is paused with `keepReceiving`.

proc isQuic*(ma: MultiAddress): bool =
  "/quic-v1" in $ma

proc sortQuicFirst(addrs: seq[MultiAddress]): seq[MultiAddress] =
  ## Keeps a single quic address when there is something to fall back to, so a
  ## peer listing several dead quic addresses costs one QuicDialTimeout.
  let quicAddrs = addrs.filterIt(it.isQuic())
  let otherAddrs = addrs.filterIt(not it.isQuic())
  if quicAddrs.len > 0 and otherAddrs.len > 0:
    return quicAddrs[0 .. 0] & otherAddrs
  return quicAddrs & otherAddrs

const DialCancelled = "dial cancelled: the node is stopping or paused"
const DialOverCap = "dial refused: the paused node holds its most connections"

type
  DeliveryDialer* = ref object of Dialer
    ## Logos Delivery dial policy layer replacing the switch dialer.
    ## Dials QUIC addresses before TCP and bounds QUIC handshakes.
    aborted: bool
    abortEvent: AsyncEvent
    activeDials: seq[FutureBase]
    conns: ConnManager
    connCap: int ## 0 when no connection cap is active.
    capExemptProtos: seq[string]
    quicDisabled: bool
      ## True during `keepReceiving` pause so idle sockets avoid 15 s QUIC pings.

  QuicDialBudget = ref object of Transport
    ## Dialer view of QUIC transport that bounds only the outgoing handshake.
    ## Identify and metadata run afterward; the switch keeps the raw transport.
    quic: Transport
    dialTimeout: Duration
    dialer: DeliveryDialer

method handles*(
    self: QuicDialBudget, address: MultiAddress
): bool {.gcsafe, raises: [].} =
  if not self.dialer.isNil() and self.dialer.quicDisabled:
    return false
  self.quic.handles(address)

method dial*(
    self: QuicDialBudget,
    hostname: string,
    address: MultiAddress,
    peerId: Opt[PeerId] = Opt.none(PeerId),
    dir: Direction = Direction.Out,
): Future[RawConn] {.async: (raises: [transport.TransportError, CancelledError]).} =
  if not self.dialer.isNil() and self.dialer.aborted:
    raise newException(TransportDialError, DialCancelled)
  if not self.dialer.isNil() and self.dialer.quicDisabled:
    raise newException(TransportDialError, "quic dial disabled while paused")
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

proc install*(
    T: typedesc[DeliveryDialer], switch: Switch, quicDialTimeout = QuicDialTimeout
) =
  var budgets: seq[QuicDialBudget]
  let transports = switch.transports.mapIt(
    if it of QuicTransport:
      let b = QuicDialBudget(quic: it, dialTimeout: quicDialTimeout)
      budgets.add(b)
      Transport(b)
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
  for b in budgets:
    b.dialer = dialer
  switch.dialer = dialer

proc trackDial(self: DeliveryDialer, dial: FutureBase) =
  ## Keeps in-flight dials reachable so shutdown can drain them before transport stop.
  if dial.finished():
    return
  self.activeDials.add(dial)
  proc removeOnDone(_: pointer) {.gcsafe, raises: [].} =
    let idx = self.activeDials.find(dial)
    if idx >= 0:
      self.activeDials.delete(idx)

  dial.addCallback(removeOnDone)

proc abortDials*(switch: Switch) =
  ## Fails the dials in flight and the next ones. A protocol that stops with the
  ## switch waits, under `noCancel`, for the dials it started, and a dial to a
  ## peer that stalls outlasts the whole shutdown. A paused edge node aborts its
  ## dials too, so that no loop connects it again.
  if switch.dialer of DeliveryDialer:
    let dialer = DeliveryDialer(switch.dialer)
    dialer.aborted = true
    dialer.abortEvent.fire()

proc waitAbortedDials*(switch: Switch) {.async: (raises: []).} =
  ## Waits for aborted dials to unwind before transports close their endpoints.
  if not (switch.dialer of DeliveryDialer):
    return
  let dialer = DeliveryDialer(switch.dialer)
  let pending = dialer.activeDials
  for dial in pending:
    if not dial.finished():
      dial.cancelSoon()
  if pending.len > 0:
    await noCancel allFutures(pending)

proc resumeDials*(switch: Switch) =
  if switch.dialer of DeliveryDialer:
    let dialer = DeliveryDialer(switch.dialer)
    dialer.aborted = false
    dialer.abortEvent.clear()
    dialer.connCap = 0
    dialer.capExemptProtos = @[]

proc capConnections*(switch: Switch, maxConns: int, exemptProtos: seq[string]) =
  ## Refuses dials that open a new connection once `maxConns` peers are connected.
  ## Dials for `exemptProtos` or to an already-connected peer are still allowed.
  if switch.dialer of DeliveryDialer:
    let dialer = DeliveryDialer(switch.dialer)
    dialer.connCap = maxConns
    dialer.capExemptProtos = exemptProtos

proc uncapConnections*(switch: Switch) =
  if switch.dialer of DeliveryDialer:
    let dialer = DeliveryDialer(switch.dialer)
    dialer.connCap = 0
    dialer.capExemptProtos = @[]

proc disableQuicDials*(switch: Switch, disabled: bool) =
  ## Disables outgoing QUIC dials while `keepReceiving` pause is active.
  if switch.dialer of DeliveryDialer:
    DeliveryDialer(switch.dialer).quicDisabled = disabled

proc overCap(
    self: DeliveryDialer, peerId: Opt[PeerId], protos: openArray[string]
): bool =
  if self.connCap <= 0 or self.conns.isNil():
    return false
  if peerId.isSome() and self.conns.connCount(peerId.get()) > 0:
    return false
  if protos.anyIt(it in self.capExemptProtos):
    return false
  return self.conns.connectedPeers().len >= self.connCap

proc extractPeerId(address: MultiAddress): Opt[PeerId] =
  let (pid, _) = parseFullAddress(address).valueOr:
    return Opt.none(PeerId)
  return Opt.some(pid)

proc orderDialAddrs(self: DeliveryDialer, addrs: seq[MultiAddress]): seq[MultiAddress] =
  if self.quicDisabled:
    return addrs.filterIt(not it.isQuic())
  return sortQuicFirst(addrs)

func dialsAborted*(switch: Switch): bool =
  ## True from `abortDials` until `resumeDials`.
  return switch.dialer of DeliveryDialer and DeliveryDialer(switch.dialer).aborted

proc finishesBeforeAbort(
    self: DeliveryDialer, dial: FutureBase
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## False once `abortDials` ran first, including before the call.
  ## The dial is cancelled at once and drained by `waitAbortedDials`.
  self.trackDial(dial)
  let aborted = self.abortEvent.wait()
  try:
    discard await race(dial, aborted)
  except CancelledError as e:
    dial.cancelSoon()
    aborted.cancelSoon()
    raise e
  aborted.cancelSoon()
  if self.aborted or not dial.finished():
    dial.cancelSoon()
    return false
  return true

proc resetDialedStream(
    dial: Future[Stream].Raising([DialFailedError, CancelledError])
) {.async: (raises: []).} =
  ## Resets a stream whose dial completed on the same tick as a cancel or abort.
  if dial.completed():
    await dial.value().reset()
    return
  proc resetOnDone(_: pointer) {.gcsafe, raises: [].} =
    if dial.completed():
      asyncSpawn dial.value().reset()

  dial.addCallback(resetOnDone)
  dial.cancelSoon()

proc finishStreamBeforeAbort(
    self: DeliveryDialer,
    dial: Future[Stream].Raising([DialFailedError, CancelledError]),
): Future[Stream] {.async: (raises: [DialFailedError, CancelledError]).} =
  self.trackDial(dial)
  let aborted = self.abortEvent.wait()
  try:
    discard await race(dial, aborted)
  except CancelledError as e:
    aborted.cancelSoon()
    await noCancel resetDialedStream(dial)
    raise e
  aborted.cancelSoon()
  if self.aborted or not dial.finished():
    await noCancel resetDialedStream(dial)
    raise newException(DialFailedError, DialCancelled)
  return await dial

method connect*(
    self: DeliveryDialer,
    peerId: PeerId,
    addrs: seq[MultiAddress],
    forceDial = false,
    reuseConnection = true,
    dir = Direction.Out,
    bypassBackoff = false,
) {.async: (raises: [DialFailedError, CancelledError]).} =
  if self.aborted:
    raise newException(DialFailedError, DialCancelled)
  if self.overCap(Opt.some(peerId), []):
    raise newException(DialFailedError, DialOverCap)
  let dial = procCall Dialer(self).connect(
    peerId, self.orderDialAddrs(addrs), forceDial, reuseConnection, dir, bypassBackoff
  )
  if not await self.finishesBeforeAbort(dial):
    raise newException(DialFailedError, DialCancelled)
  await dial

method connect*(
    self: DeliveryDialer, address: MultiAddress, allowUnknownPeerId = false
): Future[PeerId] {.async: (raises: [DialFailedError, CancelledError]).} =
  if self.aborted:
    raise newException(DialFailedError, DialCancelled)
  if self.overCap(extractPeerId(address), []):
    raise newException(DialFailedError, DialOverCap)
  if self.quicDisabled and address.isQuic():
    raise newException(DialFailedError, "quic dial disabled while paused")
  let dial = procCall Dialer(self).connect(address, allowUnknownPeerId)
  if not await self.finishesBeforeAbort(dial):
    raise newException(DialFailedError, DialCancelled)
  return await dial

method dial*(
    self: DeliveryDialer, peerId: PeerId, protos: seq[string]
): Future[Stream] {.async: (raises: [DialFailedError, CancelledError]).} =
  if self.aborted:
    raise newException(DialFailedError, DialCancelled)
  if self.overCap(Opt.some(peerId), protos):
    raise newException(DialFailedError, DialOverCap)
  let dial = procCall Dialer(self).dial(peerId, protos)
  return await self.finishStreamBeforeAbort(dial)

method dial*(
    self: DeliveryDialer,
    peerId: PeerId,
    addrs: seq[MultiAddress],
    protos: seq[string],
    forceDial = false,
): Future[Stream] {.async: (raises: [DialFailedError, CancelledError]).} =
  if self.aborted:
    raise newException(DialFailedError, DialCancelled)
  if self.overCap(Opt.some(peerId), protos):
    raise newException(DialFailedError, DialOverCap)
  let dial =
    procCall Dialer(self).dial(peerId, self.orderDialAddrs(addrs), protos, forceDial)
  return await self.finishStreamBeforeAbort(dial)
