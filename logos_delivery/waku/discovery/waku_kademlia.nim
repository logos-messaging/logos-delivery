{.push raises: [].}

import std/[sequtils, sets, tables]
import
  chronos,
  chronicles,
  results,
  libp2p/[peerid, multiaddress, switch, extended_peer_record],
  libp2p/crypto/crypto,
  libp2p/crypto/rng,
  libp2p/protocols/service_discovery,
  libp2p/protocols/service_discovery/types,
  libp2p/protocols/kademlia/types,
  libp2p/protocols/kademlia/key_value,
  libp2p_mix/mix_protocol,
  brokers/broker_context

import
  logos_delivery/waku/waku_core,
  logos_delivery/waku/node/peer_manager,
  logos_delivery/waku/discovery/delivery_advert,
  logos_delivery/waku/discovery/peer_discovery_interface,
  logos_delivery/waku/api/events/discovery_events

# `WakuKademlia.new` is generic, so `ServiceDiscovery.new` instantiates in the
# caller, which needs `hash`/`==` of the distinct kademlia `Key` in scope.
export key_value.hash, key_value.`==`

logScope:
  topics = "waku service discovery"

const
  DefaultServiceDiscoveryInterval* = chronos.seconds(60)
  DefaultRandomDiscoveryInterval* = chronos.seconds(60)

type AdvertisedService = object
  info: ServiceInfo
  signedRecord: Opt[seq[byte]]
    ## The record this node signed, published as it is. None for a service of
    ## `KademliaDiscoveryConf.servicesToAdvertise`: libp2p builds and signs
    ## the record.

type GetDiscoveryAddresses* = proc(): seq[MultiAddress] {.gcsafe, raises: [].}

type WakuKademlia* = ref object
  protocol*: ServiceDiscovery
  getDiscoveryAddresses: GetDiscoveryAddresses
    ## The addresses that the node publishes.
    ## Nil means the addresses of the switch.
  brokerCtx*: BrokerContext
    ## The node's context (globalBrokerContext() at construction), where
    ## PeersDiscoveredEvent is emitted.
  peerManager: PeerManager
  randomLookupLoop: Future[void]
  serviceLookupLoop: Future[void]
  randomLookupInterval: Duration
  serviceLookupInterval: Duration
  servicesToDiscover: HashSet[string]
  ownClusterId: uint16
    ## The records of other clusters are refused, see `advertisedServing`.
  servicesToAdvertise: Table[string, AdvertisedService]
    ## Keyed by service id: libp2p keeps one record per service. In production
    ## the only key is `/logos/delivery`, whose record also lists the mix key.
    ## `start` advertises them and `stop` stops advertising them, so a restart
    ## advertises them again.

type KademliaDiscoveryConf* = object
  clusterId*: uint16 ## This node's cluster.
  bootstrapNodes*: seq[(PeerId, seq[MultiAddress])]
  servicesToAdvertise*: HashSet[ServiceInfo]
  servicesToDiscover*: HashSet[string]
  randomLookupInterval*: Duration
  serviceLookupInterval*: Duration
  kadDhtConfig*: KadDHTConfig
  discoConfig*: ServiceDiscoveryConfig
  clientMode*: bool
  xprPublishing*: bool

func discoveredServices(record: ExtendedPeerRecord): seq[DiscoveredService] =
  record.services.mapIt(DiscoveredService(id: it.id, data: it.data.get(@[])))

proc remotePeerInfoFrom*(
    record: ExtendedPeerRecord, ownClusterId: uint16
): Opt[RemotePeerInfo] =
  ## The codecs and shards the record's delivery payload claims are stored
  ## with the peer, see `advertisedServing`.
  ## A record of another cluster gives none.
  if record.addresses.len == 0:
    trace "Missing addresses", peerId = record.peerId
    return Opt.none(RemotePeerInfo)

  let addrs = record.addresses.mapIt(it.address)
  if addrs.len == 0:
    trace "No dialable addresses", peerId = record.peerId
    return Opt.none(RemotePeerInfo)

  let (codecs, shards) = advertisedServing(record.discoveredServices(), ownClusterId).valueOr:
    debug "Discarding discovered peer", peerId = $record.peerId, error = error
    return Opt.none(RemotePeerInfo)
  let protocols = deduplicate(record.services.mapIt(it.id) & codecs)

  return Opt.some(
    RemotePeerInfo.init(
      record.peerId,
      addrs = addrs,
      protocols = protocols,
      advertisedShards = shards,
      origin = PeerOrigin.Kademlia,
    )
  )

proc processRecords*(
    self: WakuKademlia, records: seq[ExtendedPeerRecord], source: string
): seq[RemotePeerInfo] =
  ## Call `observeMixRecord` before `addPeer`. A foreign-cluster record can
  ## revoke an older key even when `remotePeerInfoFrom` returns `None`.
  var discovered: seq[RemotePeerInfo]
  for record in records:
    if record.peerId == self.peerManager.switch.peerInfo.peerId:
      continue
    let
      peerStore = self.peerManager.switch.peerStore
      prevMixSeq = peerStore[MixRecordSeqBook][record.peerId]
      info = remotePeerInfoFrom(record, self.ownClusterId)
      eligibility =
        evaluateMixHopEligibility(record.discoveredServices(), self.ownClusterId)
      key = peerStore.observeMixRecord(
        record.peerId, record.seqNo, eligibility, info.isSome()
      )
    let peerInfo = info.valueOr:
      continue

    peerStore.keepNewerRecord(peerInfo, record.seqNo, Opt.some(prevMixSeq))
    # Preserve the admitted key in the result of lookupServicePeers.
    peerInfo.mixPubKey = key
    self.peerManager.addPeer(peerInfo, PeerOrigin.Kademlia)

    debug "Peer added via service discovery",
      source,
      peerId = $peerInfo.peerId,
      addresses = peerInfo.addrs.mapIt($it),
      protocols = peerInfo.protocols

    discovered.add(peerInfo)

  return discovered

proc lookupServicePeers*(
    self: WakuKademlia, service: string
): Future[Result[seq[RemotePeerInfo], string]] {.async: (raises: []).} =
  if self.protocol.isNil():
    return err("cannot lookup service peers: service discovery not mounted")

  let serviceId = service.hashServiceId()

  let lookupCatch = catch:
    (await self.protocol.lookup(serviceId))

  let lookupResult = lookupCatch.valueOr:
    return err("service peer lookup failed: " & error.msg)

  let advertisements = lookupResult.valueOr:
    return err("service peer lookup failed: " & $lookupResult.error)

  let records = advertisements.mapIt(it.data)

  let discovered = self.processRecords(records, "service lookup")

  debug "Service lookup complete", service, found = discovered.len

  return ok(discovered)

proc runRandomLookupLoop(self: WakuKademlia) {.async: (raises: [CancelledError]).} =
  debug "Periodic random lookup started", interval = $self.randomLookupInterval

  while true:
    await sleepAsync(self.randomLookupInterval)

    let recordsRes = catch:
      (await self.protocol.lookupRandom())

    let records = recordsRes.valueOr:
      debug "Random lookup failed", error
      continue

    let discovered = self.processRecords(records, "random walk")

    if discovered.len > 0:
      PeersDiscoveredEvent.emit(self.brokerCtx, PeersDiscoveredEvent(peers: discovered))

    debug "Random lookup complete", found = discovered.len

const EagerLookupDelays = [chronos.seconds(2), chronos.seconds(4), chronos.seconds(8)]
  ## Startup schedule for the first service lookups, before the configured
  ## interval takes over. A service routing table is usable a second or three
  ## after its interest is registered -- libp2p bootstraps it as soon as the
  ## table is created -- so a loop that slept a full interval first would
  ## leave a fresh node with no peers for that long, a minute at the default,
  ## even though every lookup it eventually makes comes back populated on the
  ## first try.

proc runServiceLookupLoop(self: WakuKademlia) {.async: (raises: [CancelledError]).} =
  debug "Periodic service lookup started",
    interval = $self.serviceLookupInterval, services = self.servicesToDiscover

  var attempt = 0
  while true:
    let delay =
      if attempt < EagerLookupDelays.len:
        EagerLookupDelays[attempt]
      else:
        self.serviceLookupInterval
    await sleepAsync(delay)

    let futs = self.servicesToDiscover.mapIt(self.lookupServicePeers(it))

    let finishedFuts = await allFinished(futs)

    var discovered: seq[RemotePeerInfo]
    for fut in finishedFuts:
      let catchRes = catch:
        fut.read()

      let res = catchRes.valueOr:
        debug "Service lookup failed", error
        continue

      let peerInfos = res.valueOr:
        debug "Service lookup failed", error
        continue

      for peerInfo in peerInfos:
        discovered.add(peerInfo)

    if discovered.len > 0:
      PeersDiscoveredEvent.emit(self.brokerCtx, PeersDiscoveredEvent(peers: discovered))

    if attempt < EagerLookupDelays.len:
      ## One round that found peers ends the eager phase; an empty or failed
      ## one waits the next, longer delay.
      attempt =
        if discovered.len > 0:
          EagerLookupDelays.len
        else:
          attempt + 1

proc new*(
    T: type WakuKademlia,
    switch: Switch,
    peerManager: PeerManager,
    ownClusterId: uint16,
    bootstrapNodes: seq[(PeerId, seq[MultiAddress])],
    servicesToAdvertise: HashSet[ServiceInfo],
    servicesToDiscover: HashSet[string],
    randomLookupInterval: Duration = DefaultRandomDiscoveryInterval,
    serviceLookupInterval: Duration = DefaultServiceDiscoveryInterval,
    rng: Rng,
    kadDhtConfig: KadDHTConfig = KadDHTConfig.new(),
    discoConfig: ServiceDiscoveryConfig = ServiceDiscoveryConfig.new(),
    clientMode: bool = false,
    xprPublishing: bool = true,
    getDiscoveryAddresses: GetDiscoveryAddresses = nil,
): Result[T, string] =
  if bootstrapNodes.len == 0:
    debug "Creating service discovery as seed node (no bootstrap nodes)"

  ## `start` advertises the configured services, once the addresses are committed.
  let protocol = ServiceDiscovery.new(
    switch,
    bootstrapNodes = bootstrapNodes,
    config = kadDhtConfig,
    rng = rng,
    client = clientMode,
    services = @[],
    discoConfig = discoConfig,
    xprPublishing = xprPublishing,
  )

  let self = WakuKademlia(
    protocol: protocol,
    getDiscoveryAddresses: getDiscoveryAddresses,
    brokerCtx: globalBrokerContext(),
    peerManager: peerManager,
    randomLookupInterval: randomLookupInterval,
    serviceLookupInterval: serviceLookupInterval,
    servicesToDiscover: servicesToDiscover,
    ownClusterId: ownClusterId,
  )
  for service in servicesToAdvertise:
    self.servicesToAdvertise[service.id] =
      AdvertisedService(info: service, signedRecord: Opt.none(seq[byte]))

  return ok(self)

proc advertiseServices(self: WakuKademlia) =
  ## Advertises the services not advertised yet. A failure keeps the service.
  ## libp2p republishes the self record for each service that it adds.
  for advertised in self.servicesToAdvertise.values:
    let service = advertised.info
    if service in self.protocol.services:
      continue
    self.protocol.startAdvertising(service, advertised.signedRecord).isOkOr:
      notice "Failed to advertise configured service",
        service = service.id, error = error

proc start*(self: WakuKademlia) {.async: (raises: []).} =
  for serviceId in self.servicesToDiscover:
    discard self.protocol.registerInterest(serviceId)

  ## Runs after switch.start, so the record has the announced addresses.
  self.advertiseServices()

  ## A zero interval disables the random walk; it is the default. The walk
  ## returns the self-published records of the DHT peers it meets, so it
  ## finds delivery nodes only where they run the DHT themselves.
  if self.randomLookupInterval > ZeroDuration:
    if self.randomLookupLoop.isNil():
      self.randomLookupLoop = self.runRandomLookupLoop()
  else:
    info "Random kademlia lookups disabled"

  if self.serviceLookupLoop.isNil():
    self.serviceLookupLoop = self.runServiceLookupLoop()

  info "Kademlia discovery started"

const LoopStopGrace = chronos.seconds(5)

proc stopLoop(loop: Future[void], name: string) {.async: (raises: []).} =
  ## Bounded on purpose: a cancelled nim-libp2p lookup waits out its
  ## in-flight requests under `noCancel`, and a request to a peer that is
  ## going away with us can outlast the whole shutdown. The bound sits on an
  ## independent `join`: `withTimeout` cancels what it wraps and waits for
  ## that cancellation to finish, so wrapping the loop itself would block on
  ## the same `noCancel` section.
  loop.cancelSoon()
  let stopped =
    try:
      await loop.join().withTimeout(LoopStopGrace)
    except CancelledError:
      false
  if not stopped:
    warn "kademlia lookup loop did not stop in time, leaving it behind", loop = name

proc stop*(self: WakuKademlia) {.async: (raises: []).} =
  if not self.serviceLookupLoop.isNil():
    await stopLoop(self.serviceLookupLoop, "service lookup")
    self.serviceLookupLoop = nil

  if not self.randomLookupLoop.isNil():
    await stopLoop(self.randomLookupLoop, "random lookup")
    self.randomLookupLoop = nil

  ## Stopped services stay marked as provided upstream and a restart rejects
  ## them, so stop advertising them here. noCancel: a cancelled stop must finish.
  for serviceId in self.servicesToAdvertise.keys.toSeq():
    await noCancel self.protocol.stopAdvertising(serviceId)

  info "Kademlia discovery stopped"

func ownClusterId*(self: WakuKademlia): uint16 =
  self.ownClusterId

proc discoveryAddresses*(self: WakuKademlia): seq[MultiAddress] =
  ## The addresses for the records that this node signs.
  if self.getDiscoveryAddresses.isNil():
    return self.protocol.switch.peerInfo.addrs
  return self.getDiscoveryAddresses()

proc addServiceToDiscover*(self: WakuKademlia, service: string) =
  if not self.servicesToDiscover.containsOrIncl(service):
    discard self.protocol.registerInterest(service)
    debug "Added service to discover", service

proc hasSameContent(signed, other: seq[byte]): bool =
  ## Whether two signed records differ only in their number and their signature.
  ## The number is the time of the signature, so it almost always differs.
  let first = SignedExtendedPeerRecord.decode(signed).valueOr:
    return false
  let second = SignedExtendedPeerRecord.decode(other).valueOr:
    return false
  return
    first.data.peerId == second.data.peerId and
    first.data.addresses.mapIt(it.address) == second.data.addresses.mapIt(it.address) and
    first.data.services == second.data.services

proc addServiceToAdvertise*(
    self: WakuKademlia, service: ServiceInfo, advert: seq[byte]
): Result[void, string] =
  ## `advert` is the signed record to publish verbatim for this service; the
  ## caller signs it, libp2p only registers it. A changed record takes the place
  ## of the one advertised for the service: libp2p 2.5 replaces it in one call,
  ## and keeps it when it refuses the new one. An unchanged record is left
  ## alone, because a new registration waits at the registrars again.
  let wanted = AdvertisedService(info: service, signedRecord: Opt.some(advert))
  let current = self.servicesToAdvertise.getOrDefault(service.id)
  if current.info == service and current.signedRecord.get(@[]).hasSameContent(advert):
    return ok()
  self.protocol.startAdvertising(service, Opt.some(advert)).isOkOr:
    return err("failure in addServiceToAdvertise: " & $error)
  self.servicesToAdvertise[service.id] = wanted
  debug "Added service to advertise", service = service.id
  return ok()

proc removeServiceToDiscover*(self: WakuKademlia, service: string) =
  if not self.servicesToDiscover.missingOrExcl(service):
    self.protocol.unregisterInterest(service)
    debug "Removed service to discover", service

proc removeServiceToAdvertise*(
    self: WakuKademlia, serviceId: string
) {.async: (raises: [CancelledError]).} =
  if serviceId notin self.servicesToAdvertise:
    debug "Service to remove not advertised", service = serviceId
    return
  self.servicesToAdvertise.del(serviceId)
  await self.protocol.stopAdvertising(serviceId)
  debug "Removed service to advertise", service = serviceId
