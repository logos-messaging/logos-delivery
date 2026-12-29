{.push raises: [].}

import libp2p/local_peer_info

import
  std/[sugar, sequtils, tables],
  results,
  chronos,
  chronicles,
  stew/byteutils,
  libp2p/protocols/rendezvous,
  libp2p/protocols/rendezvous/protobuf,
  libp2p/crypto/curve25519,
  libp2p/switch

import metrics except collect

import
  ../node/peer_manager,
  ../common/callbacks,
  ../waku_enr/capabilities,
  ../waku_core/peers,
  ../waku_core/codecs,
  ./common,
  ./waku_peer_record

logScope:
  topics = "waku rendezvous"

type WakuRendezVous* = ref object of GenericRendezVous[WakuPeerRecord]
  peerManager: PeerManager
  clusterId: uint16
  getShards: GetShards
  getCapabilities: GetCapabilities
  getPeerRecord: GetWakuPeerRecord

  registrationInterval: timer.Duration
  periodicRegistrationFut: Future[void]

const MaximumNamespaceLen = 255

const RegisterTimeout = 5.seconds
  ## Limit of one Register exchange, equal to the limit in libp2p `advertise`.

const MaxRegisterResponseLen = 4096

proc discover*(
    self: WakuRendezVous, conn: Connection, d: Discover
) {.async: (raises: [CancelledError, LPStreamError]).} =
  # Override discover method to avoid collect macro generic instantiation issues
  trace "Received Discover", peerId = conn.peerId, ns = d.ns
  await procCall GenericRendezVous[WakuPeerRecord](self).discover(conn, d)

proc abandonDial(dial: Future[Opt[Connection]]) =
  proc closeDialed(_: pointer) {.gcsafe, raises: [].} =
    if dial.completed() and dial.value().isSome():
      asyncSpawn dial.value().get().reset()

  dial.addCallback(closeDialed)
  dial.cancelSoon()

proc sendRegister(
    stream: Connection, request: seq[byte]
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Sends a Register request over `stream`, and then ends the stream.
  var replied = false
  defer:
    if replied:
      await stream.closeWithEofOrReset()
    else:
      await stream.reset()

  try:
    await stream.writeLp(request)
  except LPStreamError as e:
    return err("failed to send rendezvous register request: " & e.msg)

  let buf =
    try:
      await stream.readLp(MaxRegisterResponseLen)
    except LPStreamError as e:
      return err("failed to read rendezvous register response: " & e.msg)

  let msg = Message.decode(buf).valueOr:
    return err("invalid rendezvous register response: " & error)
  if msg.msgType != MessageType.RegisterResponse:
    return err(
      "unexpected rendezvous message type (expected RegisterResponse): " & $msg.msgType
    )
  let response = msg.registerResponse.valueOr:
    return err("missing RegisterResponse payload")
  replied = true

  if response.status != ResponseStatus.Ok:
    let detail =
      if response.text.isSome() and response.text.get().len > 0:
        " (" & response.text.get() & ")"
      else:
        ""
    return err("rendezvous register refused with status: " & $response.status & detail)
  return ok()

proc advertise*(
    self: WakuRendezVous,
    namespace: string,
    peers: seq[PeerId],
    ttl: timer.Duration = self.config.minDuration,
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  trace "Advertising via waku rendezvous",
    namespace = namespace, ttl = ttl, peers = $peers, peerRecord = $self.getPeerRecord()
  let se = SignedPayload[WakuPeerRecord].init(
    self.switch.localPeerInfo.privateKey, self.getPeerRecord()
  ).valueOr:
    return
      err("rendezvous advertisement failed: Failed to sign Waku Peer Record: " & $error)
  let sprBuff = se.encode()

  # Each registration runs over the stream that is dialed here.

  var futs = collect(newSeq):
    for peerId in peers:
      self.peerManager.dialPeer(peerId, $self.codec)

  futs =
    try:
      await allFinished(futs)
    except CancelledError as exc:
      for fut in futs:
        fut.abandonDial()
      raise exc

  let conns = collect(newSeq):
    for fut in futs:
      let catchable = catch:
        fut.read()

      if catchable.isErr():
        debug "Rendezvous dial failed", cause = catchable.error.msg
        continue

      let connOpt = catchable.get()

      let conn = connOpt.valueOr:
        continue

      conn

  if conns.len == 0:
    return err("could not establish any connections to rendezvous peers")

  # TODO: workaround for logos-messaging/logos-delivery#5045 (no nim-libp2p issue yet).
  # Candidate QUIC fix: fcecin/nim-libp2p#18 (mplex still needs `closeWithEOF`).
  # `rdv.advertise` calls `close` before EOF, leaving QUIC and mplex streams open.
  # It gets no peers here, so it only checks the request and saves it in this node.
  # After that fix, only connect to `peers` here, and give them to `advertise`.
  # Then remove `sendRegister` and the streams in `conns`.
  var timed: seq[Future[bool].Raising([CancelledError])]
  try:
    await self.advertise(namespace, ttl, newSeq[PeerId](), sprBuff)

    let
      register = Register(
        ns: namespace, signedPeerRecord: sprBuff, ttl: Opt.some(ttl.seconds.uint64)
      )
      request =
        encode(Message(msgType: MessageType.Register, register: Opt.some(register)))
      registrations = conns.mapIt(it.sendRegister(request))
    timed = registrations.mapIt(it.withTimeout(RegisterTimeout))
    await allFutures(timed)

    for i, registration in registrations:
      if not registration.completed():
        debug "Rendezvous registration timed out",
          peerId = shortLog(conns[i].peerId),
          namespace = namespace,
          timeout = RegisterTimeout
        continue
      registration.value().isOkOr:
        debug "Rendezvous registration failed",
          peerId = shortLog(conns[i].peerId), namespace = namespace, error = error
  except AdvertiseError as e:
    return err("rendezvous advertisement failed: " & e.msg)
  finally:
    # A cancel of `withTimeout` also cancels its registration, which ends its stream.
    await noCancel allFutures(timed.mapIt(it.cancelAndWait()))
    # Only the streams that got no registration are still open here.
    for conn in conns:
      await conn.reset()
  return ok()

proc advertiseAll*(
    self: WakuRendezVous
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  trace "Waku rendezvous advertisements started"

  let rpi = self.peerManager.selectPeer($self.codec).valueOr:
    return err("could not get a peer supporting RendezVousCodec")

  let namespace = computeMixNamespace(self.clusterId)

  # Advertise yourself on that peer
  let res = await self.advertise(namespace, @[rpi.peerId])

  trace "Waku rendezvous advertisements finished"

  return res

proc registerOnce(self: WakuRendezVous) {.async: (raises: [CancelledError]).} =
  (await self.advertiseAll()).isOkOr:
    self.registrationInterval =
      min(self.registrationInterval * 2, MaxRegistrationInterval)
    debug "Waku rendezvous advertisements failed",
      error = error, nextInterval = self.registrationInterval
    return

  self.registrationInterval = DefaultRegistrationInterval

proc periodicRegistration(self: WakuRendezVous) {.async.} =
  debug "Waku rendezvous periodic registration started",
    interval = self.registrationInterval

  while self.started:
    await sleepAsync(self.registrationInterval)
    await self.registerOnce()

proc new*(
    T: type WakuRendezVous,
    switch: Switch,
    peerManager: PeerManager,
    clusterId: uint16,
    getShards: GetShards,
    getCapabilities: GetCapabilities,
    getPeerRecord: GetWakuPeerRecord,
): Result[T, string] {.raises: [].} =
  let rng = newRng()
  let wrv = T(
    rng: rng,
    salt: string.fromBytes(generateBytes(rng, 8)),
    expiredDT: Moment.now() - 1.days,
    sema: newAsyncSemaphore(SemaphoreDefaultSize),
    config: RendezVousConfig(
      minDuration: rendezvous.MinimumAcceptedDuration,
      maxDuration: rendezvous.MaximumDuration,
      minTTL: rendezvous.MinimumAcceptedDuration.seconds.uint64,
      maxTTL: rendezvous.MaximumDuration.seconds.uint64,
    ),
    peerRecordValidator: checkWakuPeerRecord,
  )

  wrv.peerManager = peerManager
  wrv.clusterId = clusterId
  wrv.getShards = getShards
  wrv.getCapabilities = getCapabilities
  wrv.registrationInterval = DefaultRegistrationInterval
  wrv.getPeerRecord = getPeerRecord
  wrv.switch = switch
  wrv.codec = ProtoCodec(WakuRendezVousCodec)

  proc handleStream(
      conn: Connection, proto: ProtoCodec
  ) {.async: (raises: [CancelledError]).} =
    # Set only after a served request, because any other stream is reset at once.
    var eofTimeout = Opt.none(Duration)
    try:
      let
        buf = await conn.readLp(4096)
        msg = Message.decode(buf).tryGet()
      case msg.msgType
      of MessageType.Register:
        #TODO: override this to store peers registered with us in peerstore with their info as well.
        await wrv.register(conn, msg.register.tryGet(), wrv.getPeerRecord())
        eofTimeout = Opt.some(LastMessageEofTimeout)
      of MessageType.RegisterResponse:
        trace "Got an unexpected Register Response", response = msg.registerResponse
      of MessageType.Unregister:
        wrv.unregister(conn, msg.unregister.tryGet())
        # This request has no response, so the peer has nothing left to read.
        eofTimeout = Opt.some(CloseWithEofTimeout)
      of MessageType.Discover:
        await wrv.discover(conn, msg.discover.tryGet())
        eofTimeout = Opt.some(LastMessageEofTimeout)
      of MessageType.DiscoverResponse:
        trace "Got an unexpected Discover Response", response = msg.discoverResponse
    except CancelledError as exc:
      trace "cancelled rendezvous handler"
      raise exc
    except CatchableError as exc:
      trace "exception in rendezvous handler", description = exc.msg
    finally:
      if eofTimeout.isSome():
        await conn.closeWithEofOrReset(eofTimeout.get())
      else:
        await conn.reset()

  wrv.handler = handleStream

  info "Waku rendezvous initialized",
    clusterId = clusterId,
    shards = getShards(),
    capabilities = getCapabilities(),
    wakuPeerRecord = getPeerRecord()

  return ok(wrv)

method start*(self: WakuRendezVous) {.async: (raises: [CancelledError]).} =
  # Start the parent GenericRendezVous (starts the register deletion loop)
  if self.started:
    debug "Waku rendezvous already started"
    return
  await procCall GenericRendezVous[WakuPeerRecord](self).start()
  # start registering forever
  self.registrationInterval = DefaultRegistrationInterval
  self.periodicRegistrationFut = self.periodicRegistration()

  info "Waku rendezvous discovery started"

method stop*(self: WakuRendezVous) {.async: (raises: []).} =
  self.started = false
  if not self.periodicRegistrationFut.isNil():
    await self.periodicRegistrationFut.cancelAndWait()

  # Stop the parent GenericRendezVous (stops the register deletion loop)
  await procCall GenericRendezVous[WakuPeerRecord](self).stop()

  info "Waku rendezvous discovery stopped"
