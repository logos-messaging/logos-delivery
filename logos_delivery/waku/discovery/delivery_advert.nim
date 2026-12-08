{.push raises: [].}

## The `/logos/delivery` advert as its reader sees it: the layout of the
## payload, and what a record must show before its peer counts as a mix node.
##
## A leaf module: `waku_kademlia` reads adverts and is imported by `waku_conf`,
## which `self_advertisement` (the writer) imports.

import std/base64
import results, chronicles, stew/[bitops2, endians2]
import libp2p/crypto/curve25519
import libp2p_mix/mix_protocol
import
  logos_delivery/waku/discovery/peer_discovery_interface,
  logos_delivery/waku/waku_enr/capabilities

const
  AdvertFormatVersion* = 1'u8
    ## Bumped whenever the layout changes, so a reader can refuse a payload it
    ## does not understand instead of misreading it.

  AdvertHeaderLen* = 4
    ## [0] format version, [1..2] cluster id, [3] capabilities bitfield. The
    ## shard bitmap follows. See `selfAdvertisementData`.

func decodedAdvert(data: openArray[byte]): Result[seq[byte], string] =
  ## The raw bytes of a `/logos/delivery` payload this version reads.
  let raw =
    try:
      cast[seq[byte]](base64.decode(cast[string](@data)))
    except ValueError as exc:
      return err("delivery advert is not base64: " & exc.msg)
  if raw.len < AdvertHeaderLen:
    return err("delivery advert shorter than its header: " & $raw.len)
  if raw[0] != AdvertFormatVersion:
    return err("unsupported delivery advert version: " & $raw[0])
  ok(raw)

func advertisedCapabilities*(
    data: openArray[byte]
): Result[CapabilitiesBitfield, string] =
  ## The capabilities of a `/logos/delivery` payload.
  let raw = decodedAdvert(data).valueOr:
    return err("could not read delivery advert capabilities: " & error)
  ok(CapabilitiesBitfield(raw[3]))

func advertisedShards*(data: openArray[byte]): Result[(uint16, seq[uint16]), string] =
  ## The cluster id and the shards of a `/logos/delivery` payload. Bit `i` of
  ## the bitmap, least significant bit first, is shard `i`.
  let raw = decodedAdvert(data).valueOr:
    return err("could not read delivery advert shards: " & error)
  let cluster = uint16.fromBytesBE(raw.toOpenArray(1, 2))
  var shards: seq[uint16]
  for shard in 0 ..< (raw.len - AdvertHeaderLen) * 8:
    if raw.getBit(AdvertHeaderLen * 8 + shard):
      shards.add(uint16(shard))
  ok((cluster, shards))

proc advertisedServing*(
    services: openArray[DiscoveredService], ownClusterId: uint16
): Result[(seq[string], seq[uint16]), string] =
  ## The protocol codecs and the shards the delivery payload of a record with
  ## these services claims, so that a peer known only from its record can be
  ## selected for a protocol and a shard without being connected first.
  ##
  ## A record of another cluster than this node's (`ownClusterId`) is an
  ## error: its shard indexes mean other shards, and a node disconnects from a
  ## peer of another cluster.
  for service in services:
    if service.id != LogosDeliveryServiceId:
      continue
    let caps = advertisedCapabilities(service.data).valueOr:
      debug "Delivery record claims nothing", reason = error
      continue
    let (cluster, shards) = advertisedShards(service.data).valueOr:
      debug "Delivery record claims nothing", reason = error
      continue
    if cluster != ownClusterId:
      return err("delivery advert of another cluster: " & $cluster)
    return ok((caps.toCodecs(), shards))
  return ok((newSeq[string](), newSeq[uint16]()))

func withoutMixClaim*(data: seq[byte]): seq[byte] =
  ## The `/logos/delivery` payload `data` with the Mix capability cleared.
  ## A payload this version does not read is returned as it is.
  var raw = decodedAdvert(data).valueOr:
    return data
  raw[3] = raw[3] and not byte(1'u8 shl ord(Capabilities.Mix))
  cast[seq[byte]](base64.encode(raw))

type
  MixHopEligibilityKind {.pure.} = enum
    ## What `observeMixRecord` can do with an advert.
    Ignore ## Leave `MixPubKeyBook` and `MixRecordSeqBook` alone.
    Remove ## Delete the key and record `seqNo`.
    Admit ## Store `key` and record `seqNo`.

  MixKeyRevocationReason* {.pure.} = enum
    DifferentCluster
    MissingRelayOrMix

  MixHopEligibility* = object
    ## The decision `evaluateMixHopEligibility` returns for a delivery advert.
    ## `kind` selects the variant. `Admit` carries a key, and `Remove` carries a reason.
    ## `observeMixRecord` checks `seqNo` before it applies the decision.
    case kind: MixHopEligibilityKind
    of MixHopEligibilityKind.Admit:
      key: Curve25519Key
    of MixHopEligibilityKind.Remove:
      reason: MixKeyRevocationReason
    else:
      discard

func evaluateMixHopEligibility*(
    services: openArray[DiscoveredService], ownClusterId: uint16
): MixHopEligibility =
  ## Evaluate the first readable `LogosDeliveryServiceId` entry in `services`,
  ## as `advertisedServing` does. Return `Remove` if its cluster differs from
  ## `ownClusterId` or its capabilities omit `Relay` or `Mix`.
  ##
  ## Return `Admit` with the key from a `MixProtocolID` entry whose data has
  ## `Curve25519KeySize` bytes and differs from the pool's all-zero absent key.
  ## Return `Ignore` if the delivery entry is
  ## unreadable or a qualifying delivery entry has no usable key.
  ## Libp2p can return its node's own record in a random lookup. That record
  ## can carry a delivery entry without the Mix key in the signed service
  ## advert. Keep a stored key in that case.
  ## `observeMixRecord` applies the result in sequence order.
  for service in services:
    if service.id != LogosDeliveryServiceId:
      continue
    let raw = decodedAdvert(service.data).valueOr:
      continue
    let cluster = uint16.fromBytesBE(raw.toOpenArray(1, 2))
    let caps = CapabilitiesBitfield(raw[3])
    if cluster != ownClusterId:
      return MixHopEligibility(
        kind: MixHopEligibilityKind.Remove,
        reason: MixKeyRevocationReason.DifferentCluster,
      )
    if not caps.supportsCapability(Capabilities.Relay) or
        not caps.supportsCapability(Capabilities.Mix):
      return MixHopEligibility(
        kind: MixHopEligibilityKind.Remove,
        reason: MixKeyRevocationReason.MissingRelayOrMix,
      )

    for entry in services:
      if entry.id == MixProtocolID and entry.data.len == Curve25519KeySize:
        let key = intoCurve25519Key(entry.data)
        if key != default(Curve25519Key):
          return MixHopEligibility(kind: MixHopEligibilityKind.Admit, key: key)
    break
  MixHopEligibility(kind: MixHopEligibilityKind.Ignore)

func revokesMixKey*(eligibility: MixHopEligibility): bool =
  eligibility.kind == MixHopEligibilityKind.Remove

func getMixRevocationReason*(
    eligibility: MixHopEligibility
): Opt[MixKeyRevocationReason] =
  if eligibility.revokesMixKey():
    Opt.some(eligibility.reason)
  else:
    Opt.none(MixKeyRevocationReason)

func getEligibleMixKey*(eligibility: MixHopEligibility): Opt[Curve25519Key] =
  ## Return `eligibility.key` for `Admit` and `None` otherwise.
  ## `observeMixRecord` still checks `peerId` and `seqNo` before storing it.
  if eligibility.kind == MixHopEligibilityKind.Admit:
    Opt.some(eligibility.key)
  else:
    Opt.none(Curve25519Key)
