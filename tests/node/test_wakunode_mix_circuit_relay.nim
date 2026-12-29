{.used.}

import std/[importutils, sequtils, sets, tables]
import
  chronos,
  results,
  stew/byteutils,
  testutils/unittests,
  libp2p/[
    address_manager, multiaddress, multicodec, peerid, peerinfo, peerstore, switch, wire
  ],
  libp2p/crypto/crypto,
  libp2p/protocols/connectivity/autonat/types as autonat_types,
  libp2p/protocols/connectivity/relay/[relay as libp2p_relay, utils as relay_utils],
  libp2p/services/autorelayservice,
  libp2p_mix/[curve25519, mix_protocol, serialization, sphinx]
import
  logos_delivery/conf/kernel_conf,
  logos_delivery/waku/[
    waku,
    waku_core,
    waku_mix,
    node/mix_relay_routes,
    node/reachability_service,
    node/relay_reservations,
    node/waku_node {.all.},
    node/waku_node/lightpush,
    node/waku_node/relay,
  ],
  ../testlib/[circuit_relay, log_counter, mix_peers, testasync, wakucore, wakunode]

privateAccess(AutoRelayService)
privateAccess(Waku)
privateAccess(WakuNode)

const
  NumMixCores = 4
  DnsRelay = "/dns4/relay.example.org"
  NoRelayRouteWarning = "Mix has no relay route for its replies"
  UnusableRouteWarning = "Mix cannot use a relay route for its replies"

type CredentialRef = ref object
  value: ReplyCredential

proc withQuic(conf: var KernelConf) {.gcsafe, raises: [].} =
  conf.nodeConf.transport.quic = true

proc withWebSocket(conf: var KernelConf) {.gcsafe, raises: [].} =
  conf.nodeConf.transport.websocket = Opt.some(WebSocketConf(port: Port(0)))

proc announceOnly(
    conf: var KernelConf, addresses: varargs[string]
) {.gcsafe, raises: [].} =
  conf.nodeConf.transport.extMultiAddrs = @addresses
  conf.nodeConf.transport.extMultiAddrsOnly = true

proc withMix(allowAllAddresses: bool, setOptions: SetOptions = nil): SetOptions =
  return proc(conf: var KernelConf) {.gcsafe, raises: [].} =
    conf.protocolsConf.mix.enabled = true
    conf.protocolsConf.mix.allowAllAddresses = allowAllAddresses
    if not setOptions.isNil():
      setOptions(conf)

proc withConfiguredRoutes(
    routes: seq[MultiAddress], maxRelays = DefaultCircuitRelayMaxRelays
): SetOptions =
  ## Mix on a node whose operator set `routes` with `--ext-multiaddr`.
  ## Test nodes run on loopback, so Mix allows private addresses here.
  return withMix(
    allowAllAddresses = true,
    proc(conf: var KernelConf) {.gcsafe, raises: [].} =
      conf.nodeConf.transport.circuitRelayMaxRelays = maxRelays
      conf.nodeConf.transport.extMultiAddrs = routes.mapIt($it),
  )

proc selfHop(waku: Waku): Opt[MultiAddress] =
  return waku.node.wakuMix.selfHop()

proc newReplyBlock(sender, responder: Waku): (SURB, CredentialRef) =
  ## A reply block from `sender` with which `responder` sends one reply.
  var reply = sender.node.wakuMix.createSurb(
    MixDestination.exitNode(responder.peerId())
  ).valueOr:
    raiseAssert "Failed to create a reply block: " & error
  return (reply.surb, CredentialRef(value: move(reply.credential)))

proc hasRelayedConnection(waku: Waku, peers: seq[Waku]): bool =
  return peers.anyIt(
    waku.node.switch.connManager.getConnections(it.peerId()).valueOr(@[]).anyIt(
      it.connection.isRelayed()
    )
  )

procSuite "Mix Replies over a Circuit Relay":
  asyncTest "a node behind NAT gets its Mix replies at its relay":
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(
      client = true, setOptions = withMix(allowAllAddresses = true)
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    let node = sender.node
    let direct = sender.selfHop()
    check direct == Opt.some(node.switch.peerInfo.addrs[0])

    await sender.reserveOn(relay)
    let relayed = Opt.some(relay.routes()[0])
    checkUntilTimeout:
      sender.selfHop() == relayed
    check node.wakuMix.selfHopUsable()

    node.setNodeReachability(NetworkReachability.Reachable)
    check sender.selfHop() == direct
    node.setNodeReachability(NetworkReachability.NotReachable)
    check sender.selfHop() == relayed

    await node.switch.disconnect(relay.peerId())
    checkUntilTimeout:
      sender.selfHop() == direct

  asyncTest "public policy drops non-public and multicast relay routes":
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(
      client = true, setOptions = withMix(allowAllAddresses = false)
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    await sender.reserveOn(relay)
    let relayId = relay.peerId()
    let lan = relayId.routeOver("/ip4/10.0.0.5/tcp/4001")
    let multicast = relayId.routeOver("/ip4/224.0.0.1/tcp/4001")
    let public = relayId.routeOver("/ip4/93.184.216.34/tcp/4001")
    check:
      sender.node.switch.selectMixRoutes([lan, multicast], allowPrivate = false).len == 0
      sender.node.switch.selectMixRoutes([lan, multicast, public], allowPrivate = false) ==
        @[public]
      sender.node.mixRelayRoutes().len == 0

  asyncTest "the address of the connection replaces the DNS name of a relay":
    for (name, transport) in [
      (DnsRelay & "/tcp/4001", TCP_IP4), (DnsRelay & "/udp/4001/quic-v1", QUIC_V1_IP4)
    ]:
      let announced = name
      let relay = await newLoopbackWaku(
        setOptions = proc(conf: var KernelConf) =
          conf.withQuic()
          conf.announceOnly(announced)
      )
      let sender = await newLoopbackWaku(
        client = true, setOptions = withMix(allowAllAddresses = true, withQuic)
      )
      await startNodes(@[relay, sender])
      defer:
        await stopNodes(@[sender, relay])
      let dialed = relay.node.switch.peerInfo.listenAddrs.filterIt(transport.match(it))
      await sender.node.switch.connect(relay.peerId(), dialed)
      await sender.reserveOn(relay)
      checkUntilTimeout:
        sender.selfHop() == Opt.some(relay.peerId().routeOver($dialed[0]))
      check relay.routes() == @[relay.peerId().routeOver(announced)]

  asyncTest "a relay with a TCP address gives a TCP reply route":
    ## A reply has one route, and the Mix node that dials it can run without QUIC.
    for transport in [QUIC_V1_IP4, WebSockets]:
      let relay = await newLoopbackWaku(
        setOptions = proc(conf: var KernelConf) =
          conf.withQuic()
          conf.withWebSocket()
          conf.announceOnly(
            DnsRelay & "/tcp/443/wss",
            DnsRelay & "/udp/4001/quic-v1",
            DnsRelay & "/tcp/4002",
          )
      )
      let sender = await newLoopbackWaku(
        client = true,
        setOptions = withMix(
          allowAllAddresses = true,
          proc(conf: var KernelConf) {.gcsafe, raises: [].} =
            conf.withQuic()
            conf.withWebSocket(),
        ),
      )
      await startNodes(@[relay, sender])
      defer:
        await stopNodes(@[sender, relay])
      let dialed = relay.node.switch.peerInfo.listenAddrs.filterIt(transport.match(it))
      require dialed.len == 1
      await sender.node.switch.connect(relay.peerId(), dialed)
      await sender.reserveOn(relay)
      checkUntilTimeout:
        sender.selfHop() == Opt.some(
          relay.peerId().routeOver("/ip4/127.0.0.1/tcp/4002")
        )

  asyncTest "a TCP address of a different host or dns6 or tls adds no route":
    let relay = await newLoopbackWaku(externalAddress = true, setOptions = withQuic)
    let sender = await newLoopbackWaku(hop = false, setOptions = withQuic)
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    let quic = relay.node.switch.peerInfo.listenAddrs.filterIt(QUIC_V1_IP4.match(it))
    require quic.len == 1
    await sender.node.switch.connect(relay.peerId(), quic)
    let dialed = relay.peerId().routeOver($quic[0])
    let other = relay.peerId().routeOver("/ip4/10.0.0.5/tcp/4001")
    let dns6 = relay.peerId().routeOver("/dns6/relay.example.org/tcp/4002")
    let tls = relay.peerId().routeOver("/dns4/relay.example.org/tcp/4003/tls")
    let stranger = newPeerId().routeOver("/ip4/127.0.0.1/tcp/4001")
    check:
      sender.node.switch.selectMixRoutes(
        [other, dns6, tls, stranger], allowPrivate = true
      ) == @[dialed, other]
      sender.node.switch.selectMixRoutes(
        [other, dns6, tls, stranger], allowPrivate = false
      ).len == 0

  asyncTest "a public route comes first and private routes drop by default":
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(hop = false)
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    await sender.connect(relay)
    let relayId = relay.peerId()
    let lan = relayId.routeOver("/ip4/10.0.0.5/tcp/4001")
    let secure = relayId.routeOver(DnsRelay & "/tcp/443/wss")
    let public = relayId.routeOver("/ip4/93.184.216.34/udp/4001/quic-v1")
    let unknown = newPeerId().routeOver("/ip4/93.184.216.35/tcp/4001")
    check:
      sender.node.switch.selectMixRoutes([lan, secure, unknown, public]) == @[public]
      sender.node.switch.selectMixRoutes(
        [lan, secure, unknown, public], allowPrivate = true
      ) == @[public, relay.routes()[0], lan]

  asyncTest "a route that does not name its relay is no Mix route":
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(hop = false)
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    await sender.connect(relay)
    let unnamed = @[
      address("/ip4/1.2.3.4/tcp/4001/ws/p2p-circuit"),
      address("/ip4/1.2.3.4/udp/4001/quic-v1/ws/p2p-circuit"),
    ]
    let selected =
      sender.node.switch.selectMixRoutes(unnamed & relay.routes(), allowPrivate = true)
    check:
      unnamed.filterIt(it.isMixRoute()).len == 0
      sender.node.switch.selectMixRoutes(unnamed, allowPrivate = true).len == 0
      selected.deduplicate() == relay.routes()

  asyncTest "the address of an inbound connection is no route":
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(hop = false)
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    await sender.connect(relay)
    await relay.node.switch.connect(
      sender.peerId(), sender.node.switch.peerInfo.listenAddrs, reuseConnection = false
    )
    let connManager = sender.node.switch.connManager
    checkUntilTimeout:
      connManager.getConnections(relay.peerId()).valueOr(@[]).len == 2
    let selected =
      sender.node.switch.selectMixRoutes(relay.routes(), allowPrivate = true)
    check selected.deduplicate() == relay.routes()

  asyncTest "a configured relay route without a reservation is not selected":
    let configured = newPeerId().routeOver("/ip4/93.184.216.34/tcp/4001")
    let sender = await newLoopbackWaku(setOptions = withConfiguredRoutes(@[configured]))
    await startNodes(@[sender])
    defer:
      await stopNodes(@[sender])
    let direct = sender.selfHop()
    sender.node.setNodeReachability(NetworkReachability.NotReachable)
    check:
      sender.node.mixRelayRoutes().len == 0
      sender.selfHop() == direct

  asyncTest "a configured name of a relay follows the reservation on the relay":
    let named = DnsRelay & "/tcp/4001"
    let relay = await newLoopbackWaku(
      setOptions = proc(conf: var KernelConf) =
        conf.announceOnly(named)
    )
    let configured = relay.peerId().routeOver(named)
    let sender = await newLoopbackWaku(
      client = true, setOptions = withConfiguredRoutes(@[configured])
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])

    # AutoNAT gives its result before the node is connected to its relay.
    await sender.notifyReachability(NetworkReachability.NotReachable)
    let direct = sender.selfHop()
    require direct.isSome()
    check not direct.get().isCircuitRelayMA()

    # The reservation adds the route that is configured already.
    await sender.reserveOn(relay)
    let dialed = relay.node.switch.peerInfo.listenAddrs[0]
    checkUntilTimeout:
      sender.selfHop() == Opt.some(relay.peerId().routeOver($dialed))
    check relay.routes() == @[configured]

    await sender.node.switch.disconnect(relay.peerId())
    checkUntilTimeout:
      sender.selfHop() == direct

  asyncTest "a connected relay without a reservation gives no reply route":
    let named = DnsRelay & "/tcp/4001"
    let relay = await newLoopbackWaku(
      setOptions = proc(conf: var KernelConf) =
        conf.announceOnly(named)
    )
    let configured = relay.peerId().routeOver(named)
    let sender = await newLoopbackWaku(
      client = true, setOptions = withConfiguredRoutes(@[configured])
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    let direct = sender.selfHop()

    await sender.connect(relay)
    sender.node.setNodeReachability(NetworkReachability.NotReachable)
    check:
      sender.reservations.relays().len == 0
      sender.node.mixRelayRoutes().len == 0
      sender.selfHop() == direct

  asyncTest "a configured route without a reservation cannot replace a lost relay":
    let relay = await newLoopbackWaku(externalAddress = true)
    let configured = newPeerId().routeOver("/ip4/93.184.216.34/tcp/4001")
    let sender = await newLoopbackWaku(
      client = true, setOptions = withConfiguredRoutes(@[configured])
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])

    let direct = sender.selfHop()
    await sender.notifyReachability(NetworkReachability.NotReachable)
    check sender.selfHop() == direct

    await sender.reserveOn(relay)
    checkUntilTimeout:
      sender.selfHop() == Opt.some(relay.routes()[0])

    await sender.node.switch.disconnect(relay.peerId())
    checkUntilTimeout:
      sender.selfHop() == direct

  asyncTest "a reservation selects one of two configured relay routes":
    let relay = await newLoopbackWaku(externalAddress = true)
    let other = await newLoopbackWaku(externalAddress = true)
    await startNodes(@[relay, other])
    defer:
      await stopNodes(@[relay, other])
    # The first route is the better one, because its address is public.
    let first = other.peerId().routeOver("/ip4/93.184.216.34/tcp/4001")
    let reserved = relay.routes()[0]
    let sender = await newLoopbackWaku(
      client = true,
      setOptions = withConfiguredRoutes(@[first, reserved], maxRelays = 1),
    )
    await startNodes(@[sender])
    defer:
      await stopNodes(@[sender])
    let node = sender.node
    let direct = sender.selfHop()

    # Neither an unreserved configured route nor a mere connection grants STOP.
    node.setNodeReachability(NetworkReachability.NotReachable)
    check sender.selfHop() == direct
    await sender.connect(relay)
    node.copyCommittedAddresses()
    check sender.selfHop() == direct

    # The reservation supplies only the route that is configured already.
    let before = node.announcedAddresses
    await sender.reserveOn(relay)
    check:
      sender.selfHop() == Opt.some(reserved)
      node.announcedAddresses.toHashSet() == before.toHashSet()

    # The relay of the first route is up, but it gives no reservation.
    await sender.connect(other)
    node.copyCommittedAddresses()
    check sender.selfHop() == Opt.some(reserved)

    # AutoRelay puts the route of its relay first in the announced addresses.
    check node.announcedAddresses.filterIt(it.isCircuitRelayMA()) == @[reserved, first]
    await node.switch.disconnect(other.peerId())
    await node.switch.disconnect(relay.peerId())
    checkUntilTimeout:
      sender.reservations.relays().len == 0
      sender.selfHop() == direct

  asyncTest "a relay that stops its hop server ends its reply route":
    let named = DnsRelay & "/tcp/4001"
    let relay = await newLoopbackWaku(
      setOptions = proc(conf: var KernelConf) =
        conf.announceOnly(named)
    )
    # The reservation adds no address, so its end removes none.
    let sender = await newLoopbackWaku(
      client = true,
      setOptions = withConfiguredRoutes(@[relay.peerId().routeOver(named)]),
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    await sender.reserveOn(relay)
    let dialed = relay.node.switch.peerInfo.listenAddrs[0]
    check sender.selfHop() == Opt.some(relay.peerId().routeOver($dialed))

    # The relay reports its new protocols with Identify push.
    let protoBook = sender.node.switch.peerStore[ProtoBook]
    protoBook[relay.peerId()] =
      protoBook[relay.peerId()].filterIt(it != relay_utils.RelayV2HopCodec)
    checkUntilTimeout:
      not sender.selfHop().get().isCircuitRelayMA()

  asyncTest "a configured TCP route stays the reply route when its relay adds a QUIC route":
    let relay = await newLoopbackWaku(externalAddress = true, setOptions = withQuic)
    await startNodes(@[relay])
    defer:
      await stopNodes(@[relay])
    let routes = relay.routes()
    let configured = routes.filterIt(it.contains(multiCodec("tcp")).get(false))
    let supplied = routes.filterIt(it.contains(multiCodec("quic-v1")).get(false))
    require configured.len == 1 and supplied.len == 1

    let sender = await newLoopbackWaku(
      client = true,
      setOptions = withMix(
        allowAllAddresses = true,
        proc(conf: var KernelConf) {.gcsafe, raises: [].} =
          conf.withQuic()
          conf.nodeConf.transport.extMultiAddrs = @[$configured[0]],
      ),
    )
    await startNodes(@[sender])
    defer:
      await stopNodes(@[sender])
    let quic = relay.node.switch.peerInfo.listenAddrs.filterIt(QUIC_V1_IP4.match(it))
    await sender.node.switch.connect(relay.peerId(), quic)
    await sender.reserveOn(relay)
    checkUntilTimeout:
      supplied[0] in sender.node.announcedAddresses
    check sender.selfHop() == Opt.some(configured[0])

  test "a relay without a secp256k1 peer ID has no Mix route":
    ## Mix has a fixed size for a peer ID, and an Ed25519 one is one byte shorter.
    const RelayHost = "/ip4/93.184.216.34/tcp/4001"
    let key = crypto.PrivateKey.random(PKScheme.Ed25519, crypto.newRng()).get()
    let foreign = PeerId.init(key).get()
    check:
      newPeerId().routeOver(RelayHost).isMixRoute()
      not foreign.routeOver(RelayHost).isMixRoute()

  asyncTest "a route over an unknown relay is not the last resort":
    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("0.0.0.0"), quicEnabled = false
    )
    let mixKeys = generateKeyPair().expect("mix key pair")
    let mounted = await node.mountMix(DefaultClusterId, mixKeys.privateKey, @[])
    require mounted.isOk()
    await node.start()
    defer:
      await node.stop()
    let direct = node.wakuMix.selfHop()

    let unknown = newPeerId().routeOver("/ip4/93.184.216.34/tcp/4001")
    let announced = unknown & node.switch.peerInfo.addrs
    node.switch.peerInfo.addrs = announced
    node.switch.peerInfo.notifyObservers()
    check:
      node.announcedAddresses == announced
      node.wakuMix.selfHop() == direct

  asyncTest "a healthy node behind NAT logs no warning about its Mix replies":
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(
      client = true, setOptions = withMix(allowAllAddresses = true)
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    let node = sender.node
    let relayed = Opt.some(relay.routes()[0])
    let noRoute = countLogs(NoRelayRouteWarning)
    defer:
      noRoute.stop()
    let unusable = countLogs(UnusableRouteWarning)
    defer:
      unusable.stop()

    # AutoNAT reports the node before AutoRelay gets the reservation.
    await sender.reserveOn(relay)
    checkUntilTimeout:
      sender.selfHop() == relayed
    check node.relaySearch.isNil()

    # A restart of AutoRelay drops the route briefly; stop does not update mix hop.
    let hops = countLogs("Mix self hop set")
    defer:
      hops.stop()
    sender.reachabilityService.requestAutoRelayRefresh(node.switch)
    checkUntilTimeout:
      hops.count == 2
    check:
      sender.selfHop() == relayed
      node.relaySearch.isNil()
    await stopNodes(@[sender])
    check:
      hops.count == 2
      node.relaySearch.isNil()
      noRoute.count == 0
      unusable.count == 0

  asyncTest "a relay route or a reachable node ends the wait for a relay":
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(
      client = true, setOptions = withMix(allowAllAddresses = true)
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    let node = sender.node
    let warnings = countLogs(NoRelayRouteWarning)
    defer:
      warnings.stop()

    await sender.notifyReachability(NetworkReachability.NotReachable)
    let first = node.relaySearch
    require not first.isNil()
    node.copyCommittedAddresses()
    check node.relaySearch == first
    await sender.connect(relay)
    checkUntilTimeout:
      sender.selfHop() == Opt.some(relay.routes()[0])
      first.finished()
    check node.relaySearch.isNil()

    await node.switch.disconnect(relay.peerId())
    checkUntilTimeout:
      not node.relaySearch.isNil()
    let second = node.relaySearch
    node.setNodeReachability(NetworkReachability.Reachable)
    checkUntilTimeout:
      second.finished()
    check node.relaySearch.isNil()

    # The node can become reachable at the moment when the wait ends.
    node.relaySearchTime = chronos.milliseconds(10)
    node.setNodeReachability(NetworkReachability.NotReachable)
    let third = node.relaySearch
    require not third.isNil()
    node.nodeReachability = NetworkReachability.Reachable
    checkUntilTimeout:
      third.finished()
    check warnings.count == 0

  asyncTest "a relay that ends its reservation starts the wait for a relay":
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(
      client = true, setOptions = withMix(allowAllAddresses = true)
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    let node = sender.node
    let warnings = countLogs(UnusableRouteWarning)
    defer:
      warnings.stop()
    await sender.reserveOn(relay)
    checkUntilTimeout:
      sender.selfHop() == Opt.some(relay.routes()[0])

    # AutoRelay reports the end before it drops the route.
    # The relay stays connected.
    let autoRelay = sender.reservations.autoRelayService
    autoRelay.relayPeers.getOrDefault(relay.peerId()).cancelSoon()
    checkUntilTimeout:
      not node.relaySearch.isNil()
    check:
      node.switch.isConnected(relay.peerId())
      not sender.selfHop().get().isCircuitRelayMA()
      warnings.count == 0

  asyncTest "a NAT node with no IPv4 address does not warn before AutoNAT decides":
    let anyInterface = parseIpAddress("0.0.0.0")
    let sender = await newLoopbackWaku(
      client = true,
      setOptions = withMix(
        allowAllAddresses = true,
        proc(conf: var KernelConf) {.gcsafe, raises: [].} =
          conf.nodeConf.transport.address = anyInterface,
      ),
    )
    await startNodes(@[sender])
    defer:
      await stopNodes(@[sender])
    let node = sender.node
    let noAddrWarnings = countLogs("No announced address can carry mix replies")
    defer:
      noAddrWarnings.stop()

    # Before AutoNAT gives a result, missing IPv4 addresses do not emit a startup WARN.
    node.switch.peerInfo.addrs = @[address("/dns4/node.test/tcp/30303")]
    node.switch.peerInfo.notifyObservers()
    check:
      node.wakuMix.selfHopMissing()
      noAddrWarnings.count == 0
      node.relaySearch.isNil()

    # Once AutoNAT reports NotReachable, the node waits for AutoRelay to find a relay.
    await sender.notifyReachability(NetworkReachability.NotReachable)
    check:
      not node.relaySearch.isNil()
      noAddrWarnings.count == 0

  asyncTest "the warning names the address that Mix uses when the wait ends":
    let sender = await newLoopbackWaku(
      client = true, setOptions = withMix(allowAllAddresses = true)
    )
    await startNodes(@[sender])
    defer:
      await stopNodes(@[sender])
    let node = sender.node
    let mapped = address("/ip4/93.184.216.34/tcp/4001")
    let warnings = countLogs(NoRelayRouteWarning)
    defer:
      warnings.stop()
    let current = countLogs(NoRelayRouteWarning, $mapped)
    defer:
      current.stop()

    node.relaySearchTime = chronos.seconds(1)
    await sender.notifyReachability(NetworkReachability.NotReachable)
    let search = node.relaySearch
    require not search.isNil()
    # A router can map a port during the wait.
    let mapper: AddressMapper = proc(
        addrs: seq[MultiAddress]
    ): Future[seq[MultiAddress]] {.async: (raises: [CancelledError]).} =
      return @[mapped]
    node.switch.addressManager.addMapper(mapper, AddrSource.Upnp)
    await node.switch.peerInfo.update()
    check:
      sender.selfHop() == Opt.some(mapped)
      node.relaySearch == search
    checkUntilTimeout:
      search.finished()
    check:
      warnings.count == 1
      current.count == 1

  asyncTest "a node that finds no relay warns one time until it uses one":
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(
      client = true, setOptions = withMix(allowAllAddresses = true)
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    let node = sender.node
    node.relaySearchTime = chronos.milliseconds(100)
    let warnings = countLogs(NoRelayRouteWarning)
    defer:
      warnings.stop()

    await sender.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      warnings.count == 1
    check node.relaySearch.isNil()
    node.setNodeReachability(NetworkReachability.Reachable)
    node.setNodeReachability(NetworkReachability.NotReachable)
    check:
      node.relaySearch.isNil()
      warnings.count == 1

    # A relay route ends the condition, so the next loss is a new one.
    await sender.connect(relay)
    checkUntilTimeout:
      sender.selfHop() == Opt.some(relay.routes()[0])
    await node.switch.disconnect(relay.peerId())
    checkUntilTimeout:
      warnings.count == 2
    await stopNodes(@[sender])
    check node.mixFallbacksWarned == {}

  asyncTest "a node that fails to start does not wait for a relay":
    # No interface has this address, so the bind fails.
    let unassigned = parseIpAddress("192.0.2.1")
    let sender = await newLoopbackWaku(
      client = true,
      setOptions = withMix(
        allowAllAddresses = false,
        proc(conf: var KernelConf) {.gcsafe, raises: [].} =
          conf.nodeConf.transport.forceReachability =
            Opt.some(ForceReachability.Private)
          conf.nodeConf.transport.address = unassigned
          conf.nodeConf.transport.tcpPort = Port(60000),
      ),
    )
    let started = await sender.start()
    check:
      started.isErr()
      sender.node.nodeReachability == NetworkReachability.NotReachable
      sender.node.relaySearch.isNil()

  asyncTest "one warning tells that Mix cannot use the reserved relay route":
    let wsRelay = await newLoopbackWaku(
      setOptions = proc(conf: var KernelConf) =
        conf.withWebSocket()
        conf.announceOnly(DnsRelay & "/tcp/443/wss")
    )
    let relay = await newLoopbackWaku(externalAddress = true)
    let sender = await newLoopbackWaku(
      client = true, setOptions = withMix(allowAllAddresses = true, withWebSocket)
    )
    await startNodes(@[wsRelay, relay, sender])
    defer:
      await stopNodes(@[sender, relay, wsRelay])
    let node = sender.node
    let warnings = countLogs(UnusableRouteWarning)
    defer:
      warnings.stop()

    # Reserve only the WebSocket-only relay whose route Mix cannot encode.
    await sender.notifyReachability(NetworkReachability.NotReachable)
    let wsDialed =
      wsRelay.node.switch.peerInfo.listenAddrs.filterIt(WebSockets.match(it))
    await node.switch.connect(wsRelay.peerId(), wsDialed)
    checkUntilTimeout:
      warnings.count == 1

    # Repeated reachability flips do not repeat the warning while still unusable.
    node.setNodeReachability(NetworkReachability.Reachable)
    node.setNodeReachability(NetworkReachability.NotReachable)
    check warnings.count == 1

    # A usable route ends the condition, so losing it again warns once more.
    await node.switch.connect(relay.peerId(), relay.node.switch.peerInfo.addrs)
    checkUntilTimeout:
      sender.selfHop() == Opt.some(relay.routes()[0])
    check warnings.count == 1
    await node.switch.disconnect(relay.peerId())
    checkUntilTimeout:
      warnings.count == 2
    await stopNodes(@[sender])
    check node.mixFallbacksWarned == {}

  asyncTest "configured Mix relay routes over a reserved relay keep operator order":
    let relay = await newLoopbackWaku(externalAddress = true)
    let routeB = relay.peerId().routeOver("/ip4/93.184.216.99/tcp/4002")
    let routeA = relay.peerId().routeOver("/ip4/93.184.216.11/tcp/4001")
    let sender = await newLoopbackWaku(
      client = true, setOptions = withConfiguredRoutes(@[routeB, routeA])
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])

    await sender.reserveOn(relay)
    let routes = sender.node.mixRelayRoutes()
    let idxB = routes.find(routeB)
    let idxA = routes.find(routeA)
    check:
      idxB >= 0
      idxA > idxB

  asyncTest "unreserved configured relay route warns NoRelayClient when disabled and waits when enabled":
    let configured = newPeerId().routeOver("/ip4/93.184.216.34/tcp/4001")
    let disabledSender = await newLoopbackWaku(
      client = false, setOptions = withConfiguredRoutes(@[configured])
    )
    let enabledSender = await newLoopbackWaku(
      client = true, setOptions = withConfiguredRoutes(@[configured])
    )
    await startNodes(@[disabledSender, enabledSender])
    defer:
      await stopNodes(@[enabledSender, disabledSender])
    let noRouteWarnings = countLogs(NoRelayRouteWarning)
    let unusableWarnings = countLogs(UnusableRouteWarning)
    defer:
      noRouteWarnings.stop()
      unusableWarnings.stop()

    await disabledSender.notifyReachability(NetworkReachability.NotReachable)
    check:
      noRouteWarnings.count == 1
      unusableWarnings.count == 0
      disabledSender.node.relaySearch.isNil()

    await enabledSender.notifyReachability(NetworkReachability.NotReachable)
    check:
      unusableWarnings.count == 0
      not enabledSender.node.relaySearch.isNil()

  asyncTest "a relay route that Mix cannot use has its own warning":
    let relay = await newLoopbackWaku(
      setOptions = proc(conf: var KernelConf) =
        conf.withWebSocket()
        conf.announceOnly(DnsRelay & "/tcp/443/wss")
    )
    let sender = await newLoopbackWaku(
      client = true, setOptions = withMix(allowAllAddresses = true, withWebSocket)
    )
    await startNodes(@[relay, sender])
    defer:
      await stopNodes(@[sender, relay])
    let node = sender.node
    let noRoute = countLogs(NoRelayRouteWarning)
    defer:
      noRoute.stop()
    let unusable = countLogs(UnusableRouteWarning)
    defer:
      unusable.stop()

    # The node waits for a relay, and then a relay gives a route that Mix cannot use.
    await sender.notifyReachability(NetworkReachability.NotReachable)
    let search = node.relaySearch
    require not search.isNil()
    let dialed = relay.node.switch.peerInfo.listenAddrs.filterIt(WebSockets.match(it))
    await node.switch.connect(relay.peerId(), dialed)
    checkUntilTimeout:
      unusable.count == 1
      search.finished()
    check:
      node.relaySearch.isNil()
      noRoute.count == 0

  asyncTest "a node without a relay client warns immediately":
    let sender = await newLoopbackWaku(setOptions = withMix(allowAllAddresses = false))
    await startNodes(@[sender])
    defer:
      await stopNodes(@[sender])
    let warnings = countLogs(NoRelayRouteWarning)
    defer:
      warnings.stop()

    await sender.notifyReachability(NetworkReachability.NotReachable)
    check:
      warnings.count == 1
      sender.node.relaySearch.isNil()

  asyncTest "a node behind NAT gets a Mix reply and a Lightpush answer over its relay":
    let relay = await newLoopbackWaku(externalAddress = true)
    var cores: seq[Waku]
    for _ in 0 ..< NumMixCores:
      let core = await newLoopbackWaku(
        hop = false,
        setOptions = withMix(
          allowAllAddresses = true,
          proc(conf: var KernelConf) {.gcsafe, raises: [].} =
            conf.protocolsConf.lightpush.enabled = true
            conf.nodeConf.transport.dcutr = false,
        ),
      )
      cores.add(core)
    let sender = await newLoopbackWaku(
      relay = false,
      client = true,
      setOptions = withMix(
        allowAllAddresses = true,
        proc(conf: var KernelConf) {.gcsafe, raises: [].} =
          conf.nodeConf.transport.dcutr = false,
      ),
    )
    await startNodes(relay & cores & sender)
    defer:
      await stopNodes(sender & cores & relay)

    proc ignoreMessage(topic: PubsubTopic, message: WakuMessage) {.async.} =
      discard

    for core in cores:
      let subscribed =
        core.node.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), ignoreMessage)
      require subscribed.isOk()

    # No core knows an address of the sender.
    let members = cores.mapIt(
      RemotePeerInfo.init(
        it.peerId(),
        it.node.switch.peerInfo.addrs,
        mixPubKey = it.node.wakuMix.currentMixPubKey(),
      )
    )
    for i, core in cores:
      for j, member in members:
        if i != j:
          core.node.peerManager.addTestMixPeer(member)
    for member in members:
      sender.node.peerManager.addTestMixPeer(member)

    await sender.reserveOn(relay)
    checkUntilTimeout:
      sender.selfHop() == Opt.some(relay.routes()[0])

    let (replyBlock, credential) = sender.newReplyBlock(cores[0])
    let received = newFuture[string]("mix reply")
    let registered = sender.node.wakuMix.registerRawSurbReplyHandler(
      proc(
          reply: RawSurbReply
      ): Future[RawSurbReplyDisposition] {.async: (raises: [CancelledError]).} =
        let message = recoverReply(credential.value, reply).valueOr:
          return RawSurbReplyDisposition.Unhandled
        if not received.finished():
          received.complete(string.fromBytes(message))
        return RawSurbReplyDisposition.Handled
    )
    require registered.isOk()
    defer:
      sender.node.wakuMix.unregisterRawSurbReplyHandler()

    let sent = await cores[0].node.wakuMix.sendSurbReply(replyBlock, toBytes("reply"))
    require sent.isOk()
    let arrived = await received.withTimeout(chronos.seconds(20))
    require arrived
    check:
      received.read() == "reply"
      sender.hasRelayedConnection(cores)

    let message = WakuMessage(
      payload: toBytes("request"),
      contentTopic: DefaultContentTopic,
      timestamp: getNowInNanosecondTime(),
    )
    let published = await sender.node.lightpushPublish(
      Opt.some(DefaultPubsubTopic), message, Opt.some(members[0]), mixify = true
    )
    check published.isOk()
