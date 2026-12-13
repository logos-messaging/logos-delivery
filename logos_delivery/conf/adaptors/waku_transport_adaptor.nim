## Transport of the `WakuConf`: endpoint, NAT, websocket, QUIC, and the REST and
## metrics servers.

{.push raises: [].}

import
  results,
  chronos,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p/multiaddress,
  libp2p/peerinfo,
  libp2p/protocols/kademlia/types,
  libp2p/protocols/service_discovery/types as sd_types
import logos_delivery/waku/factory/waku_conf, ../kernel_conf

func optString*(s: string): Opt[string] =
  if s == "":
    return Opt.none(string)
  return Opt.some(s)

func natStrategy(t: TransportConf): Result[NatStrategy, string] =
  case t.nat
  of NatExtIp:
    let ip = t.natExtIp.valueOr:
      return err("NAT strategy extip needs natExtIp")
    return ok(NatStrategy(kind: NatExtIp, extIp: ip))
  of NatNone:
    return ok(NatStrategy(kind: NatNone))
  of NatAny:
    return ok(NatStrategy(kind: NatAny))
  of NatUpnp:
    return ok(NatStrategy(kind: NatUpnp))
  of NatPmp:
    return ok(NatStrategy(kind: NatPmp))

proc endpointConf*(t: TransportConf): Result[EndpointConf, string] =
  var extMultiAddrs: seq[MultiAddress]
  for address in t.extMultiAddrs:
    let ma = MultiAddress.init(address).valueOr:
      return err("Invalid multiaddress provided: " & address)
    extMultiAddrs.add(ma)
  return ok(
    EndpointConf(
      natStrategy: ?natStrategy(t),
      p2pTcpPort: t.tcpPort,
      dns4DomainName: optString(t.dns4DomainName),
      p2pListenAddress: t.address,
      extMultiAddrs: extMultiAddrs,
      extMultiAddrsOnly: t.extMultiAddrsOnly,
    )
  )

func webSocketConf*(t: TransportConf): Result[Opt[waku_conf.WebSocketConf], string] =
  ## Secure websocket turns websocket on.
  let ws = t.websocket
  if not ws.enabled and not ws.secure:
    return ok(Opt.none(waku_conf.WebSocketConf))
  if not ws.secure:
    return ok(
      Opt.some(
        waku_conf.WebSocketConf(
          port: ws.port, secureConf: Opt.none(WebSocketSecureConf)
        )
      )
    )
  if ws.secureKeyPath == "":
    return err("WebSocketSecure enabled but key path is not specified")
  if ws.secureCertPath == "":
    return err("WebSocketSecure enabled but cert path is not specified")
  return ok(
    Opt.some(
      waku_conf.WebSocketConf(
        port: ws.port,
        secureConf: Opt.some(
          WebSocketSecureConf(keyPath: ws.secureKeyPath, certPath: ws.secureCertPath)
        ),
      )
    )
  )

func quicConf*(t: TransportConf): Opt[QuicConf] =
  ## An unset QUIC port follows the TCP port: QUIC is UDP, so they don't clash.
  if not t.quic:
    return Opt.none(QuicConf)
  return Opt.some(QuicConf(port: t.quicPort.get(t.tcpPort)))

func metricsServerConf*(n: NodeConf): Opt[MetricsServerConf] =
  if not n.metrics.enabled:
    return Opt.none(MetricsServerConf)
  return Opt.some(
    MetricsServerConf(httpAddress: n.metrics.address, httpPort: Port(n.metrics.port))
  )

func restServerConf*(n: NodeConf): Result[Opt[RestServerConf], string] =
  let rest = n.rest
  if not rest.enabled:
    return ok(Opt.none(RestServerConf))
  # A capacity of 0 drops every message, and relay cache eviction crashes on it.
  if rest.relayCacheCapacity == 0:
    return err("restServer.relayCacheCapacity must be at least 1")
  if rest.messagingCacheCapacity == 0:
    return err("restServer.messagingCacheCapacity must be at least 1")
  return ok(
    Opt.some(
      RestServerConf(
        allowOrigin: rest.allowOrigin,
        listenAddress: rest.address,
        port: Port(rest.port),
        admin: rest.admin,
        relayCacheCapacity: rest.relayCacheCapacity,
        messagingCacheCapacity: rest.messagingCacheCapacity,
      )
    )
  )

{.pop.}
