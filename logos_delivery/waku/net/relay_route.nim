{.push raises: [].}

## The parts of a relay route, which is `<relay address>/p2p/<relay>/p2p-circuit`.

import std/sets
import results
import libp2p/[multiaddress, peerid, peerinfo]
import ./net_config

type RelayRoute* = tuple[relay: PeerId, address: MultiAddress]
  ## A relay, and one address of this relay.

func parseRoute(route: MultiAddress): Opt[RelayRoute] =
  ## The two parts of an address that ends in `/p2p/<relay>/p2p-circuit`.
  ## The address of the relay is empty when the route has none.
  let last = route[^1].valueOr:
    return Opt.none(RelayRoute)
  if not CircuitRelay.match(last):
    return Opt.none(RelayRoute)
  let relayAddress = route[0 .. ^2].valueOr:
    return Opt.none(RelayRoute)
  let (relay, address) = relayAddress.parseFullAddress().valueOr:
    return Opt.none(RelayRoute)
  return Opt.some((relay: relay, address: address))

func relayPeerId(route: MultiAddress): Opt[PeerId] =
  let (relay, _) = ?route.parseRoute()
  return Opt.some(relay)

func relayOf*(address: MultiAddress): Opt[PeerId] =
  ## The relay of a route, which can also end with the peer ID of its destination.
  return address.stripPeerId().relayPeerId()

func splitRelayRoute*(route: MultiAddress): Opt[RelayRoute] =
  ## The two parts of a route over one relay.
  ## None when no peer can dial the address of that relay.
  let (relay, address) = ?route.parseRoute()
  # This also refuses an empty address, and the address of a second relay.
  if not address.isDialableTransport():
    return Opt.none(RelayRoute)
  return Opt.some((relay: relay, address: address))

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

func routesOver*(
    addresses: openArray[MultiAddress], relays: openArray[PeerId]
): seq[MultiAddress] =
  ## The routes of `addresses` that go over one of `relays`, in their order.
  var routes: seq[MultiAddress]
  for ma in addresses:
    let relay = ma.relayPeerId().valueOr:
      continue
    if relay in relays:
      routes.add(ma)
  return routes

{.pop.}
