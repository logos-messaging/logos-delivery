# Waku Switch utils.
{.push raises: [].}

import
  std/[net, sequtils],
  results,
  chronos,
  chronos/transports/osnet,
  chronicles,
  eth/common/keys,
  libp2p/crypto/crypto,
  libp2p/protocols/identify,
  libp2p/protocols/pubsub/gossipsub,
  libp2p/protocols/rendezvous,
  libp2p/protocols/connectivity/relay/relay,
  libp2p/nameresolving/nameresolver,
  libp2p/builders,
  libp2p/switch,
  libp2p/transports/[transport, tcptransport, wstransport]
import ./delivery_dialer

# Match nim-libp2p DefaultMaxConnectionsPerPeer for direct upgrades and dial-backs.
const MaxConnectionsPerPeer* = 2

const MaxConnections* = 50

const
  # Inbound peers must not take all the slots of a node with a public address.
  # Relay, Store, Filter and AutoNAT need free slots for their own dials.
  OutboundReserveDivisor = 5
  MinConnectionsForReserve* = 20
  MinAutoNatHeadroom* = 4
    ## Free connection slots kept for AutoNAT dial-backs and burst outbound dials.

func outboundReserve*(maxConnections: int): int =
  ## The slots of the shared cap kept free for outbound dials and AutoNAT.
  if maxConnections < MinConnectionsForReserve:
    return 0
  return maxConnections div OutboundReserveDivisor

logScope:
  topics = "waku switch"

const
  ## The destinations a route lookup probes. No traffic is sent.
  Ipv4Probe = parseIpAddress("8.8.8.8")
  Ipv6Probe = parseIpAddress("2001:4860:4860::8888")
  Ipv4Loopback = parseIpAddress("127.0.0.1")

proc primaryInterfaceProvider*(
    addrFamily: AddressFamily
): seq[InterfaceAddress] {.gcsafe, raises: [].} =
  ## One address per IP family for a wildcard bind: the default-route
  ## interface. IPv4 falls back to loopback, IPv6 to nothing.
  let probe =
    case addrFamily
    of AddressFamily.IPv4:
      Ipv4Probe
    of AddressFamily.IPv6:
      Ipv6Probe
    else:
      return @[]
  let ip =
    try:
      getPrimaryIPAddr(probe)
    except Exception as e:
      ## getPrimaryIPAddr has a bare Exception effect on Windows.
      error "Could not retrieve the primary IP address",
        family = addrFamily, error = e.msg
      if addrFamily == AddressFamily.IPv6:
        return @[]
      Ipv4Loopback
  let prefix = if ip.family == IpAddressFamily.IPv4: 32 else: 128
  @[InterfaceAddress.init(initTAddress(ip, Port(0)), prefix)]

proc withWsTransport*(b: SwitchBuilder): SwitchBuilder =
  b.withTransport(
    proc(config: TransportConfig): Transport =
      WsTransport.new(config.upgr, rng = config.rng)
  )

proc getSecureKey(path: string): Result[TLSPrivateKey, string] =
  trace "Key path is.", path = path
  try:
    return ok(TLSPrivateKey.init(readFile(path)))
  except IOError as exc:
    return err("failed to read TLS key file " & path & ": " & exc.msg)
  except TLSStreamProtocolError as exc:
    return err(
      "invalid TLS key in: " & path & ": " & exc.msg &
        " (the key must be PKCS#8 'BEGIN PRIVATE KEY'; convert with: " &
        "openssl pkcs8 -topk8 -nocrypt -in <key> -out <new-key>)"
    )

proc getSecureCert(path: string): Result[TLSCertificate, string] =
  trace "Certificate path is.", path = path
  try:
    return ok(TLSCertificate.init(readFile(path)))
  except IOError as exc:
    return err("failed to read TLS certificate file " & path & ": " & exc.msg)
  except TLSStreamProtocolError as exc:
    return err("invalid TLS certificate in " & path & ": " & exc.msg)

proc withWssTransport*(
    b: SwitchBuilder, secureKeyPath: string, secureCertPath: string
): Result[SwitchBuilder, string] =
  let key = ?getSecureKey(secureKeyPath)
  let cert = ?getSecureCert(secureCertPath)
  return ok(
    b.withWsTransport(
      tlsPrivateKey = key,
      tlsCertificate = cert,
      {TLSFlags.NoVerifyHost, TLSFlags.NoVerifyServerName}, # THIS IS INSECURE, NO?
    )
  )

proc forgetIdentifyPushOfGonePeers(switch: Switch) =
  ## Identify can end after the `Left` event of its peer, and no other event follows.
  ## `IdentifyPusher` would then keep the peer in its push list until the node stops.
  ## The switch calls the oldest handler first, so this runs before `IdentifyPusher`.
  # TODO: workaround until nim-libp2p `IdentifyPusher` ignores a peer that is gone.
  switch.addPeerEventHandler(
    proc(peerId: PeerId, _: PeerEvent) {.async: (raises: [CancelledError]).} =
      let protocols = switch.peerStore[ProtoBook][peerId]
      if IdentifyPushCodec in protocols and not switch.isConnected(peerId):
        switch.peerStore[ProtoBook][peerId] =
          protocols.filterIt(it != IdentifyPushCodec)
    ,
    PeerEventKind.Identified,
  )

proc newWakuSwitch*(
    privKey = Opt.none(crypto.PrivateKey),
    address = MultiAddress.init("/ip4/127.0.0.1/tcp/0").tryGet(),
    wsAddress = Opt.none(MultiAddress),
    quicAddress = Opt.none(MultiAddress),
    secureManagers: openarray[SecureProtocol] = [SecureProtocol.Noise],
    transportFlags: set[ServerFlags] = {},
    rng: crypto.Rng,
    inTimeout: Duration = 5.minutes,
    outTimeout: Duration = 5.minutes,
    maxConnections = MaxConnections,
    maxIn = -1,
    maxOut = -1,
    maxConnsPerPeer = MaxConnectionsPerPeer,
    nameResolver: NameResolver = nil,
    sendSignedPeerRecord = false,
    wssEnabled: bool = false,
    secureKeyPath: string = "",
    secureCertPath: string = "",
    agentString = Opt.none(string), # defaults to nim-libp2p version
    peerStoreCapacity = Opt.none(int), # defaults to 1.25 maxConnections
    rendezvous: RendezVous = nil,
    circuitRelay: Relay,
    natConfig = Opt.none(NATConfig),
): Switch {.raises: [Defect, LPError, ValueError].} =
  var b = SwitchBuilder
    .new()
    .withRng(rng)
    .withMaxConnsPerPeer(maxConnsPerPeer)
    .withYamux()
    .withMplex(inTimeout, outTimeout)
    .withNoise()
    .withNameResolver(nameResolver)
    .withSignedPeerRecord(sendSignedPeerRecord)
    .withCircuitRelay(circuitRelay)
    .withAutonat()
    .withAutonatV2Server()
    .withIdentifyPusher()
    .withWildcardResolver(false)

  # UPnP and NAT-PMP port mapping via libp2p's NATService.
  # The extip strategy stays static in NetConfig.
  if natConfig.isSome():
    b = b.withNAT(natConfig.get())

  # libp2p 2.0.0 folded withMaxConnections and withMaxInOut into a single
  # `limits` field: they are mutually exclusive (last one wins), and
  # ConnectionLimits.maxInOut asserts maxIn/maxOut > 0. So apply explicit in/out
  # limits only when both are provided (>0); otherwise use the shared total cap.
  if maxIn > 0 and maxOut > 0:
    b = b.withMaxInOut(maxIn, maxOut)
  else:
    b = b.withMaxConnections(maxConnections)

  if peerStoreCapacity.isSome():
    b = b.withPeerStore(peerStoreCapacity.get())
  else:
    let defaultPeerStoreCapacity = int(maxConnections) * 5
    b = b.withPeerStore(defaultPeerStoreCapacity)
  if agentString.isSome():
    b = b.withAgentVersion(agentString.get())
  if privKey.isSome():
    b = b.withPrivateKey(privKey.get())
  # tcp always; ws/quic added when their addr is set
  var addresses: seq[MultiAddress]
  if wsAddress.isSome():
    addresses.add(wsAddress.get())
  addresses.add(address)
  if quicAddress.isSome():
    addresses.add(quicAddress.get())
  b = b.withAddresses(addresses)

  b = b.withTcpTransport(transportFlags)

  if wsAddress.isSome():
    if wssEnabled:
      b = b.withWssTransport(secureKeyPath, secureCertPath).valueOr:
        raise newException(ValueError, "failed to set up WSS transport: " & error)
    else:
      b = b.withWsTransport()

  if quicAddress.isSome():
    b = b.withQuicTransport()

  if not rendezvous.isNil():
    b = b.withRendezVous()

  let switch = b.build()
  # The upstream wildcard service would announce every interface. This node
  # announces one primary address per family through the provider instead.
  switch.addressManager.networkInterfaceProvider = primaryInterfaceProvider
  DeliveryDialer.install(switch)
  switch.forgetIdentifyPushOfGonePeers()
  switch
