## How this node is reached: listen address, ports, NAT and announced addresses.

{.push raises: [].}

import
  std/[net, sequtils],
  results,
  chronos,
  libp2p/[multiaddress, wire],
  libp2p/nameresolving/nameresolver
import logos_delivery/waku/net/[nat_strategy, net_config, reachability]
import logos_delivery/waku/waku_enr/capabilities
import logos_delivery/waku/common/system_resolver
import ./[circuit_relay_conf, websocket_conf]

export net, nat_strategy, circuit_relay_conf, websocket_conf
export reachability.ForceReachability

type QuicConf* = object
  port*: Port

type EndpointConf* = object
  natStrategy*: NatStrategy
  p2pTcpPort*: Port
  dns4DomainName*: Opt[string]
  p2pListenAddress*: IpAddress
  extMultiAddrs*: seq[MultiAddress]
  extMultiAddrsOnly*: bool

const DefaultDcutr* = true

type TransportConf* = object
  address*: IpAddress = static parseIpAddress("0.0.0.0")
  tcpPort*: Port = Port(60000)
  quic*: bool = true
  quicPort*: Opt[Port] ## Unset: the TCP port.
  websocket*: Opt[WebSocketConf] ## Unset: no websocket.
  nat*: NatStrategy
  extMultiAddrs*: seq[string]
  extMultiAddrsOnly*: bool ## Announce `extMultiAddrs` only.
  dns4DomainName*: string
  dnsNameServers*: seq[IpAddress] ## Empty: the host's resolver.
  circuitRelayClient*: Opt[bool]
    ## Get reservations on relays while the node is not reachable.
    ## Unset: true for a node that serves peers or uses Mix.
  circuitRelayMaxRelays*: int = DefaultCircuitRelayMaxRelays
    ## The relays that the node has a reservation on at the same time.
  circuitRelayHop*: CircuitRelayHopConf
  dcutr*: bool = DefaultDcutr ## Replace relayed connections with direct ones.
  forceReachability*: Opt[ForceReachability] ## Unset: AutoNAT finds the reachability.

proc validate*(self: TransportConf): Result[void, string] =
  ## --ext-multiaddr-only announces only the --ext-multiaddr list. The list
  ## must exist and every entry needs a real port.
  if not self.extMultiAddrsOnly:
    return ok()
  if self.extMultiAddrs.len == 0:
    return err("ext-multiaddr-only requires at least one ext-multiaddr")
  for address in self.extMultiAddrs:
    let ma = MultiAddress.init(address).valueOr:
      return err("Invalid multiaddress provided: " & address)
    if ma.hasZeroPort():
      return err("ext-multiaddr-only requires concrete ports, got: " & address)
  return ok()

func optString*(s: string): Opt[string] =
  if s == "":
    return Opt.none(string)
  return Opt.some(s)

proc parseExtMultiAddrs(self: TransportConf): Result[seq[MultiAddress], string] =
  var extMultiAddrs: seq[MultiAddress]
  for address in self.extMultiAddrs:
    let ma = MultiAddress.init(address).valueOr:
      return err("Invalid multiaddress provided: " & address)
    extMultiAddrs.add(ma)
  return ok(extMultiAddrs)

proc hasConfiguredExternalAddress*(self: TransportConf): bool =
  ## True when the operator configured a concrete external endpoint.
  if self.nat.kind == NatExtIp and not self.nat.extIp.isWildcard():
    return true
  if self.dns4DomainName != "":
    return true
  let extMultiAddrs = self.parseExtMultiAddrs().valueOr:
    return false
  return extMultiAddrs.anyIt(not it.isCircuitRelayMA() and it.isConcreteEndpoint())

proc endpointConf*(self: TransportConf): Result[EndpointConf, string] =
  let extMultiAddrs = self.parseExtMultiAddrs().valueOr:
    return err("could not parse the announced addresses: " & error)
  return ok(
    EndpointConf(
      natStrategy: self.nat,
      p2pTcpPort: self.tcpPort,
      dns4DomainName: optString(self.dns4DomainName),
      p2pListenAddress: self.address,
      extMultiAddrs: extMultiAddrs,
      extMultiAddrsOnly: self.extMultiAddrsOnly,
    )
  )

func quicConf*(self: TransportConf): Opt[QuicConf] =
  ## An unset QUIC port follows the TCP port: QUIC is UDP, so they don't clash.
  if not self.quic:
    return Opt.none(QuicConf)
  return Opt.some(QuicConf(port: self.quicPort.get(self.tcpPort)))

proc dnsResolve*(
    domain: string, dnsAddrsNameServers: seq[IpAddress]
): Future[Result[string, string]] {.async.} =
  let dnsResolver = newNameResolver(dnsAddrsNameServers)

  # The flag is `--dns4-domain-name`: the answer goes into the ENR's IPv4 field.
  let resolved = await dnsResolver.resolveIp(domain, 0.Port, Domain.AF_INET)

  if resolved.len > 0:
    return ok(resolved[0].host) # Use only first answer
  else:
    return err("Could not resolve IP from DNS: empty response")

proc netConfig*(
    self: TransportConf,
    clusterId: uint16,
    discv5UdpPort: Opt[Port],
    wakuFlags: CapabilitiesBitfield,
): Future[Result[NetConfig, string]] {.async.} =
  ## The addresses this node listens on, announces and puts in its ENR.
  let extMultiAddrs = self.parseExtMultiAddrs().valueOr:
    return err("could not parse the announced addresses: " & error)
  let dns4DomainName = optString(self.dns4DomainName)

  ## Only extip and the dns4 name vouch for an external IP here.
  ## NATService mappings arrive later through the mapper chain.
  var extIp = Opt.none(IpAddress)
  if self.nat.kind == NatExtIp:
    extIp = Opt.some(self.nat.extIp)
  elif dns4DomainName.isSome():
    try:
      let resolved = (await dnsResolve(dns4DomainName.get(), self.dnsNameServers)).valueOr:
        return err("could not resolve the dns4 domain name: " & error)
      extIp = Opt.some(parseIpAddress(resolved))
    except CatchableError:
      return err("could not resolve the dns4 domain name: " & getCurrentExceptionMsg())

  ## With extip or dns4 the operator vouches for the endpoint, so the
  ## external ports are the bind ports.
  let vouched = extIp.isSome()
  let quicPort = self.quicConf().map(
      proc(q: QuicConf): Port =
        q.port
    )
  let wsPort = self.websocket.map(
    proc(ws: WebSocketConf): Port =
      ws.port
  )
  ## Port 0 is a placeholder; the rebuild at start passes the bound port.
  let enrDiscv5UdpPort =
    if discv5UdpPort.get(Port(0)) != Port(0):
      discv5UdpPort
    else:
      Opt.none(Port)

  let netConfig = NetConfig.init(
    clusterId = clusterId,
    bindIp = self.address,
    bindPort = self.tcpPort,
    extIp = extIp,
    extPort = (if vouched: Opt.some(self.tcpPort) else: Opt.none(Port)),
    extMultiAddrs = extMultiAddrs,
    extMultiAddrsOnly = self.extMultiAddrsOnly,
    wsBindPort = wsPort,
    wsEnabled = wsPort.isSome(),
    wssEnabled = self.websocket.isSome() and self.websocket.get().secureConf.isSome(),
    quicBindPort = quicPort,
    quicEnabled = quicPort.isSome(),
    extQuicPort = (if vouched: quicPort else: Opt.none(Port)),
    dns4DomainName = dns4DomainName,
    discv5UdpPort = enrDiscv5UdpPort,
    wakuFlags = Opt.some(wakuFlags),
  ).valueOr:
    return err("invalid network config: " & error)
  return ok(netConfig)

{.pop.}
