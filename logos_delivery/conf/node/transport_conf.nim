## How this node is reached: listen address, ports, NAT and announced addresses.

{.push raises: [].}

import std/net, results, libp2p/multiaddress
import logos_delivery/waku/net/[nat_strategy, net_config]
from logos_delivery/waku/factory/waku_conf import EndpointConf, QuicConf, WebSocketConf

export net, nat_strategy, WebSocketConf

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
  circuitRelayClient*: bool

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

proc endpointConf*(self: TransportConf): Result[EndpointConf, string] =
  var extMultiAddrs: seq[MultiAddress]
  for address in self.extMultiAddrs:
    let ma = MultiAddress.init(address).valueOr:
      return err("Invalid multiaddress provided: " & address)
    extMultiAddrs.add(ma)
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

{.pop.}
