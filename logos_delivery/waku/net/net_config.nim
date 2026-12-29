{.push raises: [].}

import std/[sequtils, net], results, stew/endians2
import libp2p/[multiaddress, multicodec, wire]
import ../../waku/waku_core/peers
import ../waku_enr

type NetConfig* = object
  hostAddress*: MultiAddress
  clusterId*: uint16
  wsHostAddress*: Opt[MultiAddress]
  quicHostAddress*: Opt[MultiAddress]
  hostExtAddress*: Opt[MultiAddress]
  wsExtAddress*: Opt[MultiAddress]
  wssEnabled*: bool
  extIp*: Opt[IpAddress]
  extPort*: Opt[Port]
  dns4DomainName*: Opt[string]
  announcedAddresses*: seq[MultiAddress]
  extMultiAddrsOnly*: bool
  extMultiAddrs*: seq[MultiAddress]
  enrMultiAddrs*: seq[MultiAddress]
  enrIp*: Opt[IpAddress]
  enrPort*: Opt[Port]
  discv5UdpPort*: Opt[Port]
  wakuFlags*: Opt[CapabilitiesBitfield]
  bindIp*: IpAddress
  bindPort*: Port

type NetConfigResult* = Result[NetConfig, string]

template ip4TcpEndPoint(address, port): MultiAddress =
  MultiAddress.init(address, tcpProtocol, port)

template dns4Ma(dns4DomainName: string): MultiAddress =
  MultiAddress.init("/dns4/" & dns4DomainName).tryGet()

template tcpPortMa(port: Port): MultiAddress =
  MultiAddress.init("/tcp/" & $port).tryGet()

template dns4TcpEndPoint(dns4DomainName: string, port: Port): MultiAddress =
  dns4Ma(dns4DomainName) & tcpPortMa(port)

template wsFlag(wssEnabled: bool): MultiAddress =
  if wssEnabled:
    MultiAddress.init("/wss").tryGet()
  else:
    MultiAddress.init("/ws").tryGet()

template udpPortMa(port: Port): MultiAddress =
  MultiAddress.init("/udp/" & $port).tryGet()

template quicFlag(): MultiAddress =
  MultiAddress.init("/quic-v1").tryGet()

template ipQuicEndPoint(address: IpAddress, port: Port): MultiAddress =
  MultiAddress.init(address, udpProtocol, port) & quicFlag()

template dns4QuicEndPoint(dns4DomainName: string, port: Port): MultiAddress =
  dns4Ma(dns4DomainName) & udpPortMa(port) & quicFlag()

func transportPort*(ma: MultiAddress): Opt[Port] =
  ## Port of the tcp or udp component, read from its bytes (works for dns hosts).
  for code in [multiCodec("tcp"), multiCodec("udp")]:
    let part = ma[code].valueOr:
      continue
    let portBytes = part.protoArgument().valueOr:
      continue
    if portBytes.len == 2:
      return Opt.some(Port(uint16.fromBytesBE(portBytes)))
  Opt.none(Port)

func hasZeroPort*(ma: MultiAddress): bool =
  ## Port 0 means "the kernel picks a port at bind time".
  let port = ma.transportPort().valueOr:
    return false
  port == Port(0)

func isWildcard*(ip: IpAddress): bool =
  ## The bind-any host, in each of its spellings.
  const Wildcards = [
    static(parseIpAddress("0.0.0.0")),
    static(parseIpAddress("::")),
    static(parseIpAddress("::ffff:0.0.0.0")),
  ]
  return ip in Wildcards

func unwrapV4Mapped*(ip: IpAddress): IpAddress =
  if ip.family != IpAddressFamily.IPv6:
    return ip
  for i in 0 .. 9:
    if ip.address_v6[i] != 0'u8:
      return ip
  if ip.address_v6[10] != 0xff'u8 or ip.address_v6[11] != 0xff'u8:
    return ip
  return IpAddress(
    family: IpAddressFamily.IPv4,
    address_v4:
      [ip.address_v6[12], ip.address_v6[13], ip.address_v6[14], ip.address_v6[15]],
  )

func networkGroup*(ip: IpAddress): string =
  ## One IPv4 address or one IPv6 /56, because one host can hold a full /56.
  let normalized = ip.unwrapV4Mapped()
  if normalized.family == IpAddressFamily.IPv4:
    return $normalized
  var prefix = normalized.address_v6
  for i in 7 ..< 16:
    prefix[i] = 0'u8
  return $IpAddress(family: IpAddressFamily.IPv6, address_v6: prefix) & "/56"

func isWildcardHost*(ma: MultiAddress): bool =
  ## True for a bind-any host.
  let ip = ma.getIp().valueOr:
    return false
  ip.isWildcard()

func isConcreteEndpoint*(ma: MultiAddress): bool =
  if ma.isCircuitRelayMA():
    return true
  if ma.hasZeroPort():
    return false
  let ip = ma.getIp().valueOr:
    return true
  return not ip.isWildcard()

const WireTransport = mapOr(TCP, WebSockets, QUIC_V1)

func isMulticastOrSiteLocal*(ip: IpAddress): bool =
  ## Rejects multicast, reserved, site-local, and IPv4-embedded ranges isGlobal allows.
  let normalized = ip.unwrapV4Mapped()
  if normalized.family == IpAddressFamily.IPv4:
    return (normalized.address_v4[0] and 0xe0'u8) == 0xe0'u8
  let a = normalized.address_v6
  if a[0] == 0xff'u8 or (a[0] == 0xfe'u8 and (a[1] and 0xc0'u8) == 0xc0'u8):
    return true
  if a[0] == 0x20'u8 and a[1] == 0x02'u8:
    # 6to4 (2002::/16) can wrap private IPv4 targets.
    return true
  if a[0] == 0x00'u8 and a[1] == 0x64'u8 and a[2] == 0xff'u8 and a[3] == 0x9b'u8:
    if (a[4] == 0x00'u8 and a[5] == 0x01'u8) or a[4 .. 11].allIt(it == 0'u8):
      # NAT64 (64:ff9b::/96 and 64:ff9b:1::/48) can target private IPv4 hosts.
      return true
  if a[0 .. 7].allIt(it == 0'u8) and a[8] == 0xff'u8 and a[9] == 0xff'u8 and
      a[10] == 0'u8 and a[11] == 0'u8:
    # IPv4-translated (::ffff:0:0:0/96, RFC 2765).
    return true
  if a[0 .. 11].allIt(it == 0'u8):
    # Deprecated IPv4-compatible (::/96).
    return true
  return false

func isDialableTransport*(ma: MultiAddress): bool =
  ## True for a concrete TCP, WebSocket, or QUIC v1 endpoint.
  ## A `/dnsaddr` name is no endpoint, because it can resolve to any address.
  return
    WireTransport.match(ma) and not DNSADDR.matchPartial(ma) and ma.isConcreteEndpoint()

func isDirectAddress*(ma: MultiAddress): bool =
  ## True for a network address without a relay.
  ## A path such as `/unix/x` takes all the text after it, also a `/p2p-circuit`.
  ## Thus an address with a path is not a direct address.
  const NotDirect =
    [multiCodec("p2p-circuit"), multiCodec("unix"), multiCodec("memorytransport")]
  if NotDirect.anyIt(ma.contains(it).get(true)):
    return false
  return ma.hasTransport() or DNSADDR.matchPartial(ma)

func isPublicRelayAddress*(ma: MultiAddress): bool =
  ## True for a DNS name or a globally routable unicast IP address.
  if not ma.isPublicMA():
    return false
  let ip = ma.getIp().valueOr:
    return true
  return not ip.isMulticastOrSiteLocal()

func publicIp*(ma: MultiAddress): Opt[IpAddress] =
  ## The IP address of `ma`, if nodes on the Internet can route to it.
  ## The mapped form of an IPv4 address, `::ffff:a.b.c.d`, gives the IPv4 address.
  let ip = ma.getIp().valueOr:
    return Opt.none(IpAddress)
  var address = initTAddress(ip, Port(0))
  if address.isV4Mapped():
    address = address.toIPv4()
  if not address.isGlobal():
    return Opt.none(IpAddress)
  let resolved = address.toIpAddress()
  if resolved.isMulticastOrSiteLocal():
    return Opt.none(IpAddress)
  return Opt.some(resolved)

proc isWsAddress*(ma: MultiAddress): bool =
  let
    isWs = ma.contains(multiCodec("ws")).get()
    isWss = ma.contains(multiCodec("wss")).get()

  return isWs or isWss

proc isQuicAddress*(ma: MultiAddress): bool =
  return ma.hasProtocol("quic-v1")

proc isP2pTcpAddress*(ma: MultiAddress): bool =
  return ma.hasProtocol("tcp") and not ma.isWsAddress()

proc getPorts*(
    listenAddrs: seq[MultiAddress]
): Result[tuple[tcpPort, websocketPort, quicPort: Opt[Port]], string] =
  var tcpPort, websocketPort, quicPort = Opt.none(Port)

  for a in listenAddrs:
    if a.isWsAddress():
      if websocketPort.isNone():
        let wsAddress = initTAddress(a).valueOr:
          return err("getPorts wsAddr error:" & $error)
        websocketPort = Opt.some(wsAddress.port)
    elif a.isQuicAddress():
      if quicPort.isNone():
        let quicAddress = initTAddress(a).valueOr:
          return err("getPorts quicAddr error:" & $error)
        quicPort = Opt.some(quicAddress.port)
    elif tcpPort.isNone():
      let tcpAddress = initTAddress(a).valueOr:
        return err("getPorts tcpAddr error:" & $error)
      tcpPort = Opt.some(tcpAddress.port)

  return ok((tcpPort: tcpPort, websocketPort: websocketPort, quicPort: quicPort))

func replacePort*(ma: MultiAddress, port: Port): Opt[MultiAddress] =
  ## Rebuild `ma` with its tcp or udp component set to `port`.
  let
    tcp = multiCodec("tcp")
    udp = multiCodec("udp")
  var res = MultiAddress.init()
  for item in ma.items:
    let part = item.valueOr:
      return Opt.none(MultiAddress)
    let code = part.protoCode.valueOr:
      return Opt.none(MultiAddress)
    if code == tcp or code == udp:
      let portMa = MultiAddress.init(code, int(port)).valueOr:
        return Opt.none(MultiAddress)
      res.append(portMa).isOkOr:
        return Opt.none(MultiAddress)
    else:
      res.append(part).isOkOr:
        return Opt.none(MultiAddress)
  return Opt.some(res)

func sameTransport(a, b: MultiAddress): bool =
  ## Same transport: ws/wss, quic, or plain tcp.
  a.isWsAddress() == b.isWsAddress() and a.isQuicAddress() == b.isQuicAddress()

func resolveAnnouncedAddresses*(
    intent: seq[MultiAddress], listenAddrs: seq[MultiAddress]
): seq[MultiAddress] =
  ## Resolves `intent` against the bound `listenAddrs`. A wildcard host and port 0
  ## take the bound address of the same transport, e.g. /ip4/0.0.0.0/tcp/0 with
  ## bound /ip4/10.0.0.5/tcp/60001 gives /ip4/10.0.0.5/tcp/60001. Unresolved
  ## entries are dropped, concrete entries pass through.
  var resolved: seq[MultiAddress]
  for entry in intent:
    let
      wildcardHost = entry.isWildcardHost()
      zeroPort = entry.hasZeroPort()
    if not wildcardHost and not zeroPort:
      if entry notin resolved:
        resolved.add(entry)
      continue
    for bound in listenAddrs:
      if not bound.sameTransport(entry):
        continue
      var concrete = entry
      if wildcardHost:
        let host = bound.getIp().valueOr:
          continue
        concrete = concrete.replaceIp(host).valueOr:
          continue
      if zeroPort:
        let port = bound.transportPort().valueOr:
          continue
        concrete = concrete.replacePort(port).valueOr:
          continue
      if concrete.isWildcardHost() or concrete.hasZeroPort():
        continue
      if concrete notin resolved:
        resolved.add(concrete)
      if not wildcardHost:
        ## One bound port per concrete host.
        break
  resolved

proc containsWsAddress(extMultiAddrs: seq[MultiAddress]): bool =
  ## A relay route has the transport of its relay, so it does not count.
  return extMultiAddrs.anyIt(it.isWsAddress() and not it.isCircuitRelayMA())

proc containsQuicAddress(extMultiAddrs: seq[MultiAddress]): bool =
  ## A relay route has the transport of its relay, so it does not count.
  return extMultiAddrs.anyIt(it.isQuicAddress() and not it.isCircuitRelayMA())

const DefaultWsBindPort = static(Port(8000))
# TODO: migrate to builder pattern with nested configs
proc init*(
    T: type NetConfig,
    bindIp: IpAddress,
    bindPort: Port,
    extIp = Opt.none(IpAddress),
    extPort = Opt.none(Port),
    extMultiAddrs = newSeq[MultiAddress](),
    extMultiAddrsOnly: bool = false,
    wsBindPort: Opt[Port] = Opt.some(DefaultWsBindPort),
    wsEnabled: bool = false,
    wssEnabled: bool = false,
    quicBindPort = Opt.none(Port),
    quicEnabled: bool = false,
    extQuicPort = Opt.none(Port),
    dns4DomainName = Opt.none(string),
    discv5UdpPort = Opt.none(Port),
    clusterId: uint16 = 0,
    wakuFlags = Opt.none(CapabilitiesBitfield),
): NetConfigResult =
  ## Initialize and validate waku node network configuration

  if extMultiAddrsOnly:
    ## libp2p announces this list as is, so it needs concrete ports.
    if extMultiAddrs.len == 0:
      return err("extMultiAddrsOnly requires at least one ext multiaddr")
    for ma in extMultiAddrs:
      if ma.hasZeroPort():
        return err("extMultiAddrsOnly requires concrete ports, got: " & $ma)

  # Bind addresses
  let hostAddress = ip4TcpEndPoint(bindIp, bindPort)

  var wsHostAddress = Opt.none(MultiAddress)
  if wsEnabled or wssEnabled:
    try:
      wsHostAddress = Opt.some(
        ip4TcpEndPoint(bindIp, wsbindPort.get(DefaultWsBindPort)) & wsFlag(wssEnabled)
      )
    except CatchableError:
      return err(getCurrentExceptionMsg())

  var quicHostAddress = Opt.none(MultiAddress)
  if quicEnabled:
    try:
      quicHostAddress = Opt.some(ipQuicEndPoint(bindIp, quicBindPort.get(bindPort)))
    except CatchableError:
      return err("failed to initialize quic address: " & getCurrentExceptionMsg())

  ## A wildcard host and port 0 are bind-time placeholders, whatever their
  ## source. The rebuild at start fills them.
  let enrHost = extIp.get(bindIp)
  let enrIp =
    if enrHost.isWildcard():
      Opt.none(IpAddress)
    else:
      Opt.some(enrHost)
  let enrTcpPort = extPort.get(bindPort)
  let enrPort =
    if enrTcpPort == Port(0):
      Opt.none(Port)
    else:
      Opt.some(enrTcpPort)

  # Setup external addresses, if available
  var hostExtAddress, wsExtAddress, quicExtAddress = Opt.none(MultiAddress)

  if dns4DomainName.isSome():
    # Use dns4 for externally announced addresses
    try:
      hostExtAddress =
        Opt.some(dns4TcpEndPoint(dns4DomainName.get(), extPort.get(bindPort)))
    except CatchableError:
      return err(getCurrentExceptionMsg())

    if wsHostAddress.isSome():
      try:
        wsExtAddress = Opt.some(
          dns4TcpEndPoint(dns4DomainName.get(), wsBindPort.get(DefaultWsBindPort)) &
            wsFlag(wssEnabled)
        )
      except CatchableError:
        return err(getCurrentExceptionMsg())

    if quicHostAddress.isSome():
      try:
        quicExtAddress = Opt.some(
          dns4QuicEndPoint(
            dns4DomainName.get(), extQuicPort.get(quicBindPort.get(bindPort))
          )
        )
      except CatchableError:
        return err("failed to set dns quic endpoint: " & getCurrentExceptionMsg())
  else:
    # No public domain name, use ext IP if available
    if extIp.isSome() and extPort.isSome():
      hostExtAddress = Opt.some(ip4TcpEndPoint(extIp.get(), extPort.get()))

      if wsHostAddress.isSome():
        try:
          wsExtAddress = Opt.some(
            ip4TcpEndPoint(extIp.get(), wsBindPort.get(DefaultWsBindPort)) &
              wsFlag(wssEnabled)
          )
        except CatchableError:
          return err(getCurrentExceptionMsg())

      if quicHostAddress.isSome():
        try:
          quicExtAddress = Opt.some(
            ipQuicEndPoint(extIp.get(), extQuicPort.get(quicBindPort.get(bindPort)))
          )
        except CatchableError:
          return err("failed to set ip quic endpoint: " & getCurrentExceptionMsg())

  var announcedAddresses = newSeq[MultiAddress]()

  if not extMultiAddrsOnly:
    if hostExtAddress.isSome():
      announcedAddresses.add(hostExtAddress.get())
    else:
      announcedAddresses.add(hostAddress)
        # We always have at least a bind address for the host

    if wsExtAddress.isSome():
      announcedAddresses.add(wsExtAddress.get())
    elif wsHostAddress.isSome() and not containsWsAddress(extMultiAddrs):
      # Only publish wsHostAddress if a WS address is not set in extMultiAddrs
      announcedAddresses.add(wsHostAddress.get())

    if quicExtAddress.isSome():
      announcedAddresses.add(quicExtAddress.get())
    elif quicHostAddress.isSome() and not containsQuicAddress(extMultiAddrs):
      announcedAddresses.add(quicHostAddress.get())

  # External multiaddrs that the operator may have configured
  if extMultiAddrs.len > 0:
    announcedAddresses.add(extMultiAddrs)

  announcedAddresses = announcedAddresses.deduplicate()

  let
    # enrMultiaddrs are just addresses which cannot be represented in ENR, as described in
    # https://rfc.vac.dev/spec/31/#many-connection-types
    enrMultiaddrs = deduplicate(
      announcedAddresses.filterIt(
        (
          it.hasProtocol("dns4") or it.hasProtocol("dns6") or it.hasProtocol("ws") or
          it.hasProtocol("wss") or it.hasProtocol("quic-v1")
        ) and it.isConcreteEndpoint()
      )
    )

  ok(
    NetConfig(
      hostAddress: hostAddress,
      clusterId: clusterId,
      wsHostAddress: wsHostAddress,
      quicHostAddress: quicHostAddress,
      hostExtAddress: hostExtAddress,
      wsExtAddress: wsExtAddress,
      extIp: extIp,
      extPort: extPort,
      wssEnabled: wssEnabled,
      dns4DomainName: dns4DomainName,
      announcedAddresses: announcedAddresses,
      extMultiAddrsOnly: extMultiAddrsOnly,
      extMultiAddrs: extMultiAddrs,
      enrMultiaddrs: enrMultiaddrs,
      enrIp: enrIp,
      enrPort: enrPort,
      discv5UdpPort: discv5UdpPort,
      bindIp: bindIp,
      bindPort: bindPort,
      wakuFlags: wakuFlags,
    )
  )
