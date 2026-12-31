{.push raises: [].}

## Advertising this node on the kademlia service-discovery network.
##
## Every participating node registers interest in `/logos/delivery`, and a node
## that serves anything (relay, store, filter, lightpush) also advertises
## itself under it. That gives the network one place to look for its own
## members, instead of each node only being findable through whichever
## protocol-specific service it happens to run.
##
## Which backends take part is decided by what they declare, not by naming
## them: a backend receives this only if its `keyKinds` includes `service`. That is
## true of both kademlia hosts -- in-process and plugin -- and false of discv5,
## whose advertising means mutating our own ENR and which rejects `service:` keys
## outright.

import std/sequtils
import chronos, chronicles, results
import libp2p/crypto/curve25519
import libp2p_mix/mix_protocol
import
  logos_delivery/waku/discovery/peer_discovery_interface,
  logos_delivery/waku/discovery/self_advert_brokers,
  logos_delivery/waku/discovery/delivery_advert,
  logos_delivery/conf/kernel_conf,
  logos_delivery/waku/waku_enr/capabilities

export delivery_advert, self_advert_brokers

logScope:
  topics = "waku discovery advertise"

const SvcKey = ServiceKeyPrefix & LogosDeliveryServiceId

func advertisesMix*(conf: KernelConf): bool =
  ## A node advertises its mix key only when it mounts mix and relay. Relay is
  ## what Core mode means down here, where the configuration has no mode: an
  ## edge node mounts mix to send through it and is no hop for others.
  conf.protocolsConf.mix.enabled and
    conf.wakuFlags().supportsCapability(Capabilities.Relay)

proc selfAdvertisementData*(conf: KernelConf, shards: seq[uint16]): seq[byte] =
  ## Encode the delivery capabilities for `conf` and the current `shards`.
  ## Clear the Mix flag when `advertisesMix` is false. `assembleAdvert`
  ## also clears the flag if the record has no Mix key.
  var caps = byte(conf.wakuFlags())
  if not conf.advertisesMix():
    caps = caps and not byte(1'u8 shl ord(Capabilities.Mix))
  return
    encodeDeliveryAdvert(conf.networkConf.clusterId, CapabilitiesBitfield(caps), shards)

type SelfAdvert* = object
  ## This node's record as it is advertised: the delivery payload, and the
  ## services listed in the same record.
  data*: Opt[seq[byte]] ## None for a node that serves nothing: it advertises nothing.
  extraServices*: seq[DiscoveredService]

proc deliveryAdvertPart*(conf: KernelConf, shards: seq[uint16]): GetSelfAdvert =
  ## The record's own service. `shards` is what the node is actually subscribed
  ## to -- the caller resolves that, since the configured list is not the same
  ## thing under autosharding.
  GetSelfAdvert(
    service: DiscoveredService(
      id: LogosDeliveryServiceId, data: selfAdvertisementData(conf, shards)
    )
  )

func mixAdvertPart*(mixKey: Curve25519Key): GetSelfAdvert =
  ## This node's current mix key, as the `/mix/1.0.0` service of the record.
  GetSelfAdvert(service: DiscoveredService(id: string(MixProtocolID), data: @mixKey))

func assembleAdvert*(parts: openArray[GetSelfAdvert]): Result[SelfAdvert, string] =
  ## The record these parts make. The delivery part is the record: without it
  ## the node advertises nothing, whatever else is provided.
  ##
  ## A mix node lists its mix key in the same record, as the `/mix/1.0.0`
  ## service. Mix is not registered as a service of its own: a registrar makes
  ## a node wait for a second registration, and other nodes find mix nodes among
  ## the delivery nodes they look up anyway.
  ##
  ## The mix part is absent while the node cannot act as a mix node although it
  ## mounts mix: with Mix RLN, while it holds no usable Mix membership and so
  ## cannot prove a hop. The record then claims no Mix. A mix key is listed only
  ## in a record that claims Mix (`advertisesMix`).
  var advert = SelfAdvert()
  for part in parts:
    if part.service.id != LogosDeliveryServiceId:
      advert.extraServices.add(part.service)
    elif advert.data.isSome():
      return err("more than one delivery part")
    else:
      advert.data = Opt.some(part.service.data)
  if advert.data.isNone():
    return ok(SelfAdvert())

  let claimsMix = advertisedCapabilities(advert.data.get())
    .get(CapabilitiesBitfield(0))
    .supportsCapability(Capabilities.Mix)
  var hasMixKey = false
  for service in advert.extraServices:
    if service.id == string(MixProtocolID):
      hasMixKey = true
  if claimsMix and not hasMixKey:
    # Through a local: under refc the result of the call is built in
    # `advert.data`, which is emptied first, and that is the argument too.
    let payload = advert.data.get()
    advert.data = Opt.some(withoutMixClaim(payload))
  elif hasMixKey and not claimsMix:
    var kept: seq[DiscoveredService]
    for service in advert.extraServices:
      if service.id != string(MixProtocolID):
        kept.add(service)
    advert.extraServices = kept
  return ok(advert)

proc advertiseSelf*(
    discoveries: seq[IPeerDiscovery],
    advert: SelfAdvert,
    isCurrent: proc(): bool {.gcsafe, raises: [].} = nil,
): Future[void] {.async: (raises: []).} =
  ## Registers interest in `/logos/delivery` on every service-capable backend,
  ## and advertises `advert` there when the node serves something.
  ##
  ## Once `isCurrent` returns false (the record changed again, or the node is
  ## stopping), the advertisement stops after its current step, so a record that
  ## is no longer current is not published.
  ## See: https://lip.logos.co/anoncomms/raw/mix-key-rotation.html#4-key-publication
  ##
  ## Best-effort per backend: a node whose discovery could not announce it is
  ## degraded, not broken, and the other backends should still get their turn.
  template current(): bool =
    isCurrent.isNil() or isCurrent()

  let serves = advert.data.isSome()
  let data = advert.data.get(@[])
  let extraServices = advert.extraServices

  for discovery in discoveries:
    if not current():
      return
    let info = (await discovery.backendInfo()).valueOr:
      debug "skipping backend with unreadable info", reason = error
      continue

    if ServiceKind notin info.keyKinds:
      continue

    # The record can change while a step runs, and a cancelled step returns an
    # error, so each result is read only while the record is current.
    let registered = await discovery.registerInterest(SvcKey)
    if not current():
      return
    registered.isOkOr:
      warn "could not register interest in the delivery network",
        backend = info.id, reason = error

    if not serves:
      continue

    let advertised = await discovery.startAdvertising(SvcKey, data, extraServices)
    if not current():
      return
    advertised.isOkOr:
      warn "could not advertise this node on the delivery network",
        backend = info.id, reason = error
      continue

    info "advertising this node on the delivery network",
      backend = info.id,
      protocols = advertisedCapabilities(data).get(CapabilitiesBitfield(0)).toCodecs(),
      listed = extraServices.mapIt(it.id)

proc withdrawSelf*(discoveries: seq[IPeerDiscovery]) {.async: (raises: []).} =
  ## Stops advertising this node on every service-capable backend. A backend
  ## keeps the record it was given and publishes it again at the next start,
  ## when the mix key in it may be gone.
  for discovery in discoveries:
    let info = (await discovery.backendInfo()).valueOr:
      debug "skipping backend with unreadable info", reason = error
      continue
    if ServiceKind notin info.keyKinds:
      continue
    (await discovery.stopAdvertising(SvcKey)).isOkOr:
      warn "could not withdraw this node's advertisement",
        backend = info.id, reason = error
