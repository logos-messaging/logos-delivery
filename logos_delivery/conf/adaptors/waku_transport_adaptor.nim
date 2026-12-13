## Transport of the `WakuConf`: endpoint, NAT, websocket, QUIC, and the REST and
## metrics servers.

{.push raises: [].}

import results, libp2p/multiaddress
import logos_delivery/waku/factory/waku_conf, ../kernel_conf

func optString*(s: string): Opt[string] =
  if s == "":
    return Opt.none(string)
  return Opt.some(s)

proc endpointConf*(t: TransportConf): Result[EndpointConf, string] =
  var extMultiAddrs: seq[MultiAddress]
  for address in t.extMultiAddrs:
    let ma = MultiAddress.init(address).valueOr:
      return err("Invalid multiaddress provided: " & address)
    extMultiAddrs.add(ma)
  return ok(
    EndpointConf(
      natStrategy: t.nat,
      p2pTcpPort: t.tcpPort,
      dns4DomainName: optString(t.dns4DomainName),
      p2pListenAddress: t.address,
      extMultiAddrs: extMultiAddrs,
      extMultiAddrsOnly: t.extMultiAddrsOnly,
    )
  )

func quicConf*(t: TransportConf): Opt[QuicConf] =
  ## An unset QUIC port follows the TCP port: QUIC is UDP, so they don't clash.
  if not t.quic:
    return Opt.none(QuicConf)
  return Opt.some(QuicConf(port: t.quicPort.get(t.tcpPort)))

{.pop.}
