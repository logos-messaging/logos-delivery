{.push raises: [].}

## The `/logos/delivery` advert: payload layout, encoding, decoding, and what a
## record must show before its peer counts as a mix node.
##
## A leaf module: `waku_kademlia` reads adverts and is imported by `waku_conf`,
## which `self_advertisement` imports.

import std/base64
import results, chronicles, stew/[bitops2, endians2]
import libp2p/crypto/curve25519
import libp2p_mix/mix_protocol
import
  logos_delivery/waku/discovery/peer_discovery_interface,
  logos_delivery/waku/waku_enr/capabilities

const
  MaxAdvertLen* = 32
    ## libp2p rejects a ServiceInfo `data` above `MaxServiceDataSize`.
    ## Base64 of 24 raw bytes is 32 chars, unpadded.

  AdvertFormatVersion* = 1'u8
    ## Bumped whenever the layout changes, so a reader can refuse a payload it
    ## does not understand instead of misreading it.

  AdvertHeaderLen* = 4
    ## [0] format version, [1..2] cluster id, [3] capabilities bitfield. The
    ## shard bitmap follows. See `encodeDeliveryAdvert`.

  MaxRawLen = 24 ## Raw byte budget that fits inside `MaxAdvertLen` base64 chars.

  MaxShardBitmapLen* = MaxRawLen - AdvertHeaderLen
    ## 20 bytes, so shards 0..159 are representable. Higher indices are dropped
    ## rather than silently aliased onto a lower bit, which would advertise
    ## membership of a shard we are not on.

proc encodeDeliveryAdvert*(
    clusterId: uint16,
    capabilities: CapabilitiesBitfield,
    shards: openArray[uint16] = [],
): seq[byte] =
  ## Encode the supplied capabilities and shards. Rendezvous supplies Relay
  ## and Mix flags only and leaves `shards` empty.
  ##
  ## The payload published alongside the advertisement: base64 of a compact
  ## binary record, at most `MaxAdvertLen` bytes on the wire.
  ##
  ## Layout before encoding, little-endian bit order within each bitmap byte:
  ##
  ##   [0]      format version
  ##   [1..2]   cluster id, big-endian uint16
  ##   [3]      capabilities bitfield
  ##   [4..]    shard bitmap, one bit per shard, only as long as it needs to be
  ##
  ## Everything a peer needs in order to decide whether to dial us: which
  ## network, what we serve, which shards we are on. `cluster` travels with
  ## `shards` because a shard index is meaningless without it. Capabilities
  ## travel as the bitfield rather than as protocol id strings -- the same
  ## information, one byte instead of roughly a hundred. The node's version
  ## string used to be included and is not: it is the single largest field, it
  ## is not a selection criterion, and it does not fit the budget.
  ##
  ## Base64 rather than the raw bytes, even though the plugin ABI carries
  ## `data` as a length-counted byte array and the in-process backend would
  ## take binary happily. The plugin-hosted path reaches its provider over
  ## logos-core, whose generated client marshals arguments as JSON strings, and
  ## a JSON string must be valid UTF-8 -- a raw record throws
  ## `type_error.316` there and takes the hosting module down with it.
  ## The two hosts must publish byte-identical payloads to be able to find each
  ## other, so the encoding belongs here, once, rather than on one path only.
  var raw = newSeq[byte](AdvertHeaderLen)
  raw[0] = AdvertFormatVersion
  raw[1] = byte(clusterId shr 8)
  raw[2] = byte(clusterId and 0xff)
  raw[3] = byte(capabilities)

  for shard in shards:
    let idx = int(shard)
    let byteIdx = idx div 8
    if byteIdx >= MaxShardBitmapLen:
      warn "shard index too large to advertise",
        shard = shard, max = MaxShardBitmapLen * 8
      continue
    while raw.len <= AdvertHeaderLen + byteIdx:
      raw.add(0'u8)
    raw[AdvertHeaderLen + byteIdx] =
      raw[AdvertHeaderLen + byteIdx] or byte(1'u8 shl (idx mod 8))

  return cast[seq[byte]](base64.encode(raw))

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
  MixHopEligibilityKind* {.pure.} = enum
    ## What `observeMixRecord` can do with an advert.
    Ignore ## Leave `MixPubKeyBook` and `MixRecordSeqBook` alone.
    Remove ## Delete the key and record `seqNo`.
    Admit ## Store `key` and record `seqNo`.

  MixKeyRevocationReason* {.pure.} = enum
    DifferentCluster
    MissingRelayOrMix

  MixHopEligibility* = object
    ## The decision `evaluateMixHopEligibility` returns for a delivery advert.
    ## `kind` selects the variant.
    ## `Admit` carries a key, and `Remove` carries a reason.
    ## `observeMixRecord` checks `seqNo` before it applies the decision.
    case kind*: MixHopEligibilityKind
    of MixHopEligibilityKind.Admit:
      key*: Curve25519Key
    of MixHopEligibilityKind.Remove:
      reason*: MixKeyRevocationReason
    else:
      discard

func evaluateMixHopEligibility*(
    services: openArray[DiscoveredService], ownClusterId: uint16
): MixHopEligibility =
  ## Evaluate the first readable delivery entry, as `advertisedServing` does.
  ## `observeMixRecord` applies the result in sequence order.
  for service in services:
    if service.id != LogosDeliveryServiceId:
      continue
    let raw = decodedAdvert(service.data).valueOr:
      continue
    let cluster = uint16.fromBytesBE(raw.toOpenArray(1, 2))
    let caps = CapabilitiesBitfield(raw[3])
    if cluster != ownClusterId:
      # Revoke when the advertised cluster differs from `ownClusterId`.
      return MixHopEligibility(
        kind: MixHopEligibilityKind.Remove,
        reason: MixKeyRevocationReason.DifferentCluster,
      )
    if not caps.supportsCapability(Capabilities.Relay) or
        not caps.supportsCapability(Capabilities.Mix):
      # Revoke when the advert omits `Relay` or `Mix`.
      return MixHopEligibility(
        kind: MixHopEligibilityKind.Remove,
        reason: MixKeyRevocationReason.MissingRelayOrMix,
      )

    for entry in services:
      if entry.id == MixProtocolID and entry.data.len == Curve25519KeySize:
        let key = intoCurve25519Key(entry.data)
        if key != default(Curve25519Key):
          # Admit the first non-zero 32-byte key from a `MixProtocolID` entry.
          return MixHopEligibility(kind: MixHopEligibilityKind.Admit, key: key)
    # Keep a stored key when a qualifying advert carries no usable Mix key.
    # A random lookup can return a node's own record without the Mix entry.
    break
  # Ignore records without a readable delivery entry or usable Mix key.
  return MixHopEligibility(kind: MixHopEligibilityKind.Ignore)
