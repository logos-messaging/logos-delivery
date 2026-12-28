{.push raises: [].}

import
  std/[sequtils, net],
  stew/endians2,
  results,
  eth/common/keys,
  libp2p/[multiaddress, multicodec, peerid],
  libp2p/crypto/[crypto, secp]
from libp2p/peerinfo import parseFullAddress
import ../common/enr

const MultiaddrEnrField* = "multiaddrs"

func encodeMultiaddrs*(multiaddrs: seq[MultiAddress]): seq[byte] =
  var buffer = newSeq[byte]()
  for multiaddr in multiaddrs:
    let
      raw = multiaddr.data.buffer # binary encoded multiaddr
      size = raw.len.uint16.toBytes(Endianness.bigEndian)
        # size as Big Endian unsigned 16-bit integer

    buffer.add(concat(@size, raw))

  buffer

func readBytes(
    rawBytes: seq[byte], numBytes: int, pos: var int = 0
): Result[seq[byte], cstring] =
  ## Attempts to read `numBytes` from a sequence, from
  ## position `pos`. Returns the requested slice or
  ## an error if `rawBytes` boundary is exceeded.
  ##
  ## If successful, `pos` is advanced by `numBytes`
  if rawBytes[pos ..^ 1].len() < numBytes:
    return err("insufficient bytes")

  let slicedSeq = rawBytes[pos ..< pos + numBytes]
  pos += numBytes

  return ok(slicedSeq)

func ownPeerId(record: TypedRecord): Opt[PeerId] =
  ## The peer ID of the node that signed the record.
  let rawKey = record.secp256k1.valueOr:
    return Opt.none(PeerId)
  let pubKey = keys.PublicKey.fromRaw(rawKey).valueOr:
    return Opt.none(PeerId)
  let peerId = PeerId.init(
    crypto.PublicKey(scheme: Secp256k1, skkey: secp.SkPublicKey(pubKey))
  ).valueOr:
    return Opt.none(PeerId)
  return Opt.some(peerId)

func restoreCircuitSuffix(multiaddr: MultiAddress, record: TypedRecord): MultiAddress =
  ## RFC 31 stores a relay address as `/ip4/1.2.3.4/tcp/4001/p2p/<relay-id>`.
  ## Appends `/p2p-circuit` to it, and returns every other address unchanged.
  ## An address that ends in the ID of the node itself is a direct address.
  const CircuitCodec = multiCodec("p2p-circuit")
  if multiaddr.len().get(0) < 2 or multiaddr.contains(CircuitCodec).get(true):
    return multiaddr
  let (lastId, _) = multiaddr.parseFullAddress().valueOr:
    return multiaddr
  let ownId = record.ownPeerId().valueOr:
    return multiaddr
  if lastId == ownId:
    return multiaddr
  let suffix = MultiAddress.init(CircuitCodec).valueOr:
    return multiaddr
  return concat(multiaddr, suffix).get(multiaddr)

func decodeMultiaddrs(
    buffer: seq[byte], record: TypedRecord
): EnrResult[seq[MultiAddress]] =
  ## Parses a `multiaddrs` ENR field according to
  ## https://rfc.vac.dev/spec/31/
  var multiaddrs: seq[MultiAddress]

  var pos = 0
  while pos < buffer.len():
    let addrLenRaw = ?readBytes(buffer, 2, pos)
    let addrLen = uint16.fromBytesBE(addrLenRaw)
    if addrLen == 0:
      # Ensure pos always advances and we don't get stuck in infinite loop
      return err("malformed multiaddr field: invalid length")

    let addrRaw = ?readBytes(buffer, addrLen.int, pos)
    let address = MultiAddress.init(addrRaw).valueOr:
      continue # Not a valid multiaddress

    multiaddrs.add(address.restoreCircuitSuffix(record))

  return ok(multiaddrs)

# ENR builder extension
func stripPeerId(multiaddr: MultiAddress): MultiAddress =
  ## The final p2p names the node you reach. This record's key already
  ## does that, so a trailing p2p only spends record bytes:
  ## /ip4/1.2.3.4/tcp/60000/p2p/<own-id> becomes /ip4/1.2.3.4/tcp/60000
  ## /ip4/9.9.9.9/tcp/4001/p2p/<relay-id>/p2p-circuit/p2p/<own-id> becomes
  ## /ip4/9.9.9.9/tcp/4001/p2p/<relay-id>/p2p-circuit
  ## An interior p2p names a relay hop and stays: stripping it leaves a
  ## route with no relay to dial.
  let maLen = multiaddr.len().valueOr:
    return multiaddr
  if maLen < 2:
    return multiaddr

  let last = multiaddr[^1].valueOr:
    return multiaddr
  if last.protoName().get("") != "p2p":
    return multiaddr

  return multiaddr[0 .. ^2].valueOr:
    return multiaddr

func withMultiaddrs*(builder: var EnrBuilder, multiaddrs: seq[MultiAddress]) =
  let multiaddrs = deduplicate(multiaddrs.map(stripPeerId))
  let value = encodeMultiaddrs(multiaddrs)
  builder.addFieldPair(MultiaddrEnrField, value)

func withMultiaddrs*(builder: var EnrBuilder, multiaddrs: varargs[MultiAddress]) =
  withMultiaddrs(builder, @multiaddrs)

# ENR record accessors (e.g., Record, TypedRecord, etc.)

func multiaddrs*(record: TypedRecord): Opt[seq[MultiAddress]] =
  let field = record.tryGet(MultiaddrEnrField, seq[byte])
  if field.isNone():
    return Opt.none(seq[MultiAddress])

  let decodeRes = decodeMultiaddrs(field.get(), record).valueOr:
    return Opt.none(seq[MultiAddress])

  Opt.some(decodeRes)
