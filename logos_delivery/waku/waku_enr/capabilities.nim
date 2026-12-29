{.push raises: [].}

import
  std/[bitops, sequtils, net, tables], results, eth/common/keys, libp2p/crypto/crypto
import ../common/enr, ../waku_core/codecs
import libp2p_mix

const CapabilitiesEnrField* = "waku2"

type
  ## 8-bit flag field to indicate Waku node capabilities.
  ## Only the 4 LSBs are currently defined according
  ## to RFC31 (https://rfc.vac.dev/spec/31/).
  CapabilitiesBitfield* = distinct uint8

  ## See: https://rfc.vac.dev/spec/31/#waku2-enr-key
  ## each enum numbers maps to a bit (where 0 is the LSB)
  Capabilities* {.pure.} = enum
    Relay = 0
    Store = 1
    Filter = 2
    Lightpush = 3
    Sync = 4
    Mix = 5

const capabilityToCodec = {
  Capabilities.Relay: WakuRelayCodec,
  Capabilities.Store: WakuStoreCodec,
  Capabilities.Filter: WakuFilterSubscribeCodec,
  Capabilities.Lightpush: WakuLightPushCodec,
  Capabilities.Sync: WakuReconciliationCodec,
  Capabilities.Mix: string(MixProtocolID),
}.toTable

func init*(
    T: type CapabilitiesBitfield,
    lightpush = false,
    filter = false,
    store = false,
    relay = false,
    sync = false,
    mix = false,
): T =
  ## Creates an waku2 ENR flag bit field according to RFC 31 (https://rfc.vac.dev/spec/31/)
  var bitfield: uint8
  if relay:
    bitfield.setBit(0)
  if store:
    bitfield.setBit(1)
  if filter:
    bitfield.setBit(2)
  if lightpush:
    bitfield.setBit(3)
  if sync:
    bitfield.setBit(4)
  if mix:
    bitfield.setBit(5)
  CapabilitiesBitfield(bitfield)

func init*(T: type CapabilitiesBitfield, caps: varargs[Capabilities]): T =
  ## Creates an waku2 ENR flag bit field according to RFC 31 (https://rfc.vac.dev/spec/31/)
  var bitfield: uint8
  for cap in caps:
    bitfield.setBit(ord(cap))
  CapabilitiesBitfield(bitfield)

converter toCapabilitiesBitfield*(field: uint8): CapabilitiesBitfield =
  CapabilitiesBitfield(field)

proc supportsCapability*(bitfield: CapabilitiesBitfield, cap: Capabilities): bool =
  testBit(bitfield.uint8, ord(cap))

func toCapabilities*(bitfield: CapabilitiesBitfield): seq[Capabilities] =
  toSeq(Capabilities.low .. Capabilities.high).filterIt(
    supportsCapability(bitfield, it)
  )

func toCodecs*(bitfield: CapabilitiesBitfield): seq[string] =
  ## Protocol ids for the capabilities the bitfield carries. Same mapping the
  ## ENR accessors use, reachable without a Record in hand.
  ## `getOrDefault` keeps this non-raising; the table covers every enum value.
  bitfield.toCapabilities().mapIt(capabilityToCodec.getOrDefault(it))

# ENR builder extension

proc withWakuCapabilities*(builder: var EnrBuilder, caps: CapabilitiesBitfield) =
  builder.addFieldPair(CapabilitiesEnrField, @[caps.uint8])

proc withWakuCapabilities*(builder: var EnrBuilder, caps: varargs[Capabilities]) =
  withWakuCapabilities(builder, CapabilitiesBitfield.init(caps))

proc withWakuCapabilities*(builder: var EnrBuilder, caps: openArray[Capabilities]) =
  withWakuCapabilities(builder, CapabilitiesBitfield.init(@caps))

# ENR record accessors (e.g., Record, TypedRecord, etc.)

func waku2*(record: TypedRecord): Opt[CapabilitiesBitfield] =
  let field = record.tryGet(CapabilitiesEnrField, seq[uint8])
  if field.isNone():
    return Opt.none(CapabilitiesBitfield)

  if field.get().len != 1:
    return Opt.none(CapabilitiesBitfield)

  Opt.some(CapabilitiesBitfield(field.get()[0]))

proc supportsCapability*(r: Record, cap: Capabilities): bool =
  let recordRes = r.toTyped().valueOr:
    return false

  let bitfieldOpt = recordRes.waku2
  if bitfieldOpt.isNone():
    return false

  let bitfield = bitfieldOpt.get()
  bitfield.supportsCapability(cap)

proc getCapabilities*(r: Record): seq[Capabilities] =
  let recordRes = r.toTyped().valueOr:
    return @[]

  let bitfieldOpt = recordRes.waku2
  if bitfieldOpt.isNone():
    return @[]

  let bitfield = bitfieldOpt.get()
  bitfield.toCapabilities()

proc getCapabilitiesCodecs*(r: Record): seq[string] {.raises: [ValueError].} =
  let capabilities = r.getCapabilities()
  return capabilities.mapIt(capabilityToCodec[it])

const ServingCapabilities* =
  [Capabilities.Relay, Capabilities.Store, Capabilities.Filter, Capabilities.Lightpush]
  ## What makes a node worth discovering. Relay counts: relay-only nodes still
  ## need to find each other, they just serve the mesh rather than clients.

func isServiceNode*(flags: CapabilitiesBitfield): bool =
  ## A node offering none of these has nothing to advertise -- it is an edge
  ## node that only consumes discovery.
  for cap in ServingCapabilities:
    if flags.supportsCapability(cap):
      return true
  false
