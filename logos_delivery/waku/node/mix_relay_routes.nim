{.push raises: [].}

## The relay routes that can end the Mix replies to a node behind NAT.
##
## Mix encodes only a route over an IPv4 address with TCP or QUIC-v1.
## The relay must have a secp256k1 peer ID.

import std/[net, sequtils]
import results
import
  libp2p/[multiaddress, peerid, switch, wire],
  libp2p/connmanager,
  libp2p/crypto/crypto,
  libp2p/muxers/muxer,
  libp2p/stream/connection
import ../net/[net_config, relay_route], ./circuit_relay_client

func isMixAddress(address: MultiAddress): bool =
  return TCP_IP4.match(address) or QUIC_V1_IP4.match(address)

func isMixRelay(relay: PeerId): bool =
  ## Each node of this project has a secp256k1 peer ID.
  ## A different libp2p relay can have an Ed25519 one, which Mix cannot encode.
  var key: PublicKey
  return relay.extractPublicKey(key) and key.scheme == PKScheme.Secp256k1

func isMixRoute*(route: MultiAddress): bool =
  ## True for a relay route that Mix can encode.
  let (relay, address) = route.splitRelayRoute().valueOr:
    return false
  return relay.isMixRelay() and address.isMixAddress()

func isPublicRoute*(route: MultiAddress): bool =
  let (_, address) = route.splitRelayRoute().valueOr:
    return false
  return address.isPublicRelayAddress()

func normalizeV4Mapped(address: MultiAddress): MultiAddress =
  let ip = address.getIp().valueOr:
    return address
  let unwrapped = ip.unwrapV4Mapped()
  if unwrapped == ip:
    return address
  return address.replaceIp(unwrapped).valueOr(address)

proc tcpAddresses(
    dialed: MultiAddress, relay: PeerId, relayed: openArray[MultiAddress]
): seq[MultiAddress] =
  ## The TCP addresses that `relay` announces for the host of `dialed`.
  let rawHost = dialed.getIp().valueOr:
    return @[]
  let host = rawHost.unwrapV4Mapped()
  if host.family != IpAddressFamily.IPv4:
    return @[]
  var addresses: seq[MultiAddress]
  for route in relayed:
    let (owner, announced) = route.splitRelayRoute().valueOr:
      continue
    if owner != relay:
      continue
    # Only match exact IPv4 TCP on the same host, or plain IPv4-capable DNS TCP.
    let matchesHost =
      if TCP_IP4.match(announced):
        announced.getIp() == Opt.some(host)
      elif TCP_DNS.match(announced) and not DNS6.matchPartial(announced):
        true
      else:
        false
    if not matchesHost:
      continue
    let port = announced.transportPort().valueOr:
      continue
    addresses.add(MultiAddress.init(host, tcpProtocol, port))
  return addresses

# TODO: workaround until nim-libp2p-mix encodes DNS hop addresses.
# A fleet relay announces a DNS name, so the address of the connection replaces it.
# Then drop this proc and use the routes that the relays announce, TCP first.
proc dialedRoutes(
    switch: Switch, relay: PeerId, relayed: openArray[MultiAddress]
): seq[MultiAddress] =
  ## The routes over `relay` on the hosts that this node dialed.
  ## A reply has one route, and the Mix node that dials it can run without QUIC.
  ## Thus a TCP address of the relay comes before the address of a QUIC connection.
  let circuit = MultiAddress.init("/p2p/" & $relay & "/p2p-circuit").valueOr:
    return @[]
  var routes: seq[MultiAddress]
  for muxer in switch.connManager.getConnections(relay).valueOr(@[]):
    if muxer.connection.transportDir != Direction.Out or muxer.connection.closed():
      continue
    let rawDialed = muxer.connection.observedAddr.valueOr:
      continue
    let dialed = rawDialed.normalizeV4Mapped()
    let addresses =
      if dialed.isP2pTcpAddress():
        @[dialed]
      else:
        dialed.tcpAddresses(relay, relayed) & dialed
    for address in addresses:
      let route = concat(address, circuit).valueOr:
        continue
      routes.add(route)
  return routes

proc selectMixRoutes*(
    switch: Switch, relayed: openArray[MultiAddress], allowPrivate = false
): seq[MultiAddress] =
  ## The routes over the connected relays of `relayed`, the best one first.
  ## Public addresses come first, because other Mix nodes dial the route.
  ## Non-public routes are dropped unless `allowPrivate` is true.
  ## A host that this node dialed comes before one that a relay only announces.
  let relays = switch.connectedHopRelays(relayed)
  let dialed = relays.mapIt(switch.dialedRoutes(it, relayed)).concat()
  let routes =
    deduplicate((dialed & relayed.routesOver(relays)).filterIt(it.isMixRoute()))
  if not allowPrivate:
    return routes.filterIt(it.isPublicRoute())
  return routes.filterIt(it.isPublicRoute()) & routes.filterIt(not it.isPublicRoute())
