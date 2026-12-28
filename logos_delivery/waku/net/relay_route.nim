{.push raises: [].}

## The parts of a relay route, which is `<relay address>/p2p/<relay>/p2p-circuit`.

import std/sets
import results
import libp2p/[multiaddress, peerid, peerinfo]

func relayPeerId(route: MultiAddress): Opt[PeerId] =
  ## The relay of an address that ends in `/p2p/<relay>/p2p-circuit`.
  let last = route[^1].valueOr:
    return Opt.none(PeerId)
  if not CircuitRelay.match(last):
    return Opt.none(PeerId)
  let relayAddress = route[0 .. ^2].valueOr:
    return Opt.none(PeerId)
  let (relay, _) = relayAddress.parseFullAddress().valueOr:
    return Opt.none(PeerId)
  return Opt.some(relay)

func relayOf*(address: MultiAddress): Opt[PeerId] =
  ## The relay of a route, which can also end with the peer ID of its destination.
  return address.stripPeerId().relayPeerId()

func extractRelayPeerIds*(addresses: openArray[MultiAddress]): seq[PeerId] =
  ## The distinct relays of `addresses`, in their order.
  var
    seen: HashSet[PeerId]
    relays: seq[PeerId]
  for ma in addresses:
    let relay = ma.relayPeerId().valueOr:
      continue
    if not seen.containsOrIncl(relay):
      relays.add(relay)
  return relays

{.pop.}
