{.used.}

import
  std/[importutils, net, os, sequtils, sets, strutils],
  testutils/unittests,
  chronos,
  libp2p/builders,
  libp2p/protocols/connectivity/autonat/client,
  libp2p/protocols/connectivity/autonat/types as autonat_types,
  libp2p/protocols/connectivity/autonatv2/client as autonatv2_client,
  libp2p/protocols/connectivity/autonatv2/types as autonatv2_types,
  libp2p/protocols/connectivity/relay/relay,
  libp2p/protocols/connectivity/relay/client,
  libp2p/services/identify_pusher,
  stew/byteutils
import
  logos_delivery/waku/net/net_config,
  logos_delivery/waku/node/delivery_dialer,
  logos_delivery/waku/node/waku_switch,
  logos_delivery/waku/waku_relay/protocol,
  ./testlib/common,
  ./testlib/stub_relay,
  ./testlib/testasync,
  ./testlib/wakucore

privateAccess(IdentifyPusher)

proc newCircuitRelayClientSwitch(relayClient: RelayClient): Switch =
  SwitchBuilder
    .new()
    .withRng(rng())
    .withAddresses(@[MultiAddress.init("/ip4/0.0.0.0/tcp/0").tryGet()])
    .withTcpTransport()
    .withMplex()
    .withNoise()
    .withCircuitRelay(relayClient)
    .build()

proc identifyPusher(switch: Switch): IdentifyPusher =
  for service in switch.services:
    if service of IdentifyPusher:
      return IdentifyPusher(service)
  raiseAssert "the switch has no IdentifyPusher"

const
  TlsKeyPath = currentSourcePath.parentDir() / "waku_relay/resources/test_key.pem"
  TlsCertPath = currentSourcePath.parentDir() / "waku_relay/resources/test_cert.pem"

procSuite "Waku Switch":
  asyncTest "Waku Switch works with AutoNat":
    ## Given
    let
      sourceSwitch = newTestSwitch()
      wakuSwitch = newWakuSwitch(rng = rng(), circuitRelay = Relay.new())
    await sourceSwitch.start()
    await wakuSwitch.start()

    ## When
    await sourceSwitch.connect(wakuSwitch.peerInfo.peerId, wakuSwitch.peerInfo.addrs)
    let ma = await AutonatClient.new().dialMe(
      sourceSwitch, wakuSwitch.peerInfo.peerId, wakuSwitch.peerInfo.addrs
    )

    ## Then
    check:
      ma == sourceSwitch.peerInfo.addrs[0]

    ## Teardown
    await allFutures(sourceSwitch.stop(), wakuSwitch.stop())

  asyncTest "Waku Switch answers an AutoNAT v2 request":
    ## Given
    let
      sourceSwitch = newTestSwitch()
      sourceClient = AutonatV2Client.new(rng())
      wakuSwitch = newWakuSwitch(rng = rng(), circuitRelay = Relay.new())
      wakuPeerId = wakuSwitch.peerInfo.peerId
    sourceClient.setup(sourceSwitch)
    sourceSwitch.mount(sourceClient)
    await allFutures(sourceSwitch.start(), wakuSwitch.start())

    ## When
    await sourceSwitch.connect(wakuPeerId, wakuSwitch.peerInfo.addrs)
    let response =
      await sourceClient.sendDialRequest(wakuPeerId, sourceSwitch.peerInfo.addrs)

    ## Then
    let protocols = sourceSwitch.peerStore[ProtoBook][wakuPeerId]
    check:
      AutonatCodec in protocols
      $AutonatV2Codec.DialRequest in protocols
      # The server dials back only global addresses, and this one is loopback.
      response.dialResp.status == autonatv2_types.ResponseStatus.EDialRefused
      response.reachability == NetworkReachability.Unknown

    ## Teardown
    await allFutures(sourceSwitch.stop(), wakuSwitch.stop())

  asyncTest "a peer that leaves before Identify ends loses only the push protocol":
    let
      peer = newRelayStubSwitch()
      wakuSwitch = newWakuSwitch(rng = rng(), circuitRelay = Relay.new())
      (leaverId, wakuId) = (peer.peerInfo.peerId, wakuSwitch.peerInfo.peerId)
      pushProtocol = IdentifyPush.new()
    peer.mount(pushProtocol)
    # A push has the same message as an Identify answer.
    # The stream stays open after it.
    peer.peerStore.identify.handler = proc(
        stream: Stream, proto: string
    ) {.async: (raises: [CancelledError]).} =
      try:
        await pushProtocol.push(peer.peerInfo, stream)
      except LPStreamError:
        discard
      await stream.join()

    var identified = false
    wakuSwitch.addPeerEventHandler(
      proc(peerId: PeerId, event: PeerEvent) {.async: (raises: [CancelledError]).} =
        identified = true,
      PeerEventKind.Identified,
    )
    await allFutures(peer.start(), wakuSwitch.start())
    defer:
      await allFutures(peer.stop(), wakuSwitch.stop())

    await peer.connect(wakuId, wakuSwitch.peerInfo.addrs)
    checkUntilTimeout:
      IdentifyPushCodec in wakuSwitch.peerStore[ProtoBook][leaverId]
    # The switch has the answer, and waits for the end of the stream.
    check not identified
    let protocols = wakuSwitch.peerStore[ProtoBook][leaverId]

    await peer.disconnect(wakuId)
    checkUntilTimeout:
      identified
    check:
      leaverId notin wakuSwitch.identifyPusher().pushPeers
      WakuRelayCodec in protocols
      wakuSwitch.peerStore[ProtoBook][leaverId] ==
        protocols.filterIt(it != IdentifyPushCodec)

  asyncTest "Waku Switch acts as circuit relayer":
    ## Setup
    let
      wakuSwitch = newWakuSwitch(rng = rng(), circuitRelay = Relay.new())
      sourceClient = RelayClient.new()
      destClient = RelayClient.new()
      sourceSwitch = newCircuitRelayClientSwitch(sourceClient)
      destSwitch = newCircuitRelayClientSwitch(destClient)

    # Setup client relays
    sourceClient.setup(sourceSwitch)
    destClient.setup(destSwitch)

    await allFutures(wakuSwitch.start(), sourceSwitch.start(), destSwitch.start())

    ## Given
    let
      # Create a relay address to destSwitch using wakuSwitch as the relay
      addrs = MultiAddress
        .init(
          $wakuSwitch.peerInfo.addrs[0] & "/p2p/" & $wakuSwitch.peerInfo.peerId &
            "/p2p-circuit"
        )
        .get()
      msg = "Just one relay away..."

    # Create a custom protocol
    let customProtoCodec = "/vac/waku/test/1.0.0"
    var
      completionFut = newFuture[bool]()
      proto = new LPProtocol
    proto.codec = customProtoCodec
    proto.handler = proc(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      try:
        assert (await conn.readLp(1024)) == msg.toBytes()
      except LPStreamError:
        error "Connection read error", error = getCurrentExceptionMsg()
        assert false, getCurrentExceptionMsg()

      completionFut.complete(true)

    await proto.start()
    destSwitch.mount(proto)

    ## When
    # Connect destSwitch to the relay
    await destSwitch.connect(wakuSwitch.peerInfo.peerId, wakuSwitch.peerInfo.addrs)

    # Connect sourceSwitch to the relay
    await sourceSwitch.connect(wakuSwitch.peerInfo.peerId, wakuSwitch.peerInfo.addrs)

    # destClient reserves a slot on the relay.
    let rsvp =
      await destClient.reserve(wakuSwitch.peerInfo.peerId, wakuSwitch.peerInfo.addrs)

    # sourceSwitch dial destSwitch using the relay
    let conn =
      await sourceSwitch.dial(destSwitch.peerInfo.peerId, @[addrs], customProtoCodec)

    await conn.writeLp(msg)

    ## Then
    check:
      await completionFut.withTimeout(3.seconds)

    ## Teardown
    await allFutures(wakuSwitch.stop(), sourceSwitch.stop(), destSwitch.stop())

suite "Waku Switch - WSS transport":
  test "valid TLS key and certificate are accepted":
    check:
      SwitchBuilder.new().withWssTransport(TlsKeyPath, TlsCertPath).isOk()

  test "invalid TLS key is reported instead of swallowed":
    # A certificate is not a private key, so key parsing must fail.
    let res = SwitchBuilder.new().withWssTransport(TlsCertPath, TlsCertPath)
    check:
      res.isErr()
      res.error.contains("invalid TLS key")

  test "invalid TLS certificate is reported instead of swallowed":
    let res = SwitchBuilder.new().withWssTransport(TlsKeyPath, TlsKeyPath)
    check:
      res.isErr()
      res.error.contains("invalid TLS certificate")

  test "missing TLS key file is reported":
    let res = SwitchBuilder.new().withWssTransport("/nonexistent/key.pem", TlsCertPath)
    check:
      res.isErr()
      res.error.contains("failed to read TLS key file")

  test "newWakuSwitch fails on invalid TLS key":
    expect ValueError:
      discard newWakuSwitch(
        rng = rng(),
        circuitRelay = Relay.new(),
        wsAddress = Opt.some(MultiAddress.init("/ip4/127.0.0.1/tcp/0/wss").tryGet()),
        wssEnabled = true,
        secureKeyPath = TlsCertPath,
        secureCertPath = TlsCertPath,
      )

suite "Waku Switch dialer and network groups":
  test "sortQuicFirst keeps direct TCP ahead of relayed QUIC":
    let
      relayA = PeerId.random(rng()).tryGet()
      relayB = PeerId.random(rng()).tryGet()
      directTcp = MultiAddress.init("/ip4/1.2.3.4/tcp/60000").tryGet()
      relayAQuic = MultiAddress
        .init("/ip4/5.6.7.8/udp/60001/quic-v1/p2p/" & $relayA & "/p2p-circuit")
        .tryGet()
      relayATcp = MultiAddress
        .init("/ip4/5.6.7.8/tcp/60001/p2p/" & $relayA & "/p2p-circuit")
        .tryGet()
      relayBTcp = MultiAddress
        .init("/ip4/9.10.11.12/tcp/60002/p2p/" & $relayB & "/p2p-circuit")
        .tryGet()
      sorted = sortQuicFirst(@[directTcp, relayAQuic, relayATcp, relayBTcp])
    check sorted == @[directTcp, relayAQuic, relayATcp, relayBTcp]

  test "networkGroup groups IPv6 by 56 prefix and unwraps IPv4 mapped addresses":
    let
      v6A = parseIpAddress("2001:db8:abcd:0011::1")
      v6B = parseIpAddress("2001:db8:abcd:00ff::99")
      v6Other = parseIpAddress("2001:db8:abcd:0100::1")
      v4 = parseIpAddress("198.51.100.7")
      v4Mapped = parseIpAddress("::ffff:198.51.100.7")
    check:
      networkGroup(v6A) == networkGroup(v6B)
      networkGroup(v6A) != networkGroup(v6Other)
      networkGroup(v4Mapped) == networkGroup(v4)
      networkGroup(v4) == "198.51.100.7"

  test "outboundReserve scales with maxConnections above minimum":
    check:
      outboundReserve(10) == 0
      outboundReserve(20) == 4
      outboundReserve(150) == 30

  asyncTest "DeliveryDialer fails fast after abortDials":
    let sw = newWakuSwitch(rng = rng(), circuitRelay = Relay.new())
    await sw.start()
    defer:
      await sw.stop()
    sw.abortDials()
    let target = PeerId.random(rng()).tryGet()
    var failed = false
    try:
      discard await sw.dial(target, @["/vac/waku/metadata/1.0.0"])
    except DialFailedError:
      failed = true
    check failed
