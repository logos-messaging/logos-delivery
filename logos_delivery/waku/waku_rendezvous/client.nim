{.push raises: [].}

import
  std/[sequtils, tables],
  results,
  chronos,
  chronicles,
  libp2p/protocols/rendezvous,
  libp2p/protocols/rendezvous/protobuf,
  libp2p_mix/mix_protocol,
  libp2p/crypto/curve25519,
  libp2p/switch

import metrics except collect

import
  logos_delivery/waku/discovery/delivery_advert,
  logos_delivery/waku/discovery/peer_discovery_interface,
  logos_delivery/waku/node/peer_manager,
  logos_delivery/waku/waku_core/peers,
  logos_delivery/waku/waku_core/codecs,
  ./common,
  ./waku_peer_record

logScope:
  topics = "waku rendezvous client"

declarePublicCounter logos_delivery_rendezvous_peer_found,
  "total number of peers found via rendezvous"

type WakuRendezVousClient* = ref object
  switch: Switch
  peerManager: PeerManager
  clusterId: uint16
  requestInterval: timer.Duration
  periodicRequestFut: Future[void]
  # Internal rendezvous instance that holds the cookies and the config of requests
  rdv: GenericRendezVous[WakuPeerRecord]

const MaxSimultanesousAdvertisements = 5
const RendezVousLookupInterval = 10.seconds

const DiscoverTimeout = 5.seconds
  ## Limit of one lookup, from the dial to the end of the stream.

const
  # These limits are equal to the limits in libp2p `request`.
  MaxNamespaceLen = 255
  MaxDiscoverResponseLen = 1 shl 22
  MaxCookieLen = 999

func checkRequest(namespace: string, limit: int): Result[void, string] =
  if limit notin 1 .. DiscoverLimit:
    return err("limit " & $limit & " out of range 1.." & $DiscoverLimit)
  if namespace.len notin 1 .. MaxNamespaceLen:
    return
      err("namespace length " & $namespace.len & " out of range 1.." & $MaxNamespaceLen)
  return ok()

proc newestRecords(
    registrations: openArray[Register], limit: int, maxTTL: uint64
): seq[WakuPeerRecord] =
  ## Returns the newest record of each peer, from the first `limit` valid registrations.
  var
    newest: Table[PeerId, tuple[record: WakuPeerRecord, ttl: uint64]]
    remaining = limit
  for registration in registrations:
    if remaining <= 0:
      break
    let ttl = registration.ttl.valueOr:
      continue
    if ttl > maxTTL:
      continue
    let record = SignedPayload[WakuPeerRecord].decode(registration.signedPeerRecord).valueOr:
      continue
    newest.withValue(record.data.peerId, saved):
      if (saved.record.seqNo, saved.ttl) < (record.data.seqNo, ttl):
        saved[] = (record.data, ttl)
    do:
      newest[record.data.peerId] = (record.data, ttl)
    remaining.dec()
  return newest.values.toSeq().mapIt(it.record)

proc dialDiscoverStream(
    self: WakuRendezVousClient, peerId: PeerId
): Future[Result[Connection, string]] {.async: (raises: [CancelledError]).} =
  let dialed =
    try:
      await self.peerManager.dialPeer(peerId, WakuRendezVousCodec)
    except CancelledError as e:
      raise e
    except CatchableError as e:
      return err("could not dial rendezvous peer " & shortLog(peerId) & ": " & e.msg)
  let stream = dialed.valueOr:
    return err("could not dial rendezvous peer: " & shortLog(peerId))
  return ok(stream)

proc encodeDiscoverRequest(
    self: WakuRendezVousClient, peerId: PeerId, namespace: string, limit: int
): seq[byte] =
  var discover = Discover(ns: Opt.some(namespace), limit: Opt.some(limit.uint64))
  self.rdv.cookiesSaved.withValue(peerId, cookies):
    cookies[].withValue(namespace, cookie):
      discover.cookie = Opt.some(cookie[])
  return encode(Message(msgType: MessageType.Discover, discover: Opt.some(discover)))

proc exchangeDiscover(
    stream: Connection, request: seq[byte]
): Future[Result[seq[byte], string]] {.async: (raises: [CancelledError]).} =
  try:
    await stream.writeLp(request)
  except LPStreamError as e:
    return err(
      "failed to send rendezvous discover request to peer " & shortLog(stream.peerId) &
        ": " & e.msg
    )

  try:
    return ok(await stream.readLp(MaxDiscoverResponseLen))
  except LPStreamError as e:
    return err(
      "failed to read rendezvous discover response from peer " & shortLog(stream.peerId) &
        ": " & e.msg
    )

proc decodeDiscoverResponse(buf: seq[byte]): Result[DiscoverResponse, string] =
  let msg = Message.decode(buf).valueOr:
    return err(error)
  if msg.msgType != MessageType.DiscoverResponse:
    return err("unexpected message type (expected DiscoverResponse): " & $msg.msgType)
  let response = msg.discoverResponse.valueOr:
    return err("missing DiscoverResponse payload")
  return ok(response)

proc saveDiscoverCookie(
    self: WakuRendezVousClient,
    peerId: PeerId,
    namespace: string,
    cookie: Opt[seq[byte]],
) =
  # The peer sends only newer registrations to a lookup that has its last cookie.
  if cookie.isSome() and cookie.get().len <= MaxCookieLen:
    self.rdv.cookiesSaved.mgetOrPut(peerId, initTable[string, seq[byte]]())[namespace] =
      cookie.get()

# TODO: workaround for logos-messaging/logos-delivery#5045 (no nim-libp2p issue yet).
# Candidate QUIC fix: fcecin/nim-libp2p#18 (mplex still needs `closeWithEOF`).
# `rdv.request` calls `close` before reading EOF, leaving QUIC and mplex streams open.
# So this proc does the exchange of `request` with one peer, and ends the stream itself.
# After that fix, call `request` of `rdv` in this proc, and remove the helpers above.
proc requestDiscover(
    self: WakuRendezVousClient, peerId: PeerId, namespace: string, limit: int
): Future[Result[seq[WakuPeerRecord], string]] {.async: (raises: [CancelledError]).} =
  ## Asks `peerId` for at most `limit` records that it has in `namespace`.
  checkRequest(namespace, limit).isOkOr:
    return err(
      "invalid rendezvous discover request for peer " & shortLog(peerId) & ": " & error
    )

  let stream = (await self.dialDiscoverStream(peerId)).valueOr:
    return err(error)

  var replied = false
  defer:
    if replied:
      await stream.closeWithEofOrReset()
    else:
      await stream.reset()

  let request = self.encodeDiscoverRequest(peerId, namespace, limit)
  let buf = (await stream.exchangeDiscover(request)).valueOr:
    return err(error)

  let response = decodeDiscoverResponse(buf).valueOr:
    return err(
      "invalid rendezvous discover response from peer " & shortLog(peerId) & ": " & error
    )
  replied = true

  if response.status != ResponseStatus.Ok:
    let detail =
      if response.text.isSome() and response.text.get().len > 0:
        " (" & response.text.get() & ")"
      else:
        ""
    return err(
      "rendezvous discover to peer " & shortLog(peerId) & " in namespace " & namespace &
        " refused with status: " & $response.status & detail
    )
  self.saveDiscoverCookie(peerId, namespace, response.cookie)
  return ok(newestRecords(response.registrations, limit, self.rdv.config.maxTTL))

proc mixPubKeyFromHex*(mixKey: string): Opt[Curve25519Key] =
  ## `fromHex` may return any length; `intoCurve25519Key` asserts on size.
  let mixKeyBytes = fromHex(mixKey)
  if mixKeyBytes.len != Curve25519KeySize:
    return Opt.none(Curve25519Key)
  Opt.some(intoCurve25519Key(mixKeyBytes))

proc requestAll*(
    self: WakuRendezVousClient
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  trace "Waku rendezvous client requests started"

  let namespace = computeMixNamespace(self.clusterId)

  # Get a random WakuRDV peer
  let rpi = self.peerManager.selectPeer(WakuRendezVousCodec).valueOr:
    return err(
      "could not get a peer supporting " & WakuRendezVousCodec & " for namespace: " &
        namespace
    )

  let lookup = self.requestDiscover(rpi.peerId, namespace, PeersRequestedCount)
  let records =
    try:
      (await lookup.wait(DiscoverTimeout)).valueOr:
        return err(error)
    except AsyncTimeoutError:
      return err(
        "rendezvous discover to peer " & shortLog(rpi.peerId) & " in namespace " &
          namespace & " timed out after: " & $DiscoverTimeout
      )

  trace "Waku rendezvous client request got peers", count = records.len
  for record in records:
    if not self.switch.peerStore.peerExists(record.peerId):
      logos_delivery_rendezvous_peer_found.inc()
    if record.peerId == self.switch.peerInfo.peerId:
      continue
    # A stale registration must not replace the addresses of a newer Mix hop.
    if record.seqNo < self.switch.peerStore[MixRecordSeqBook][record.peerId]:
      continue
    let newestAddresses = max(
      self.switch.peerStore[MixRecordSeqBook][record.peerId],
      self.switch.peerStore[ServiceRecordSeqBook][record.peerId],
    )
    # Build the `services` input Kademlia passes to `evaluateMixHopEligibility`.
    # A legacy record supplies addresses without a delivery advert, so Mix ignores it.
    var services: seq[DiscoveredService]
    if record.deliveryAdvert.len > 0:
      services.add(
        DiscoveredService(id: LogosDeliveryServiceId, data: record.deliveryAdvert)
      )
    let key = mixPubKeyFromHex(record.mixKey)
    if key.isSome():
      services.add(DiscoveredService(id: MixProtocolID, data: @(key.get())))

    let
      eligibility = evaluateMixHopEligibility(services, self.clusterId)
      sameCluster = advertisedServing(services, self.clusterId).isOk()
    discard self.switch.peerStore.observeMixRecord(
      record.peerId, record.seqNo, eligibility, sameCluster
    )
    if sameCluster:
      var peerInfo = RemotePeerInfo.init(record.peerId, record.addresses)
      if record.seqNo <= newestAddresses:
        let known = self.switch.peerStore[AddressBook][record.peerId]
        if known.len > 0:
          peerInfo.addrs = known
      self.peerManager.addPeer(peerInfo)

  trace "Waku rendezvous client request finished"

  return ok()

proc periodicRequests(self: WakuRendezVousClient) {.async.} =
  debug "Waku rendezvous periodic requests started", interval = self.requestInterval

  # infinite loop
  while true:
    await sleepAsync(self.requestInterval)

    (await self.requestAll()).isOkOr:
      debug "Waku rendezvous requests failed", error = error

    # Exponential backoff

#[    TODO: Reevaluate for mix, maybe be aggresive in the start until a sizeable pool is built and then backoff
    self.requestInterval += self.requestInterval

    if self.requestInterval >= 1.days:
      break ]#

proc new*(
    T: type WakuRendezVousClient,
    switch: Switch,
    peerManager: PeerManager,
    clusterId: uint16,
): Result[T, string] {.raises: [].} =
  # Create a minimal GenericRendezVous instance for client-side requests
  # We don't need the full server functionality, just the cookies and the config
  let rng = newRng()
  let rdv = GenericRendezVous[WakuPeerRecord](
    switch: switch,
    rng: rng,
    sema: newAsyncSemaphore(MaxSimultanesousAdvertisements),
    config: RendezVousConfig(
      minDuration: rendezvous.MinimumAcceptedDuration,
      maxDuration: rendezvous.MaximumDuration,
      minTTL: rendezvous.MinimumAcceptedDuration.seconds.uint64,
      maxTTL: rendezvous.MaximumDuration.seconds.uint64,
    ),
    peers: @[], # Will be populated from selectPeer calls
    cookiesSaved: initTable[PeerId, Table[string, seq[byte]]](),
    peerRecordValidator: checkWakuPeerRecord,
  )

  # Set codec separately as it's inherited from LPProtocol
  rdv.codec = WakuRendezVousCodec

  let client = T(
    switch: switch,
    peerManager: peerManager,
    clusterId: clusterId,
    requestInterval: RendezVousLookupInterval,
    rdv: rdv,
  )

  info "Waku rendezvous client initialized", clusterId = clusterId

  return ok(client)

proc start*(self: WakuRendezVousClient) {.async: (raises: []).} =
  self.periodicRequestFut = self.periodicRequests()
  info "Waku rendezvous client started"

proc isRunning*(self: WakuRendezVousClient): bool =
  not self.periodicRequestFut.isNil() and not self.periodicRequestFut.finished()

proc stopWait*(self: WakuRendezVousClient) {.async: (raises: []).} =
  if not self.periodicRequestFut.isNil():
    await self.periodicRequestFut.cancelAndWait()

  info "Waku rendezvous client stopped"
