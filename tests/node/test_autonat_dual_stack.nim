{.used.}

import
  std/[importutils, sequtils, sets, tables],
  testutils/unittests,
  chronos,
  metrics,
  libp2p/[address_manager, builders],
  libp2p/muxers/muxer,
  libp2p/protocols/connectivity/autonat/service as autonat_v1_service,
  libp2p/protocols/connectivity/autonat/types as autonat_v1_types,
  libp2p/protocols/connectivity/autonatv2/client as autonat_v2_client,
  libp2p/protocols/connectivity/autonatv2/server as autonat_v2_server,
  libp2p/protocols/connectivity/autonatv2/service as autonat_v2_service,
  libp2p/protocols/connectivity/autonatv2/types as autonat_v2_types,
  libp2p/protocols/connectivity/autonatv2/verifier,
  libp2p/protocols/connectivity/relay/[client, relay],
  libp2p/services/hpservice
import logos_delivery/waku/discovery/autonat_service {.all.}
import
  logos_delivery/waku/[
    waku,
    net/net_config,
    node/node_telemetry,
    node/peer_manager,
    node/waku_switch,
    waku_core/topics,
    waku_metadata,
    waku_node,
  ],
  ../testlib/[common, futures, log_counter, testasync, wakucore, wakunode]

privateAccess(AddressManager)
privateAccess(AutonatService)
privateAccess(AutonatV2Client)
privateAccess(ConnManager)
privateAccess(DualAutonatService)
privateAccess(WakuAutonatV2Client)

const
  TestDialTimeout = chronos.seconds(2)
  LanAddresses = [
    "/ip4/192.168.1.5/tcp/4001", "/ip4/100.64.0.5/tcp/4001",
    "/ip4/169.254.0.5/tcp/4001", "/ip4/127.0.0.1/tcp/4001", "/ip6/fd00::5/tcp/4001",
  ]

type
  AutonatStub = ref object of LPProtocol
    ## An AutoNAT server that counts its requests and always gives the same answer.
    requests: int

  UpdateHold = ref object
    ## Holds the next address update that a start or a stop of AutoNAT v2 makes.
    armed: bool
    release: AsyncEvent

  FailingV2Service = ref object of AutonatV2Service
    attempts: int

method start(
    self: FailingV2Service, switch: Switch
) {.async: (raises: [CancelledError, LPError]).} =
  self.attempts.inc()
  raise newException(LPError, "v2 start failed")

proc loopbackAddr(suffix: string): MultiAddress =
  return MultiAddress.init("/ip4/127.0.0.1" & suffix).get()

proc newNode(maxIn = -1, maxOut = -1): Switch =
  ## The switch of a production node, with TCP and QUIC on loopback.
  return newWakuSwitch(
    rng = rng(),
    quicAddress = Opt.some(loopbackAddr("/udp/0/quic-v1")),
    maxIn = maxIn,
    maxOut = maxOut,
    circuitRelay = RelayClient.new(),
  )

proc newPeer(autonatV2 = false): Switch =
  ## A peer with TCP and QUIC, and with an AutoNAT v2 server that also dials loopback.
  var builder = SwitchBuilder
    .new()
    .withRng(rng())
    .withPrivateKey(generateSecp256k1Key())
    .withAddresses(@[loopbackAddr("/tcp/0"), loopbackAddr("/udp/0/quic-v1")])
    .withTcpTransport()
    .withQuicTransport()
    .withYamux()
    .withNoise()
    .withCircuitRelay(RelayClient.new())
  if autonatV2:
    let config =
      AutonatV2Config.new(dialTimeout = TestDialTimeout, allowPrivateAddresses = true)
    builder = builder.withAutonatV2Server(config)
  return builder.build()

proc newV2Peers(count: int): seq[Switch] =
  return newSeqWith(count, newPeer(autonatV2 = true))

proc mountAutonatStub(
    peer: Switch, status = autonat_v1_types.ResponseStatus.Ok
): AutonatStub =
  ## An AutoNAT v1 server that dials nothing, and answers that it dialed back.
  let stub = AutonatStub(codecs: @[AutonatCodec])
  stub.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    stub.requests.inc()
    let answer = AutonatMsg(
      msgType: Opt.some(MsgType.DialResponse),
      response: Opt.some(
        AutonatDialResponse(
          status: Opt.some(status), ma: Opt.some(loopbackAddr("/tcp/1"))
        )
      ),
    )
    try:
      discard await stream.readLp(1024)
      await stream.writeLp(answer.encode())
    except LPStreamError:
      discard
    finally:
      await stream.close()
  peer.mount(stub)
  return stub

proc mountFirewalledV2(peer: Switch, gate: AsyncEvent = nil): AutonatStub =
  ## An AutoNAT v2 server that cannot dial any address.
  ## It waits for `gate` before it answers.
  let stub = AutonatStub(codecs: @[$AutonatV2Codec.DialRequest])
  stub.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    stub.requests.inc()
    let answer = AutonatV2Msg(
      oneof: AutonatV2MsgOneof(
        kind: MsgKind.DialResponse,
        dialResponse: DialResponse(
          status: autonat_v2_types.ResponseStatus.Ok,
          addrIdx: Opt.some(0.AddrIdx),
          dialStatus: Opt.some(DialStatus.EDialError),
        ),
      )
    )
    try:
      discard await stream.readLp(AutonatV2MsgLpSize)
      if not gate.isNil():
        await gate.wait()
      await stream.writeLp(answer.encode())
    except LPStreamError:
      discard
    finally:
      await stream.close()
  peer.mount(stub)
  return stub

proc mountV2Client(node: Switch): WakuAutonatV2Client =
  let client = WakuAutonatV2Client.new(rng())
  client.setSwitch(node)
  client.setup(node)
  node.mount(client)
  return client

proc id(switch: Switch): PeerId =
  return switch.peerInfo.peerId

proc tcpAddrs(switch: Switch): seq[MultiAddress] =
  return switch.peerInfo.listenAddrs.filterIt(it.isP2pTcpAddress())

proc quicAddrs(switch: Switch): seq[MultiAddress] =
  return switch.peerInfo.listenAddrs.filterIt(it.isQuicAddress())

proc openConnection(node, peer: Switch, addrs: seq[MultiAddress]) {.async.} =
  await node.connect(peer.id(), addrs, reuseConnection = false)

proc supportsV2(node, peer: Switch): bool =
  ## True when `node` knows that `peer` has an AutoNAT v2 server.
  return $AutonatV2Codec.DialRequest in node.peerStore[ProtoBook][peer.id()]

proc connectV2(node: Switch, peers: seq[Switch], quic = false) {.async.} =
  ## Dials each peer, and waits until the node knows its AutoNAT v2 server.
  for peer in peers:
    let addrs =
      if quic:
        peer.quicAddrs()
      else:
        peer.tcpAddrs()
    await node.openConnection(peer, addrs)
  checkUntilTimeout:
    peers.allIt(node.supportsV2(it))

proc newFastV1Service(): AutonatService =
  ## The AutoNAT v1 service of a node, with a short time between two checks.
  let service = DualAutonatService.new(rng()).autonatService
  service.scheduleInterval = Opt.some(chronos.milliseconds(20))
  return service

proc usesAutonatV2(node: Switch): bool =
  return not node.addressManager.verifier.isNil()

proc setRemoteAddr(node, peer: Switch, address: string) =
  ## Gives the outbound connection to `peer` a different remote address.
  let muxer = node.connManager.selectMuxer(peer.id(), Direction.Out)
  muxer.connection.observedAddr = Opt.some(MultiAddress.init(address).get())

proc checkAddresses(node: Switch) {.async.} =
  ## Runs one check of all the addresses with AutoNAT v2.
  let manager = node.addressManager
  checkUntilTimeout:
    not manager.verifying
  manager.triggerVerification()
  checkUntilTimeout:
    not manager.verifying

proc addConfirmedAddr(node: Switch): Future[MultiAddress] {.async.} =
  ## Adds an address that peers observed and that AutoNAT v2 confirmed.
  ## libp2p takes this multicast address for a public one, and TCP cannot dial it.
  let address = MultiAddress.init("/ip4/239.255.0.1/tcp/4001").get()
  node.addressManager.add(address, AddrSource.Identify)
  node.addressManager.update(address, AddrState.Confirmed)
  await node.peerInfo.update()
  return address

proc learnPublicAddr(node: Switch): MultiAddress =
  ## Four peers report the public IP address of the node, and this returns its TCP one.
  for i in 1 .. 4:
    let observed = MultiAddress.init("/ip4/93.184.216.34/tcp/4001").get()
    let observer = MultiAddress.init("/ip4/198.51.100." & $i & "/tcp/4001").get()
    let peerId = PeerId.init(generateSecp256k1Key()).get()
    check node.addressManager.addObservation(peerId, observed, observer)
  return node.addressManager.externalAddrFor(node.tcpAddrs()[0])

proc reportV1(
    dual: DualAutonatService, node: Switch, reachability: NetworkReachability
) {.async.} =
  ## Gives AutoNAT v1 a result, as `AutonatService` does after an answer.
  let service = dual.autonatService
  service.networkReachability = reachability
  let confidence =
    if reachability == NetworkReachability.Unknown:
      Opt.none(float)
    else:
      Opt.some(1.0)
  await service.reachabilityObservers.notify(reachability, confidence)
  await node.peerInfo.update()

proc addUpdateHold(node: Switch): UpdateHold =
  let hold = UpdateHold(release: newAsyncEvent())
  node.addressManager.addMapper(
    proc(
        addrs: seq[MultiAddress]
    ): Future[seq[MultiAddress]] {.async: (raises: [CancelledError]).} =
      # A start and a stop of AutoNAT v2 update the addresses without a verifier.
      if hold.armed and not node.usesAutonatV2():
        hold.armed = false
        await hold.release.wait()
      return addrs,
    AddrSource.Listen,
  )
  return hold

proc disconnectHandlers(node: Switch): int =
  return node.connManager.connEvents[ConnEventKind.Disconnected].len

proc startAll(switches: seq[Switch]) {.async.} =
  await allFutures(switches.mapIt(it.start()))

proc stopAll(switches: seq[Switch]) {.async.} =
  await allFutures(switches.mapIt(it.stop()))

procSuite "Dual-Stack AutoNAT":
  asyncTest "AutoNAT v1 asks a peer that is connected over TCP from a free port":
    let (node, peer) = (newNode(), newPeer())
    let stub = peer.mountAutonatStub()
    await startAll(@[node, peer])
    defer:
      await stopAll(@[node, peer])

    await node.openConnection(peer, peer.tcpAddrs())
    let dialed = await WakuAutonatClient.new().dialMe(node, peer.id())
    check:
      dialed == loopbackAddr("/tcp/1")
      stub.requests == 1

  asyncTest "AutoNAT v1 does not ask a peer that has a QUIC connection":
    let (node, peer) = (newNode(), newPeer())
    let stub = peer.mountAutonatStub()
    await startAll(@[node, peer])
    defer:
      await stopAll(@[node, peer])

    # The request would go over the first connection, and that one is TCP.
    await node.openConnection(peer, peer.tcpAddrs())
    await node.openConnection(peer, peer.quicAddrs())
    check node.connManager.connCount(peer.id()) == 2
    expect AutonatError:
      discard await WakuAutonatClient.new().dialMe(node, peer.id())
    check stub.requests == 0

  asyncTest "AutoNAT v1 does not ask a peer that is connected from the listen port":
    let (node, peer) = (newNode(), newPeer())
    let stub = peer.mountAutonatStub()
    await startAll(@[node, peer])
    defer:
      await stopAll(@[node, peer])

    # The TCP transport of a node behind a NAT dials from its listen port.
    for transport in node.transports:
      transport.networkReachability = NetworkReachability.NotReachable
    await node.openConnection(peer, peer.tcpAddrs())
    expect AutonatError:
      discard await WakuAutonatClient.new().dialMe(node, peer.id())
    check stub.requests == 0

  asyncTest "AutoNAT v1 does not ask a peer that is connected over a relay":
    let
      relay = newWakuSwitch(rng = rng(), circuitRelay = Relay.new())
      relayClient = RelayClient.new()
      node = newWakuSwitch(rng = rng(), circuitRelay = relayClient)
      peer = newPeer()
      stub = peer.mountAutonatStub()
    await startAll(@[relay, node, peer])
    defer:
      await stopAll(@[relay, node, peer])

    await peer.openConnection(relay, relay.tcpAddrs())
    let peerRelayClient =
      RelayClient(peer.ms.handlers.filterIt(it.protocol of RelayClient)[0].protocol)
    discard await peerRelayClient.reserve(relay.id(), relay.tcpAddrs())
    let route = MultiAddress
      .init($relay.tcpAddrs()[0] & "/p2p/" & $relay.id() & "/p2p-circuit")
      .get()
    await node.openConnection(peer, @[route])
    expect AutonatError:
      discard await WakuAutonatClient.new().dialMe(node, peer.id())
    check stub.requests == 0

  asyncTest "AutoNAT v1 does not ask a peer in the local network":
    let (node, peer) = (newNode(), newPeer())
    let stub = peer.mountAutonatStub()
    await startAll(@[node, peer])
    defer:
      await stopAll(@[node, peer])
    await node.openConnection(peer, peer.tcpAddrs())
    let client = WakuAutonatClient.new()

    # The node also listens on an address that is not on loopback.
    node.peerInfo.listenAddrs.add(MultiAddress.init("/ip4/192.168.1.2/tcp/4001").get())
    for address in LanAddresses:
      node.setRemoteAddr(peer, address)
      expect AutonatError:
        discard await client.dialMe(node, peer.id())
    check stub.requests == 0

    node.setRemoteAddr(peer, "/ip4/93.184.216.34/tcp/4001")
    discard await client.dialMe(node, peer.id())
    check stub.requests == 1

  asyncTest "AutoNAT v1 takes one answer from each public IP address in a check":
    let
      (node, peers) = (newNode(), newSeqWith(6, newPeer()))
      client = WakuAutonatClient.new()
      # The first three peers are on one address, and the others are not.
      addresses = [
        "/ip4/93.184.216.34/tcp/4001", "/ip4/93.184.216.34/tcp/4002",
        "/ip6/::ffff:93.184.216.34/tcp/4001", "/ip4/93.184.216.35/tcp/4001",
        "/ip4/93.184.216.36/tcp/4001", "/ip4/93.184.216.37/tcp/4001",
      ]
    for peer in peers:
      discard peer.mountAutonatStub(autonat_v1_types.ResponseStatus.DialError)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    for i, peer in peers:
      await node.openConnection(peer, peer.tcpAddrs())
      node.setRemoteAddr(peer, addresses[i])

    proc answersOf(selected: seq[int]): Future[seq[int]] {.async.} =
      ## Selects these peers in one check, and gives the ones that answered.
      var answered: seq[int]
      for i in selected:
        try:
          discard await client.dialMe(node, peers[i].id())
        except AutonatUnreachableError:
          answered.add(i)
        except AutonatError:
          discard
      return answered

    for (selected, expected) in [
      (@[0, 3, 1, 2], @[0, 3]),
      (@[1, 0, 2, 3], @[1, 3]),
      (@[2, 1], @[2]),
      # The last check did not select this peer, so it waits for the next one.
      (@[0], @[]),
      (@[0], @[0]),
      # A check ends after three answers, so the next vote is from a new check.
      (@[3, 4, 5], @[3, 4, 5]),
      (@[1, 2], @[1]),
    ]:
      let answered = await answersOf(selected)
      check answered == expected

  asyncTest "peers on one public IP address do not outvote a different address":
    let
      (node, honest, liars) = (newNode(), newPeer(), newSeqWith(3, newPeer()))
      honestStub = honest.mountAutonatStub(autonat_v1_types.ResponseStatus.DialError)
      liarStubs = liars.mapIt(it.mountAutonatStub())
      v1 = newFastV1Service()
    await startAll(@[node, honest] & liars)
    defer:
      await v1.stop(node)
      await stopAll(@[node, honest] & liars)
    await node.openConnection(honest, honest.tcpAddrs())
    node.setRemoteAddr(honest, "/ip4/93.184.216.35/tcp/4001")
    for liar in liars:
      await node.openConnection(liar, liar.tcpAddrs())
      node.setRemoteAddr(liar, "/ip4/93.184.216.34/tcp/4001")
    var results: seq[NetworkReachability]
    discard v1.reachabilityObservers.add(
      proc(
          reachability: NetworkReachability,
          confidence: Opt[float],
          dialBackAddr: Opt[MultiAddress],
      ) {.async: (raises: [CancelledError]).} =
        results.add(reachability)
    )

    await v1.start(node)
    checkUntilTimeout:
      honestStub.requests >= 10
    check:
      results.len == 0
      # The present check can have one of the two answers.
      liarStubs.mapIt(it.requests).foldl(a + b) in
        honestStub.requests - 1 .. honestStub.requests + 1

  asyncTest "the peers on one public IP address give AutoNAT v1 a result":
    let
      (node, peers, v1) = (newNode(), newSeqWith(2, newPeer()), newFastV1Service())
      stubs =
        peers.mapIt(it.mountAutonatStub(autonat_v1_types.ResponseStatus.DialError))
    await startAll(node & peers)
    defer:
      await v1.stop(node)
      await stopAll(node & peers)
    for peer in peers:
      await node.openConnection(peer, peer.tcpAddrs())
      node.setRemoteAddr(peer, "/ip4/93.184.216.34/tcp/4001")

    await v1.start(node)
    checkUntilTimeout:
      v1.networkReachability == NetworkReachability.NotReachable
    # The other peer answers when the one that answered last leaves.
    await node.disconnect(peers[0].id())
    let requests = stubs[1].requests
    checkUntilTimeout:
      stubs[1].requests > requests

  asyncTest "AutoNAT v2 verifies TCP and not QUIC with peers that are on QUIC":
    let (node, peers) = (newNode(), newV2Peers(2))
    let client = node.mountV2Client()
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)

    await node.connectV2(peers, quic = true)
    let response = await client.sendDialRequest(peers[0].id(), node.tcpAddrs())
    check response.reachability == NetworkReachability.Reachable
    expect AutonatV2Error:
      discard await client.sendDialRequest(peers[0].id(), node.quicAddrs())

  asyncTest "AutoNAT v2 verifies QUIC with peers that are on TCP":
    let (node, peers) = (newNode(), newV2Peers(2))
    let client = node.mountV2Client()
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)

    await node.connectV2(peers)
    let response = await client.sendDialRequest(peers[0].id(), node.quicAddrs())
    check response.reachability == NetworkReachability.Reachable

  asyncTest "AutoNAT v2 verifies QUIC and not TCP with peers on the listen port":
    let (node, peers) = (newNode(), newV2Peers(2))
    let client = node.mountV2Client()
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)

    # The TCP transport of a node behind a NAT dials from its listen port.
    for transport in node.transports:
      transport.networkReachability = NetworkReachability.NotReachable
    await node.connectV2(peers)
    expect AutonatV2Error:
      discard await client.sendDialRequest(peers[0].id(), node.tcpAddrs())
    let response = await client.sendDialRequest(peers[0].id(), node.quicAddrs())
    check response.reachability == NetworkReachability.Reachable

  asyncTest "AutoNAT v2 uses the answer that two of three peers give":
    for (firewalled, expected) in [
      (1, NetworkReachability.Reachable), (2, NetworkReachability.NotReachable)
    ]:
      let
        node = newNode()
        client = node.mountV2Client()
        firewalledPeers = newSeqWith(firewalled, newPeer())
        peers = firewalledPeers & newV2Peers(3 - firewalled)
      for peer in firewalledPeers:
        discard peer.mountFirewalledV2()
      await startAll(node & peers)
      defer:
        await stopAll(node & peers)

      await node.connectV2(peers)
      let response = await client.sendDialRequest(peers[0].id(), node.tcpAddrs())
      check response.reachability == expected

  asyncTest "AutoNAT v2 ignores a peer that gives no answer":
    proc closeStream(
        stream: Stream, proto: string
    ) {.async: (raises: [CancelledError]).} =
      await stream.close()

    let (node, broken) = (newNode(), newPeer())
    let client = node.mountV2Client()
    broken.mount(LPProtocol.new(@[$AutonatV2Codec.DialRequest], closeStream))
    let peers = broken & newV2Peers(2)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)

    await node.connectV2(peers)
    let response = await client.sendDialRequest(broken.id(), node.tcpAddrs())
    check response.reachability == NetworkReachability.Reachable

  asyncTest "AutoNAT v2 does not ask a peer that also dialed the node":
    let
      node = newNode()
      client = node.mountV2Client()
      peers = newSeqWith(2, newPeer())
      stubs = peers.mapIt(it.mountFirewalledV2())
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)

    await node.connectV2(peers)
    await peers[0].openConnection(node, node.tcpAddrs())
    checkUntilTimeout:
      node.connManager.connCount(peers[0].id()) == 2
    for addrs in [node.tcpAddrs(), node.quicAddrs()]:
      expect AutonatV2Error:
        discard await client.sendDialRequest(peers[0].id(), addrs)
    check stubs.mapIt(it.requests) == @[0, 0]

  asyncTest "AutoNAT v2 does not ask a peer in the local network":
    let
      (node, peers) = (newNode(), newSeqWith(2, newPeer()))
      client = node.mountV2Client()
      stubs = peers.mapIt(it.mountFirewalledV2())
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    await node.connectV2(peers)
    let tested = node.tcpAddrs()

    # The node also listens on an address that is not on loopback.
    node.peerInfo.listenAddrs.add(MultiAddress.init("/ip4/192.168.1.2/tcp/4001").get())
    for address in LanAddresses:
      for peer in peers:
        node.setRemoteAddr(peer, address)
      check not hasEnoughV2Peers(node)
      expect AutonatV2Error:
        discard await client.sendDialRequest(peers[0].id(), tested)

    # Two peers must give an answer, so one public peer is not sufficient.
    node.setRemoteAddr(peers[0], "/ip4/93.184.216.34/tcp/4001")
    check not hasEnoughV2Peers(node)
    expect AutonatV2Error:
      discard await client.sendDialRequest(peers[0].id(), tested)
    check stubs.mapIt(it.requests) == @[0, 0]

    node.setRemoteAddr(peers[1], "/ip4/93.184.216.35/tcp/4001")
    discard await client.sendDialRequest(peers[0].id(), tested)
    check:
      hasEnoughV2Peers(node)
      stubs.mapIt(it.requests) == @[1, 1]

  asyncTest "one AutoNAT v2 peer gives no result":
    let (node, firewalled) = (newNode(), newPeer())
    let verifier = AutonatV2Verifier.new(node, node.mountV2Client(), rng())
    let stub = firewalled.mountFirewalledV2()
    await startAll(@[node, firewalled])
    defer:
      await stopAll(@[node, firewalled])

    await node.connectV2(@[firewalled])
    let state = await verifier.verify(node.tcpAddrs()[0])
    check:
      state.isNone()
      stub.requests == 0

  asyncTest "two AutoNAT v2 peers that do not agree give no result":
    let (node, firewalled) = (newNode(), newPeer())
    let client = node.mountV2Client()
    discard firewalled.mountFirewalledV2()
    let peers = firewalled & newV2Peers(1)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)

    await node.connectV2(peers)
    let response = await client.sendDialRequest(firewalled.id(), node.tcpAddrs())
    check response.reachability == NetworkReachability.Unknown

  asyncTest "AutoNAT v2 asks no more than three peers and asks them at the same time":
    let
      node = newNode()
      client = node.mountV2Client()
      peers = newSeqWith(4, newPeer())
      gate = newAsyncEvent()
      stubs = peers.mapIt(it.mountFirewalledV2(gate))
    await startAll(node & peers)
    defer:
      # The switch of a peer waits for its open handlers when it stops.
      gate.fire()
      await stopAll(node & peers)

    await node.connectV2(peers)
    let asked = client.sendDialRequest(peers[0].id(), node.tcpAddrs())
    checkUntilTimeout:
      stubs.mapIt(it.requests).foldl(a + b) == 3
    check not asked.finished()
    gate.fire()
    let response = await asked
    check:
      response.reachability == NetworkReachability.NotReachable
      stubs.mapIt(it.requests).foldl(a + b) == 3

  asyncTest "AutoNAT v2 does not wait for a peer after two equal answers":
    let
      node = newNode()
      client = node.mountV2Client()
      peers = newSeqWith(3, newPeer())
      gate = newAsyncEvent()
      silent = peers[0].mountFirewalledV2(gate)
    for peer in peers[1 .. ^1]:
      discard peer.mountFirewalledV2()
    await startAll(node & peers)
    defer:
      # The switch of a peer waits for its open handlers when it stops.
      gate.fire()
      await stopAll(node & peers)

    await node.connectV2(peers)
    let asked = client.sendDialRequest(peers[0].id(), node.tcpAddrs())
    let response = await asked.wait(FUTURE_TIMEOUT_MEDIUM)
    check:
      response.reachability == NetworkReachability.NotReachable
      silent.requests == 1
    # The request to the silent peer ends too.
    checkUntilTimeout:
      client.expectedNonces.len == 0

  asyncTest "AutoNAT v2 waits a short time for the end of the dial-back connections":
    for (closesDialBack, connections) in [(true, 1), (false, 2)]:
      let
        node = newNode()
        client = node.mountV2Client()
        peers = newSeqWith(2, newPeer())
        gate = newAsyncEvent()
        stubs = peers.mapIt(it.mountFirewalledV2(gate))
      await startAll(node & peers)
      defer:
        # The switch of a peer waits for its open handlers when it stops.
        gate.fire()
        await stopAll(node & peers)

      await node.connectV2(peers)
      let asked = client.sendDialRequest(peers[0].id(), node.tcpAddrs())
      checkUntilTimeout:
        stubs.allIt(it.requests == 1)
      # The stubs dial nothing, so the test opens the dial-back connections.
      for peer in peers:
        await peer.openConnection(node, node.tcpAddrs())
      checkUntilTimeout:
        peers.allIt(node.connManager.connCount(it.id()) == 2)

      proc closeAfterAnswers(servers: seq[Switch]) {.async.} =
        while client.expectedNonces.len > 0:
          await stepsAsync(1)
        for server in servers:
          await node.connManager.selectMuxer(server.id(), Direction.In).close()

      # A server closes its dial-back connection after its answer.
      let closing = closeAfterAnswers(
        if closesDialBack:
          peers
        else:
          @[]
      )
      gate.fire()
      let response = await asked.wait(FUTURE_TIMEOUT_MEDIUM)
      check:
        response.reachability == NetworkReachability.NotReachable
        peers.allIt(node.connManager.connCount(it.id()) == connections)
      await closing

  asyncTest "AutoNAT v2 asks only as many peers as there are free incoming slots":
    # One of the slots stays free for a peer that connects at the same time.
    for (slots, expected) in [(2, 0), (3, 2)]:
      let
        node = newNode(maxIn = slots, maxOut = 10)
        client = node.mountV2Client()
        peers = newSeqWith(3, newPeer())
        stubs = peers.mapIt(it.mountFirewalledV2())
      await startAll(node & peers)
      defer:
        await stopAll(node & peers)

      await node.connectV2(peers)
      try:
        discard await client.sendDialRequest(peers[0].id(), node.tcpAddrs())
      except AutonatV2Error:
        check expected == 0
      check stubs.mapIt(it.requests).foldl(a + b) == expected

  asyncTest "AutoNAT v2 selects each public IP address with the same probability":
    const rounds = 1000
    let
      # The free incoming slots allow one peer in each round.
      node = newNode(maxIn = 2, maxOut = 20)
      client = node.mountV2Client()
      (sameIp, other) = (newV2Peers(10), newPeer(autonatV2 = true))
      peers = sameIp & other
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    await node.connectV2(peers)
    for peer in sameIp:
      node.setRemoteAddr(peer, "/ip4/93.184.216.34/tcp/4001")
    node.setRemoteAddr(other, "/ip4/93.184.216.35/tcp/4001")

    # The verifier of libp2p selects each peer ID with the same probability.
    var counts: CountTable[PeerId]
    for round in 0 ..< rounds:
      let pid = peers[round mod peers.len].id()
      for selected in client.selectPeers(pid, node.tcpAddrs()):
        counts.inc(selected)
    check:
      toSeq(counts.values).foldl(a + b) == rounds
      # The mean is 500, and the limits are five standard deviations from it.
      counts.getOrDefault(other.id()) in 421 .. 579
      peers.allIt(it.id() in counts)

  asyncTest "AutoNAT v2 asks the peer that the verifier selects for its IP address":
    let
      (node, peers) = (newNode(), newV2Peers(3))
      client = node.mountV2Client()
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    await node.connectV2(peers)
    for peer in peers[0 .. 1]:
      node.setRemoteAddr(peer, "/ip4/93.184.216.34/tcp/4001")

    for _ in 0 ..< 20:
      for pid in peers[0 .. 1].mapIt(it.id()):
        let selected = client.selectPeers(pid, node.tcpAddrs())
        check selected.toHashSet() == [pid, peers[2].id()].toHashSet()

  asyncTest "AutoNAT v2 asks one peer of each public IP address":
    for (first, second, isOneVote) in [
      ("/ip4/93.184.216.34/tcp/4001", "/ip4/93.184.216.34/udp/4002/quic-v1", true),
      ("/ip4/93.184.216.34/tcp/4001", "/ip6/::ffff:93.184.216.34/tcp/4001", true),
      ("/ip4/93.184.216.34/tcp/4001", "/ip4/93.184.216.35/tcp/4001", false),
      # The first 56 bits of an IPv6 address are its group.
      ("/ip6/2606:2800:220:1::1/tcp/4001", "/ip6/2606:2800:220:ff::1/tcp/4001", true),
      ("/ip6/2606:2800:220:1::1/tcp/4001", "/ip6/2606:2800:220:100::1/tcp/4001", false),
      # On a node that listens only on loopback, each peer has its own vote.
      ("/ip4/127.0.0.1/tcp/4001", "/ip4/127.0.0.1/tcp/4002", false),
    ]:
      let
        (node, peers) = (newNode(), newV2Peers(2))
        client = node.mountV2Client()
      await startAll(node & peers)
      defer:
        await stopAll(node & peers)

      await node.connectV2(peers)
      node.setRemoteAddr(peers[0], first)
      node.setRemoteAddr(peers[1], second)
      if isOneVote:
        expect AutonatV2Error:
          discard await client.sendDialRequest(peers[1].id(), node.tcpAddrs())
      else:
        let response = await client.sendDialRequest(peers[1].id(), node.tcpAddrs())
        check response.reachability == NetworkReachability.Reachable

  asyncTest "a confirmed address becomes unreachable after two failed checks in a row":
    let
      node = newNode()
      client = node.mountV2Client()
      firewalled = newSeqWith(4, newPeer())
      open = newV2Peers(2)
      peers = firewalled & open
    for peer in firewalled:
      discard peer.mountFirewalledV2()
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    let
      manager = node.addressManager
      (tcp, quic) = (node.tcpAddrs()[0], node.quicAddrs()[0])
    for address in [tcp, quic]:
      check manager.update(address, AddrState.Confirmed)

    proc askAbout(
        address: MultiAddress, asked: seq[Switch]
    ): Future[NetworkReachability] {.async.} =
      let response = await client.sendDialRequest(asked[0].id(), @[address])
      return response.reachability

    proc leave(left: seq[Switch]) {.async.} =
      for peer in left:
        await node.disconnect(peer.id())

    await node.connectV2(firewalled[0 .. 1])
    let firstFailure = await askAbout(tcp, firewalled[0 .. 1])
    check firstFailure == NetworkReachability.Unknown
    await leave(firewalled[0 .. 1])

    # A successful check starts the count of the failures again.
    await node.connectV2(open)
    let success = await askAbout(tcp, open)
    check success == NetworkReachability.Reachable
    await leave(open)

    await node.connectV2(firewalled[2 .. 3])
    var answers: seq[NetworkReachability]
    for address in [tcp, quic, tcp]:
      let answer = await askAbout(address, firewalled[2 .. 3])
      answers.add(answer)
    check answers ==
      @[
        NetworkReachability.Unknown, NetworkReachability.Unknown,
        NetworkReachability.NotReachable,
      ]
    check client.pendingUnreachable == [quic].toHashSet()

    # An address that is not confirmed needs one failed check, and no count stays.
    check manager.update(tcp, AddrState.Unverified)
    check manager.update(quic, AddrState.Unverified)
    let unconfirmed = await askAbout(tcp, firewalled[2 .. 3])
    check:
      unconfirmed == NetworkReachability.NotReachable
      client.pendingUnreachable.len == 0

  asyncTest "AutoNAT v2 keeps its result after one failed check":
    let
      (node, open) = (newNode(), newV2Peers(2))
      firewalled = newSeqWith(2, newPeer())
      dual = DualAutonatService.new(rng())
      manager = node.addressManager
      peers = open & firewalled
    for peer in firewalled:
      discard peer.mountFirewalledV2()
    node.services.add(dual)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    let addresses = node.tcpAddrs() & node.quicAddrs()

    await node.connectV2(open)
    checkUntilTimeout:
      manager.confirmedAddrs() == addresses
    await node.connectV2(firewalled)
    for peer in open:
      await node.disconnect(peer.id())
    await node.checkAddresses()
    check:
      manager.confirmedAddrs() == addresses
      dual.reachabilityObservers.lastReachability == NetworkReachability.Reachable

    # A new start of the service also starts the count of the failures again.
    await dual.stop(node)
    await dual.start(node)
    checkUntilTimeout:
      node.usesAutonatV2()
      not manager.verifying
    check:
      manager.confirmedAddrs() == addresses
      dual.reachabilityObservers.lastReachability == NetworkReachability.Reachable

    await node.checkAddresses()
    check:
      manager.confirmedAddrs().len == 0
      dual.reachabilityObservers.lastReachability == NetworkReachability.NotReachable

  asyncTest "AutoNAT v2 starts with two outbound peers that support it":
    let
      node = newNode()
      dual = DualAutonatService.new(rng())
      (v1Peer, inboundPeer) = (newPeer(), newPeer(autonatV2 = true))
      v2Peers = newV2Peers(2)
      peers = @[v1Peer, inboundPeer] & v2Peers
    node.services.add(dual)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)

    await node.openConnection(v1Peer, v1Peer.tcpAddrs())
    await inboundPeer.openConnection(node, node.tcpAddrs())
    await node.connectV2(v2Peers[0 .. 0])
    checkUntilTimeout:
      node.peerStore[ProtoBook][v1Peer.id()].len > 0
      node.supportsV2(inboundPeer)
    check:
      dual.syncFut.isNil()
      not node.usesAutonatV2()

    await node.connectV2(v2Peers[1 .. 1])
    checkUntilTimeout:
      node.usesAutonatV2()

  asyncTest "AutoNAT v2 needs peers on two public IP addresses":
    let
      (node, peers) = (newNode(), newV2Peers(3))
      dual = DualAutonatService.new(rng())
    await startAll(node & peers)
    defer:
      await dual.stop(node)
      await stopAll(node & peers)

    await node.connectV2(peers[0 .. 1])
    for peer in peers[0 .. 1]:
      node.setRemoteAddr(peer, "/ip4/93.184.216.34/tcp/4001")
    await dual.start(node)
    check dual.syncFut.isNil()

    await node.connectV2(peers[2 .. 2])
    checkUntilTimeout:
      node.usesAutonatV2()
    await node.disconnect(peers[2].id())
    checkUntilTimeout:
      not node.usesAutonatV2()
    check peers[0 .. 1].allIt(node.isConnected(it.id()))

  asyncTest "a dial-back from a private address does not stop AutoNAT v2":
    let
      (node, peers) = (newNode(), newV2Peers(2))
      dual = DualAutonatService.new(rng())
    await startAll(node & peers)
    defer:
      await dual.stop(node)
      await stopAll(node & peers)
    await node.connectV2(peers)
    for i, peer in peers:
      node.setRemoteAddr(peer, "/ip4/93.184.216." & $(34 + i) & "/tcp/4001")
    # The node also listens on an address that is not on loopback.
    # The system refuses each TCP connection to this one, and sends no packet.
    node.peerInfo.listenAddrs.add(MultiAddress.init("/ip4/239.255.0.1/tcp/4001").get())

    # The dial-backs come from loopback, as they come from the bridge with Docker.
    await dual.start(node)
    checkUntilTimeout:
      dual.reachabilityObservers.lastReachability == NetworkReachability.Reachable
    await node.checkAddresses()
    check:
      dual.v2Running
      node.usesAutonatV2()

  asyncTest "AutoNAT v2 can start while the switch reports an event":
    let
      node = newNode()
      dual = DualAutonatService.new(rng())
      peers = newSeqWith(2, newPeer())
    node.services.add(dual)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)

    # The start adds its own handler of the event that this handler gets.
    node.addPeerEventHandler(
      proc(peerId: PeerId, event: PeerEvent) {.async: (raises: [CancelledError]).} =
        let protocols = node.peerStore[ProtoBook][peerId]
        node.peerStore[ProtoBook][peerId] = protocols & $AutonatV2Codec.DialRequest,
      PeerEventKind.Identified,
    )
    await node.connectV2(peers)
    checkUntilTimeout:
      node.usesAutonatV2()

  asyncTest "AutoNAT v2 does not start with peers that are connected over a relay":
    let
      relay = newWakuSwitch(rng = rng(), circuitRelay = Relay.new())
      node = newWakuSwitch(rng = rng(), circuitRelay = RelayClient.new())
      dual = DualAutonatService.new(rng())
      peers = newV2Peers(2)
    node.services.add(dual)
    await startAll(@[relay, node] & peers)
    defer:
      await stopAll(@[relay, node] & peers)

    for peer in peers:
      await peer.openConnection(relay, relay.tcpAddrs())
      let relayClient =
        RelayClient(peer.ms.handlers.filterIt(it.protocol of RelayClient)[0].protocol)
      discard await relayClient.reserve(relay.id(), relay.tcpAddrs())
      let route = MultiAddress
        .init($relay.tcpAddrs()[0] & "/p2p/" & $relay.id() & "/p2p-circuit")
        .get()
      await node.openConnection(peer, @[route])
    checkUntilTimeout:
      peers.allIt(node.supportsV2(it))
    check:
      dual.syncFut.isNil()
      not node.usesAutonatV2()

  asyncTest "AutoNAT v2 starts with peers that are already connected":
    let
      node = newNode()
      dual = DualAutonatService.new(rng())
      (peers, latePeer) = (newV2Peers(2), newPeer(autonatV2 = true))
    await startAll(@[node, latePeer] & peers)
    defer:
      await stopAll(@[node, latePeer] & peers)

    await node.connectV2(peers)
    await dual.start(node)
    checkUntilTimeout:
      node.usesAutonatV2()

    await dual.stop(node)
    check not node.usesAutonatV2()
    await node.connectV2(@[latePeer])
    check:
      dual.syncFut.isNil()
      not node.usesAutonatV2()

  asyncTest "two AutoNAT v2 peers verify the TCP address and the QUIC address":
    let
      (node, peers) = (newNode(), newV2Peers(2))
      dual = DualAutonatService.new(rng())
    node.services.add(dual)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)

    await node.connectV2(peers)
    checkUntilTimeout:
      node.addressManager.confirmedAddrs() == node.tcpAddrs() & node.quicAddrs()

  asyncTest "AutoNAT v1 decides again when an AutoNAT v2 peer leaves":
    let
      (node, peers) = (newNode(), newV2Peers(2))
      dual = DualAutonatService.new(rng())
    node.services.add(dual)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    proc lastResult(): NetworkReachability =
      return dual.reachabilityObservers.lastReachability

    await dual.autonatService.reachabilityObservers.notify(
      NetworkReachability.NotReachable, Opt.some(1.0)
    )
    await node.connectV2(peers)
    checkUntilTimeout:
      lastResult() == NetworkReachability.Reachable

    await node.disconnect(peers[0].id())
    checkUntilTimeout:
      lastResult() == NetworkReachability.NotReachable
    check:
      not node.usesAutonatV2()
      node.addressManager.candidates().allIt(it.state == AddrState.Unverified)

    # AutoNAT v2 gives its result again, although the result is the same as before.
    await node.connectV2(peers[0 .. 0])
    checkUntilTimeout:
      lastResult() == NetworkReachability.Reachable

  asyncTest "a confirmed address stays announced until AutoNAT v1 has a result":
    let
      (node, peers) = (newNode(), newV2Peers(2))
      dual = DualAutonatService.new(rng())
      v1 = dual.autonatService.reachabilityObservers
    node.services.add(dual)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    proc lastResult(): NetworkReachability =
      return dual.reachabilityObservers.lastReachability

    await node.connectV2(peers)
    checkUntilTimeout:
      lastResult() == NetworkReachability.Reachable
    let address = await node.addConfirmedAddr()
    check address in node.peerInfo.addrs

    await node.disconnect(peers[0].id())
    checkUntilTimeout:
      not dual.v2Running
      dual.syncFut.finished()
    check:
      not node.usesAutonatV2()
      lastResult() == NetworkReachability.Reachable
      address in node.peerInfo.addrs

    # An observer of the result can use the addresses of the node at once.
    var addrsOfResult: seq[MultiAddress]
    discard dual.reachabilityObservers.add(
      proc(
          reachability: NetworkReachability,
          confidence: Opt[float],
          dialBackAddr: Opt[MultiAddress],
      ) {.async: (raises: [CancelledError]).} =
        addrsOfResult = node.peerInfo.addrs
    )
    await v1.notify(NetworkReachability.NotReachable, Opt.some(1.0))
    check:
      lastResult() == NetworkReachability.NotReachable
      addrsOfResult == node.tcpAddrs() & node.quicAddrs()
      node.peerInfo.addrs == addrsOfResult

  asyncTest "a confirmed address stays announced when AutoNAT v2 starts again":
    let
      (node, peers) = (newNode(), newV2Peers(3))
      dual = DualAutonatService.new(rng())
      v1 = dual.autonatService.reachabilityObservers
    node.services.add(dual)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    proc lastResult(): NetworkReachability =
      return dual.reachabilityObservers.lastReachability

    await node.connectV2(peers[0 .. 1])
    checkUntilTimeout:
      lastResult() == NetworkReachability.Reachable
    let address = await node.addConfirmedAddr()
    await node.disconnect(peers[0].id())
    checkUntilTimeout:
      not dual.v2Running

    await node.connectV2(peers[2 .. 2])
    checkUntilTimeout:
      node.usesAutonatV2()
      dual.v2Reachability == NetworkReachability.Reachable
    # The result of AutoNAT v2 has priority again.
    await v1.notify(NetworkReachability.NotReachable, Opt.some(1.0))
    check:
      lastResult() == NetworkReachability.Reachable
      address in node.peerInfo.addrs

    await node.disconnect(peers[2].id())
    checkUntilTimeout:
      lastResult() == NetworkReachability.NotReachable
    check address notin node.peerInfo.addrs

  asyncTest "the TCP address of AutoNAT v1 stays announced until AutoNAT v2 has a result":
    let
      (node, peers) = (newNode(), newSeqWith(2, newPeer()))
      dual = DualAutonatService.new(rng())
      gate = newAsyncEvent()
      stubs = peers.mapIt(it.mountFirewalledV2(gate))
    node.services.add(dual)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    let
      tcpAddr = node.learnPublicAddr()
      quicAddr = node.addressManager.externalAddrFor(node.quicAddrs()[0])

    await dual.reportV1(node, NetworkReachability.Reachable)
    check node.peerInfo.addrs == @[tcpAddr, quicAddr]

    # The check of AutoNAT v2 is open, and it has no answer yet.
    await node.connectV2(peers)
    checkUntilTimeout:
      stubs.allIt(it.requests == 1)
    await node.peerInfo.update()
    check node.peerInfo.addrs == @[tcpAddr]

    # The result of AutoNAT v2 has priority.
    gate.fire()
    checkUntilTimeout:
      dual.v2Reachability == NetworkReachability.NotReachable
    check node.peerInfo.addrs.len == 0

  asyncTest "the TCP address of AutoNAT v1 stays announced while its answers differ":
    let
      node = newNode()
      dual = DualAutonatService.new(rng())
    node.services.add(dual)
    await node.start()
    defer:
      await node.stop()
    let
      listenAddrs = node.peerInfo.addrs
      configured = MultiAddress.init("/ip4/1.2.3.4/tcp/4001").get()
      tcpAddr = node.learnPublicAddr()

    await dual.reportV1(node, NetworkReachability.Reachable)
    await dual.reportV1(node, NetworkReachability.Unknown)
    check:
      dual.reachabilityObservers.lastReachability == NetworkReachability.Reachable
      tcpAddr in node.peerInfo.addrs
      dual.withExternalTcp(@[configured]) == @[configured]

    await dual.reportV1(node, NetworkReachability.NotReachable)
    check node.peerInfo.addrs == listenAddrs

    await dual.reportV1(node, NetworkReachability.Reachable)
    await dual.stop(node)
    check:
      node.peerInfo.addrs == listenAddrs
      node.addressManager.mapperSources().len == 0

  asyncTest "the node logs one notice when AutoNAT has peers and no result":
    for (hasPeer, hasResult, expected) in [
      (true, false, 1), (true, true, 0), (false, false, 0)
    ]:
      let
        (node, peer) = (newNode(), newPeer())
        dual = DualAutonatService.new(rng(), noResultDelay = chronos.milliseconds(50))
        notices = countLogs("AutoNAT has no result yet")
      await startAll(@[node, peer])
      defer:
        notices.stop()
        await dual.stop(node)
        await stopAll(@[node, peer])

      if hasPeer:
        await node.openConnection(peer, peer.tcpAddrs())
      await dual.start(node)
      if hasResult:
        await dual.autonatService.reachabilityObservers.notify(
          NetworkReachability.NotReachable, Opt.some(1.0)
        )
      checkUntilTimeout:
        dual.noResultNotice.finished()
      check notices.count == expected

  asyncTest "a stop ends the wait for the notice":
    let
      (node, peer) = (newNode(), newPeer())
      dual = DualAutonatService.new(rng())
    await startAll(@[node, peer])
    defer:
      await stopAll(@[node, peer])
    await node.openConnection(peer, peer.tcpAddrs())
    let notices = countLogs("AutoNAT has no result yet")
    defer:
      notices.stop()

    await dual.start(node)
    let notice = dual.noResultNotice
    check not notice.finished()
    await dual.stop(node)
    check:
      notice.cancelled()
      notices.count == 0

  asyncTest "AutoNAT v2 stops when only the inbound connection of a peer is left":
    let
      (node, peers, other) = (newNode(), newV2Peers(2), newPeer())
      dual = DualAutonatService.new(rng())
      peerId = peers[0].id()
      otherLeft = newAsyncEvent()
    dual.v2StopGrace = chronos.minutes(1)
    node.services.add(dual)
    await startAll(@[node, other] & peers)
    defer:
      await stopAll(@[node, other] & peers)
    await node.connectV2(peers)
    checkUntilTimeout:
      dual.reachabilityObservers.lastReachability == NetworkReachability.Reachable

    # An inbound connection alongside the outbound one enters the stop grace.
    # AutoNAT v2 stays active during the grace until the outbound conn closes.
    await peers[0].openConnection(node, node.tcpAddrs())
    await node.openConnection(other, other.tcpAddrs())
    node.addConnEventHandler(
      proc(peerId: PeerId, event: ConnEvent) {.async: (raises: [CancelledError]).} =
        if peerId == other.id():
          otherLeft.fire()
      ,
      ConnEventKind.Disconnected,
    )
    let switching = dual.syncFut
    check:
      not switching.isNil()
      not switching.finished()
    await node.disconnect(other.id())
    await otherLeft.wait().wait(FUTURE_TIMEOUT_MEDIUM)
    check:
      dual.syncFut == switching
      node.usesAutonatV2()

    await node.connManager.selectMuxer(peerId, Direction.Out).close()
    checkUntilTimeout:
      not node.usesAutonatV2()
    check node.isConnected(peerId)

  asyncTest "a result of AutoNAT v2 has priority over a result of AutoNAT v1":
    type Report = tuple[reachability: NetworkReachability, confidence: Opt[float]]
    let
      dual = DualAutonatService.new(rng())
      v1 = dual.autonatService.reachabilityObservers
      v2 = dual.autonatV2Service.reachabilityObservers
      (certain, none) = (Opt.some(1.0), Opt.none(float))
    var reports: seq[Report]
    discard dual.reachabilityObservers.add(
      proc(
          reachability: NetworkReachability,
          confidence: Opt[float],
          dialBackAddr: Opt[MultiAddress],
      ) {.async: (raises: [CancelledError]).} =
        reports.add((reachability, confidence))
    )

    await v1.notify(NetworkReachability.Unknown, none)
    await v2.notify(NetworkReachability.Unknown, none)
    check reports.len == 0

    await v1.notify(NetworkReachability.NotReachable, certain)
    await v2.notify(NetworkReachability.Reachable, none)
    await v1.notify(NetworkReachability.NotReachable, certain)
    # AutoNAT v1 decides again while AutoNAT v2 has no result.
    await v2.notify(NetworkReachability.Unknown, none)
    await v1.notify(NetworkReachability.Reachable, certain)
    let expected: seq[Report] = @[
      (NetworkReachability.NotReachable, certain),
      (NetworkReachability.Reachable, none),
      (NetworkReachability.NotReachable, certain),
      (NetworkReachability.Reachable, certain),
    ]
    check reports == expected

  asyncTest "a second start and a second stop do nothing":
    let
      node = newNode()
      dual = DualAutonatService.new(rng())
      stops = countLogs("Stopping AutonatService")
    await node.start()
    defer:
      stops.stop()
      await node.stop()
    let handlersBefore = node.disconnectHandlers()

    # A stop of a service that did not start also does nothing.
    await dual.stop(node)
    check stops.count == 0

    await dual.start(node)
    let notice = dual.noResultNotice
    await dual.start(node)
    check:
      dual.noResultNotice == notice
      node.disconnectHandlers() == handlersBefore + 1

    await dual.stop(node)
    await dual.stop(node)
    check:
      stops.count == 1
      notice.finished()
      node.disconnectHandlers() == handlersBefore

  asyncTest "the next start works after a start that fails":
    let
      node = newNode()
      dual = DualAutonatService.new(rng())
      client = dual.autonatV2Service.client
      codecs = client.codecs
    await node.start()
    defer:
      await dual.stop(node)
      await node.stop()

    let handlersBefore = node.disconnectHandlers()
    # The switch refuses a protocol without a codec.
    client.codecs = @[]
    expect LPError:
      await dual.start(node)
    check:
      not dual.started
      dual.noResultNotice.isNil()
      node.disconnectHandlers() == handlersBefore

    client.codecs = codecs
    await dual.start(node)
    check:
      dual.started
      not dual.noResultNotice.isNil()
      node.disconnectHandlers() == handlersBefore + 1

  asyncTest "the next start works after a cancelled start":
    let
      node = newNode()
      dual = DualAutonatService.new(rng())
    await node.start()
    let hold = node.addUpdateHold()
    defer:
      hold.release.fire()
      await dual.stop(node)
      await node.stop()

    let handlersBefore = node.disconnectHandlers()
    let mappersBefore = node.addressManager.mapperSources()
    # The start of AutoNAT v1 waits for the addresses.
    hold.armed = true
    let starting = dual.start(node)
    checkUntilTimeout:
      not hold.armed
    await starting.cancelAndWait()
    check:
      starting.cancelled()
      not dual.started
      dual.noResultNotice.isNil()
      node.disconnectHandlers() == handlersBefore
      node.addressManager.mapperSources() == mappersBefore

    await dual.start(node)
    check:
      dual.started
      not dual.autonatService.scheduleHandle.isNil()
      node.disconnectHandlers() == handlersBefore + 1

  asyncTest "a cancelled stop still stops AutoNAT v1 and v2 and forgets the result":
    let
      (node, peers) = (newNode(), newV2Peers(2))
      dual = DualAutonatService.new(rng())
    await startAll(node & peers)
    let hold = node.addUpdateHold()
    defer:
      hold.release.fire()
      await stopAll(node & peers)
    await node.connectV2(peers)
    await dual.start(node)
    checkUntilTimeout:
      node.usesAutonatV2()
      dual.syncFut.finished()
    await dual.v1StatusHandler(NetworkReachability.Reachable, Opt.some(1.0))
    check dual.reachabilityObservers.lastReachability == NetworkReachability.Reachable

    # The stop of AutoNAT v2 waits for the addresses.
    hold.armed = true
    let stopping = dual.stop(node)
    checkUntilTimeout:
      not hold.armed
    let cancelled = stopping.cancelAndWait()

    # The stop of AutoNAT v1 also waits for them, while the cancel is open.
    hold.armed = true
    hold.release.fire()
    hold.release.clear()
    checkUntilTimeout:
      not hold.armed
    await stepsAsync(10)
    hold.release.fire()
    await cancelled
    check:
      not node.usesAutonatV2()
      dual.autonatService.scheduleHandle.isNil()
      dual.v1Reachability == NetworkReachability.Unknown
      dual.reachabilityObservers.lastReachability == NetworkReachability.Unknown

  asyncTest "a switch that starts again uses AutoNAT v2 again":
    let
      (node, peers) = (newNode(), newV2Peers(2))
      dual = DualAutonatService.new(rng())
    node.services.add(dual)
    await startAll(node & peers)
    defer:
      await stopAll(node & peers)
    let handlersBefore = node.disconnectHandlers()
    await node.connectV2(peers)
    checkUntilTimeout:
      dual.reachabilityObservers.lastReachability == NetworkReachability.Reachable

    await node.stop()
    check:
      not node.usesAutonatV2()
      dual.reachabilityObservers.lastReachability == NetworkReachability.Unknown

    await node.start()
    check:
      not node.usesAutonatV2()
      node.peerInfo.protocols.count($AutonatV2Codec.DialBack) == 1
      node.disconnectHandlers() == handlersBefore
    # AutoNAT v1 decides, because no result of AutoNAT v2 is left.
    await dual.autonatService.reachabilityObservers.notify(
      NetworkReachability.NotReachable, Opt.some(1.0)
    )
    check dual.reachabilityObservers.lastReachability == NetworkReachability.NotReachable

    await node.connectV2(peers)
    checkUntilTimeout:
      dual.reachabilityObservers.lastReachability == NetworkReachability.Reachable

  asyncTest "a stop ends a start and a stop of AutoNAT v2 that wait":
    let
      (node, peers) = (newNode(), newV2Peers(2))
      dual = DualAutonatService.new(rng())
    node.services.add(dual)
    await startAll(node & peers)
    let hold = node.addUpdateHold()
    defer:
      hold.release.fire()
      await stopAll(node & peers)

    # The start waits for the addresses before it sets the verifier.
    hold.armed = true
    await node.connectV2(peers)
    checkUntilTimeout:
      dual.v2Running
      not hold.armed
    let held = dual.syncFut
    await dual.stop(node)
    check:
      held.finished()
      not dual.v2Running
      not node.usesAutonatV2()

    await dual.start(node)
    checkUntilTimeout:
      node.usesAutonatV2()
      dual.syncFut.finished()

    # The stop waits for the addresses after it removes the verifier.
    # The disconnect also updates the addresses, so it waits for that stop.
    hold.armed = true
    let disconnected = node.disconnect(peers[0].id())
    checkUntilTimeout:
      not node.usesAutonatV2()
      not hold.armed
    let heldAgain = dual.syncFut
    check not heldAgain.finished()
    await dual.stop(node)
    await disconnected
    check:
      heldAgain.finished()
      not dual.v2Running

  asyncTest "AutoNAT v2 stops when a peer leaves during its start":
    let
      (node, peers) = (newNode(), newV2Peers(2))
      dual = DualAutonatService.new(rng())
    node.services.add(dual)
    await startAll(node & peers)
    let hold = node.addUpdateHold()
    defer:
      hold.release.fire()
      await stopAll(node & peers)

    hold.armed = true
    await node.connectV2(peers)
    checkUntilTimeout:
      dual.v2Running
      not hold.armed
    let disconnected = node.disconnect(peers[0].id())
    checkUntilTimeout:
      not node.isConnected(peers[0].id())
    check not dual.syncFut.finished()

    hold.release.fire()
    await disconnected
    await dual.syncFut.wait(FUTURE_TIMEOUT_MEDIUM)
    check:
      not dual.v2Running
      not node.usesAutonatV2()

  asyncTest "the node gets the AutoNAT result with and without a relay client":
    for relayClient in [false, true]:
      var conf = defaultTestKernelConf()
      conf.nodeConf.transport.circuitRelayClient = relayClient
      let waku = (await Waku.new(conf)).expect("Waku.new")
      let services = waku.node.switch.services
      let observers =
        if relayClient:
          HPService(services.filterIt(it of HPService)[0]).reachabilityObservers()
        else:
          DualAutonatService(services.filterIt(it of DualAutonatService)[0]).autonatService.reachabilityObservers
      check waku.node.nodeReachability == NetworkReachability.Unknown
      await observers.notify(NetworkReachability.Reachable, Opt.some(1.0))
      check waku.node.nodeReachability == NetworkReachability.Reachable

  asyncTest "a node without Mix also shows its reachability in a log line and a gauge":
    proc shownReachability(): seq[NetworkReachability] =
      var shown: seq[NetworkReachability]
      for state in NetworkReachability:
        if logos_delivery_node_reachability.value([$state]) == 1:
          shown.add(state)
      return shown

    let
      node = newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"))
      changes = countLogs("Reachability changed")
    defer:
      changes.stop()
    for _ in 0 ..< 2:
      let countBefore = changes.count
      await node.start()
      check shownReachability() == @[NetworkReachability.Unknown]
      for (reachability, count) in [
        (NetworkReachability.NotReachable, 1),
        (NetworkReachability.NotReachable, 1),
        (NetworkReachability.Reachable, 2),
      ]:
        node.setNodeReachability(reachability)
        check:
          shownReachability() == @[reachability]
          changes.count == countBefore + count

      await node.stop()
      check:
        node.nodeReachability == NetworkReachability.Unknown
        shownReachability() == @[NetworkReachability.Unknown]

  asyncTest "a node finds its reachability with AutoNAT v2 servers and keeps them":
    proc shardZero(): seq[uint16] {.gcsafe, raises: [].} =
      return @[DefaultShardId]

    let
      node = newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"))
      dual = DualAutonatService.new(rng())
      servers = newV2Peers(2)
      server = servers[0]
      metadata = WakuMetadata.new(DefaultClusterId, shardZero)
      answerMetadata = metadata.handler
    var metadataRequests = 0
    metadata.handler = proc(
        stream: Stream, proto: string
    ) {.async: (raises: [CancelledError]).} =
      metadataRequests.inc()
      await answerMetadata(stream, proto)
    server.mount(metadata)
    node.mountMetadata(DefaultClusterId, @[DefaultShardId]).expect("metadata mounted")
    node.switch.services.add(dual)
    await allFutures(node.start(), startAll(servers))
    defer:
      await allFutures(node.stop(), stopAll(servers))

    await node.switch.connectV2(servers)
    checkUntilTimeout:
      dual.reachabilityObservers.lastReachability == NetworkReachability.Reachable
    check node.switch.addressManager.confirmedAddrs().anyIt(it.isP2pTcpAddress())

    # The dial-back was a second connection, and the node checks the peer again on it.
    checkUntilTimeout:
      metadataRequests >= 2
      node.switch.connManager.connCount(server.id()) == 1
    check:
      node.switch.isConnected(server.id())
      node.switch.peerStore.peerExists(server.id())

  asyncTest "a configured address stays announced when AutoNAT v2 cannot reach it":
    # libp2p takes this multicast address for a public one.
    # The system refuses each TCP connection to it, and sends no packet.
    let external = parseIpAddress("239.255.0.1")
    let configured = MultiAddress.init(external, tcpProtocol, Port(4001))
    for (extIp, extMultiAddrs) in [
      (Opt.some(external), newSeq[MultiAddress]()), (Opt.none(IpAddress), @[configured])
    ]:
      let
        node = newTestWakuNode(
          generateSecp256k1Key(),
          parseIpAddress("127.0.0.1"),
          extIp = extIp,
          extMultiAddrs = extMultiAddrs,
          quicEnabled = false,
        )
        dual = DualAutonatService.new(rng())
        servers = newV2Peers(2)
        manager = node.switch.addressManager
      node.switch.services.add(dual)
      await allFutures(node.start(), startAll(servers))
      defer:
        await allFutures(node.stop(), stopAll(servers))
      let
        announced = node.announcedAddresses
        external = announced.filterIt(it.getIp() == Opt.some(external))
      check external.len == 1

      # The first server cannot dial the address, and one server gives no result.
      await node.switch.connectV2(servers[0 .. 0])
      check:
        dual.syncFut.isNil()
        dual.reachabilityObservers.lastReachability == NetworkReachability.Unknown

      await node.switch.connectV2(servers[1 .. 1])
      checkUntilTimeout:
        manager.candidates().filterIt(it.state == AddrState.Unreachable).mapIt(
          it.address
        ) == external
      check:
        node.switch.peerInfo.addrs == announced
        node.announcedAddresses == announced

  asyncTest "AutoNAT v2 stops after grace when a v2 peer opens a persistent inbound connection":
    let
      node = newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"))
      dual = DualAutonatService.new(rng(), v2StopGrace = chronos.milliseconds(200))
      servers = newV2Peers(2)
    node.switch.services.add(dual)
    await allFutures(node.start(), startAll(servers))
    defer:
      await allFutures(node.stop(), stopAll(servers))

    await node.switch.connectV2(servers)
    checkUntilTimeout:
      dual.v2Running

    # A persistent inbound connection from one v2 server drops eligible peers to 1.
    await servers[0].connect(
      node.peerInfo.peerId, node.peerInfo.addrs, reuseConnection = false
    )
    checkUntilTimeout:
      not dual.v2Running

  asyncTest "AutoNAT v2 sync does not spin when autonatV2Service start fails":
    let
      node = newTestWakuNode(
        generateSecp256k1Key(), parseIpAddress("127.0.0.1"), quicEnabled = false
      )
      dual = DualAutonatService.new(rng())
      failing = FailingV2Service(
        reachabilityObservers: dual.autonatV2Service.reachabilityObservers,
        client: dual.autonatV2Service.client,
      )
      servers = newV2Peers(2)
    dual.autonatV2Service = failing
    node.switch.services.add(dual)
    await allFutures(node.start(), startAll(servers))
    defer:
      await allFutures(node.stop(), stopAll(servers))

    await node.switch.connectV2(servers)
    checkUntilTimeout:
      not dual.syncFut.isNil() and dual.syncFut.finished()
    check:
      failing.attempts == 1
      not dual.v2Running
