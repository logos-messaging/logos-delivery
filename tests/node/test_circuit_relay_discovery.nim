{.used.}

import std/[algorithm, importutils, net, sequtils, sets, strutils, tables]
import
  chronos,
  metrics,
  results,
  testutils/unittests,
  eth/p2p/discoveryv5/enr,
  libp2p/[
    address_manager, extended_peer_record, multiaddress, multistream, peerid, peerinfo,
    switch, wire,
  ],
  libp2p/protocols/connectivity/autonat/types as autonat_types,
  libp2p/protocols/connectivity/relay/[client, utils as relay_utils],
  libp2p/protocols/service_discovery,
  libp2p/protocols/service_discovery/types as sd_types,
  libp2p/services/autorelayservice
import
  logos_delivery/conf/kernel_conf,
  logos_delivery/waku/[
    waku,
    waku_core/codecs,
    waku_enr,
    discovery/peer_discovery_interface,
    discovery/self_advertisement,
    discovery/signed_service_record,
    net/net_config,
    net/relay_route,
    node/circuit_relay_client,
    node/delivery_dialer {.all.},
    node/enr_addresses,
    node/peer_manager,
    node/reachability_service,
    node/relay_reservations {.all.},
    node/relay_routes {.all.},
    node/waku_node {.all.},
    requests/node_state_requests,
  ],
  ../testlib/[circuit_relay, futures, log_counter, testasync, wakucore, wakunode]

privateAccess(Waku)
privateAccess(AutoRelayService)
privateAccess(ReachabilityService)
privateAccess(RelayReservations)

type Relays = Table[PeerId, seq[MultiAddress]]

proc shortRoutes(relay: PeerId, count: int): seq[MultiAddress] =
  ## Different routes with public addresses, all shorter than a real one.
  return (1 .. count).toSeq().mapIt(relay.routeOver("/ip4/1.1.1." & $it & "/tcp/1"))

proc silentRelays(relays: varargs[PeerId]): Relays =
  ## Relays that announce no address of their own.
  var addressesOf: Relays
  for relay in relays:
    addressesOf[relay] = @[]
  return addressesOf

proc totalSize(routes: seq[MultiAddress]): int =
  return routes.foldl(a + b.data.buffer.len, 0)

proc multiaddrsOf(record: enr.Record): seq[MultiAddress] =
  return record.toTyped().get().multiaddrs().get(@[])

proc signedAddresses(waku: Waku): seq[MultiAddress] =
  ## The addresses in the record that this node signed for service discovery.
  let advert = waku.node.wakuKademlia.protocol.advertiser.providedAdverts.getOrDefault(
    LogosDeliveryServiceId.hashServiceId()
  )
  let record = SignedExtendedPeerRecord.decode(advert.bytes).valueOr:
    return @[]
  return record.data.addresses.mapIt(it.address)

proc backendAddresses(waku: Waku, peerId: PeerId): Result[seq[MultiAddress], string] =
  ## What an external discovery backend gets for the node with this ID.
  return GetNodeDiscoveryAddresses.request(waku.brokerCtx, peerId)

proc clientReservations(): float64 =
  {.cast(gcsafe).}:
    return logos_delivery_circuit_relay_client_reservations.value()

proc withKademlia(conf: var KernelConf) {.gcsafe, raises: [].} =
  conf.networkConf.discovery.kademlia = true

proc withOneRelay(conf: var KernelConf) {.gcsafe, raises: [].} =
  conf.nodeConf.transport.circuitRelayMaxRelays = 1

proc holdUpdates(waku: Waku, isHeld: proc(): bool {.gcsafe, raises: [].}): AsyncEvent =
  ## While `isHeld`, each update of the addresses waits for the event.
  ## Without a router that answers UPnP, a real update also takes some seconds.
  let released = newAsyncEvent()
  let mapper: AddressMapper = proc(
      addrs: seq[MultiAddress]
  ): Future[seq[MultiAddress]] {.async: (raises: [CancelledError]).} =
    if isHeld():
      await released.wait()
    return addrs
  waku.node.switch.addressManager.addMapper(mapper, AddrSource.Upnp)
  return released

suite "Relay Reservations":
  test "each relay has a share of the inbound STOP streams":
    check:
      [1, 2, 4, 5].mapIt(inboundStopBudget(it)) == [32, 64, 128, 128]
      # Four active relays on a 5-relay client leave room for the fifth relay.
      inboundStopShare(maxRelays = 5, relayCount = 5, activeUsers = 4) == 25
      inboundStopShare(maxRelays = 1, relayCount = 2, activeUsers = 1) == 32
      inboundStopShare(maxRelays = 1, relayCount = 2, activeUsers = 2) == 16

suite "Relay Route Selection":
  test "only a route over a given relay is selected":
    let (used, stranger) = (newPeerId(), newPeerId())
    let route = used.routeOver("/ip4/93.184.216.34/tcp/4001")
    let selected =
      selectRelayRoutes(stranger.shortRoutes(20) & route, silentRelays(used))
    check selected == @[route]

  test "a relay has two routes and the public addresses come first":
    let relay = newPeerId()
    let lan = relay.routeOver("/ip4/10.0.0.1/tcp/4001")
    let quic = relay.routeOver("/ip4/93.184.216.34/udp/4001/quic-v1")
    let tcp = relay.routeOver("/ip4/93.184.216.34/tcp/4001")
    let dns = relay.routeOver("/dns4/relay.example.org/tcp/4001")
    let relays = silentRelays(relay)
    check:
      selectRelayRoutes([lan, quic, tcp, quic, tcp], relays) == @[tcp, quic]
      selectRelayRoutes([lan, dns], relays) == @[dns, lan]

  test "a route that its relay announces comes before a false route":
    let relay = newPeerId()
    let announced = "/ip4/10.0.0.1/tcp/4001"
    let relays: Relays = {relay: @[address(announced)]}.toTable()
    let falseRoutes = relay.shortRoutes(20)
    check selectRelayRoutes(falseRoutes & relay.routeOver(announced), relays) ==
      @[relay.routeOver(announced), falseRoutes[0]]

  test "a relay with many routes leaves room for the other relay":
    let (greedy, modest) = (newPeerId(), newPeerId())
    let many = greedy.shortRoutes(20)
    let one = modest.routeOver("/dns4/a-relay-with-a-long-name.example.org/tcp/4001")
    var relays = silentRelays(modest)
    relays[greedy] = (1 .. 20).toSeq().mapIt(address("/ip4/1.1.1." & $it & "/tcp/1"))
    check selectRelayRoutes(many & one, relays) == @[many[0], one, many[1]]

  test "a route without an address of the relay is dropped":
    let relay = newPeerId()
    let unusable = [
      address("/p2p/" & $relay & "/p2p-circuit"),
      relay.routeOver("/ip4/0.0.0.0/tcp/4001"),
      relay.routeOver("/ip4/93.184.216.34/tcp/0"),
      relay.routeOver("/ip4/1.1.1.1/tcp/1/p2p/" & $newPeerId() & "/p2p-circuit"),
    ]
    check selectRelayRoutes(unusable, silentRelays(relay)).len == 0

  test "a route that does not name its relay is dropped":
    let (relay, tcpHost) = (newPeerId(), "/ip4/1.2.3.4/tcp/4001")
    let malformed = [
      address(tcpHost & "/ws/p2p-circuit"),
      address("/ip4/1.2.3.4/udp/4001/quic-v1/ws/p2p-circuit"),
      address(tcpHost & "/p2p/" & $relay & "/ws/p2p-circuit"),
    ]
    check:
      relay.routeOver(tcpHost).splitRelayRoute() ==
        Opt.some((relay: relay, address: address(tcpHost)))
      malformed.allIt(it.splitRelayRoute().isNone())
      selectRelayRoutes(malformed, silentRelays(relay)).len == 0

  test "a direct address has a network transport and no relay or path":
    let direct = [
      "/ip4/1.2.3.4/tcp/80", "/ip6/2001:db8::1/udp/4001/quic-v1",
      "/dns4/node.example.org/tcp/443/wss", "/dnsaddr/node.example.org",
    ]
    let others = [
      "/ip4/1.2.3.4/tcp/80/unix/x/p2p-circuit",
      "/ip4/1.2.3.4/udp/80/memorytransport/x/p2p-circuit",
      "/ip4/1.2.3.4/tcp/80/p2p/" & $newPeerId() & "/p2p-circuit",
      "/unix/x",
      "/ip4/1.2.3.4",
    ]
    check:
      direct.allIt(address(it).isDirectAddress())
      not others.anyIt(address(it).isDirectAddress())

  test "short dns and multicast routes do not outrank public IPv4 routes":
    let (honest, hostile) = (newPeerId(), newPeerId())
    let honestIp = honest.routeOver("/ip4/93.184.216.34/tcp/4001")
    let hostileDns = hostile.routeOver("/dns4/a/tcp/1")
    let hostileMulticast = hostile.routeOver("/ip4/224.0.0.1/tcp/1")
    let transportlessDns = hostile.routeOver("/dns4/a")
    let relays: Relays = {
      honest: @[address("/ip4/93.184.216.34/tcp/4001")],
      hostile:
        @[address("/dns4/a/tcp/1"), address("/ip4/224.0.0.1/tcp/1"), address("/dns4/a")],
    }.toTable()
    check:
      transportlessDns.splitRelayRoute().isNone()
      selectRelayRoutes([hostileDns, hostileMulticast, honestIp], relays)[0] == honestIp
      selectRelayRoutes([hostileMulticast, hostileDns], relays) ==
        @[hostileDns, hostileMulticast]

  test "the number of routes has a limit":
    var
      relays: Relays
      routes: seq[MultiAddress]
    for _ in 0 .. MaxRelayRoutes:
      let relay = newPeerId()
      relays[relay] = @[]
      routes.add(relay.shortRoutes(1))
    check:
      routes.len == MaxRelayRoutes + 1
      selectRelayRoutes(routes, relays).len == MaxRelayRoutes
      selectRelayRoutes(routes, relays, maxRelays = 1).len == MaxRoutesPerRelay

  test "a route above the size limit leaves the room to a shorter one":
    let (small, large) = (newPeerId(), newPeerId())
    proc namedRoute(nameSize: int): MultiAddress =
      return large.routeOver("/dns4/" & "a".repeat(nameSize) & "/tcp/4001")

    let shorter = small.shortRoutes(2)
    let room = MaxRelayRoutesSize - shorter[0].data.buffer.len
    let nameSize = 200 + room - namedRoute(200).data.buffer.len
    let (fitting, tooLong) = (namedRoute(nameSize), namedRoute(nameSize + 1))
    let relays = silentRelays(small, large)
    check:
      @[shorter[0], fitting].totalSize() == MaxRelayRoutesSize
      selectRelayRoutes(shorter & tooLong, relays) == shorter
      selectRelayRoutes(shorter & fitting, relays) == @[shorter[0], fitting]

  test "an oversized first DNS relay route cannot starve an honest fleet relay":
    let keys = @[newPeerId(), newPeerId()].sortedByIt($it)
    let (hostile, honest) = (keys[0], keys[1])
    let hostileRoute = hostile.routeOver("/dns4/" & "a".repeat(420) & "/tcp/4001")
    let honestRoute = honest.routeOver("/dns4/relay.example.org/tcp/4001")
    let relays = {
      hostile: @[hostileRoute.splitRelayRoute().get().address],
      honest: @[honestRoute.splitRelayRoute().get().address],
    }.toTable()
    check selectRelayRoutes(@[hostileRoute, honestRoute], relays) == @[honestRoute]

  test "ten IPv4 relays keep the top ranked public relay within the 512 byte budget":
    var
      relays: Relays
      routes: seq[MultiAddress]
    let publicRelay = newPeerId()
    let publicRoute = publicRelay.routeOver("/ip4/93.184.216.34/tcp/4001")
    relays[publicRelay] = @[publicRoute.splitRelayRoute().get().address]
    routes.add(publicRoute)
    for i in 1 .. 9:
      let privRelay = newPeerId()
      let privRoute = privRelay.routeOver("/ip4/10.0.0." & $i & "/tcp/4001")
      relays[privRelay] = @[privRoute.splitRelayRoute().get().address]
      routes.add(privRoute)
    let selected = selectRelayRoutes(routes, relays, maxRelays = 10)
    check:
      selected.len > 0
      selected[0] == publicRoute
      selected.totalSize() <= MaxRelayRoutesSize
      selectRelayRoutes(@[publicRoute], relays, maxRelays = high(int)) == @[publicRoute]

  test "the largest set of routes fits in a signed service record":
    let key = generateSecp256k1Key()
    var
      relays: Relays
      routes: seq[MultiAddress]
    for _ in 0 ..< MaxRelayRoutes:
      let relay = newPeerId()
      relays[relay] = @[]
      routes.add(relay.routeOver("/dns4/" & "a".repeat(79) & "/tcp/4001"))
    let selected = selectRelayRoutes(routes, relays)
    let peerInfo = PeerInfo.new(key)
    peerInfo.addrs = selected
    let record = signedServiceRecord(
        peerInfo,
        key,
        selected,
        LogosDeliveryServiceId,
        newSeq[byte](MaxServiceDataSize),
        @[DiscoveredService(id: "/mix/1.0.0", data: newSeq[byte](32))],
      )
      .get()
    check:
      selected.totalSize() == MaxRelayRoutesSize
      record.len <= MaxXPRSize

  test "a dial goes to the second relay before it tries the first one again":
    let (first, second) = (newPeerId(), newPeerId())
    let quic = first.routeOver("/ip4/1.1.1.1/udp/4001/quic-v1")
    let tcp = first.routeOver("/ip4/1.1.1.1/tcp/4001")
    let otherQuic = second.routeOver("/ip4/1.1.1.2/udp/4001/quic-v1")
    let otherTcp = second.routeOver("/ip4/1.1.1.2/tcp/4001")
    let direct = address("/ip4/10.0.0.1/tcp/4001")
    let destination = "/p2p/" & $newPeerId()
    proc withDestination(routes: seq[MultiAddress]): seq[MultiAddress] =
      return routes.mapIt(address($it & destination))

    let known = @[tcp, otherTcp, quic, otherQuic]
    let sorted = @[quic, otherTcp, otherQuic, tcp]
    check:
      sortQuicFirst(known) == sorted
      sortQuicFirst(known.withDestination()) == sorted.withDestination()
      sortQuicFirst(@[quic, tcp, otherQuic]) == @[quic, otherQuic, tcp]
      # Direct addresses always stay ahead of relayed routes.
      sortQuicFirst(@[quic, direct, otherTcp]) == @[direct, quic, otherTcp]
      sortQuicFirst(@[tcp, direct, quic]) == @[direct, quic, tcp]
      sortQuicFirst(@[tcp, otherTcp]) == @[tcp, otherTcp]

suite "Relay Routes in the ENR":
  let
    key = generateSecp256k1Key()
    direct = address("/ip4/93.184.216.34/tcp/4001")
    route = newPeerId().routeOver("/ip4/93.184.216.35/tcp/4001")
    baseline: EnrBaseline =
      (ip: Opt.some(parseIpAddress("93.184.216.34")), tcp: Opt.some(Port(4001)))

  proc newRecord(shardCount = 1): enr.Record =
    var builder = EnrBuilder.init(key)
    let shards =
      RelayShards(clusterId: 0, shardIds: (0'u16 ..< shardCount.uint16).toSeq())
    builder.withWakuRelaySharding(shards).expect("sharding field")
    builder.withIpAddressAndPorts(udpPort = Opt.some(Port(9000)))
    return builder.build().get()

  test "a relay only record has no direct endpoint and keeps the UDP port":
    var record = newRecord()
    record
      .updateEnrAddresses(key, @[direct, route], baseline, preferRelayOnly = true)
      .expect("update")
    let typed = record.toTyped().get()
    check:
      record.multiaddrsOf() == @[route]
      typed.ip().isNone()
      typed.tcp().isNone()
      typed.udp() == Opt.some(9000'u16)

  test "a relay only record keeps the host that discv5 learned":
    let learned: DiscoveryEndpoint =
      (ip: parseIpAddress("93.184.216.36"), udp: Port(9001))
    var record = newRecord()
    record
      .updateEnrAddresses(
        key, @[direct, route], baseline, Opt.some(learned), preferRelayOnly = true
      )
      .expect("update")
    let typed = record.toTyped().get()
    check:
      record.multiaddrsOf() == @[route]
      typed.ip() == Opt.some([93'u8, 184, 216, 36])
      typed.tcp().isNone()
      typed.udp() == Opt.some(9001'u16)

  test "a record without room for a route keeps the direct address":
    var record = newRecord(shardCount = 50)
    record
      .updateEnrAddresses(key, @[direct, route], baseline, preferRelayOnly = true)
      .expect("update")
    let typed = record.toTyped().get()
    check:
      record.multiaddrsOf() == @[direct]
      typed.ip() == Opt.some([93'u8, 184, 216, 34])
      typed.tcp() == Opt.some(4001'u16)

  test "a record has no route that hides in a path":
    var record = newRecord()
    let hidden = address("/ip4/1.2.3.4/tcp/80/unix/x/p2p-circuit")
    record.updateEnrAddresses(key, @[hidden, direct], baseline).expect("update")
    check:
      not hidden.isCircuitRelayMA()
      record.multiaddrsOf() == @[direct]

  test "only a change signs a new record":
    var record = newRecord()
    record.updateEnrAddresses(key, @[direct], baseline).expect("update")
    let first = record
    record.updateEnrAddresses(key, @[direct], baseline).expect("update")
    check record == first

    record.updateEnrAddresses(key, @[route, direct], baseline).expect("update")
    check:
      record.seqNum == first.seqNum + 1
      record.multiaddrsOf() == @[route, direct]

  test "trailing own peer ids are stripped and deduplicated in ENR":
    var record = newRecord()
    let ownPeerId = PeerId.init(key).get()
    let directWithPeer = address($direct & "/p2p/" & $ownPeerId)
    let routeWithPeer = address($route & "/p2p/" & $ownPeerId)
    record
      .updateEnrAddresses(key, @[direct, directWithPeer, routeWithPeer], baseline)
      .expect("update")
    check record.multiaddrsOf() == @[route, direct]

  test "an oversized first relay route does not eclipse a fitting honest relay route":
    var record = newRecord()
    let oversized =
      newPeerId().routeOver("/dns4/" & "a".repeat(200) & ".example/tcp/4001")
    record
      .updateEnrAddresses(
        key, @[oversized, route, direct], baseline, preferRelayOnly = true
      )
      .expect("update")
    check record.multiaddrsOf() == @[route]

procSuite "Circuit Relay Client Discovery":
  asyncTest "a node behind NAT publishes its relay route and keeps the relay":
    let relay = await newLoopbackWaku(externalAddress = true)
    let client = await newLoopbackWaku(
      externalAddress = true,
      client = true,
      setOptions = proc(conf: var KernelConf) =
        conf.nodeConf.transport.forceReachability = Opt.some(ForceReachability.Private)
        conf.withKademlia(),
    )
    await startNodes(@[relay, client])
    defer:
      await stopNodes(@[client, relay])
    let node = client.node
    check node.discoveryAddresses() == node.switch.peerInfo.addrs

    await client.connect(relay)
    checkUntilTimeout:
      relay.peerId() in client.reservations.reservedRelayPeers
      client.signedAddresses() == relay.routes()
    let typed = node.enr.toTyped().get()
    check:
      node.discoveryAddresses() == relay.routes()
      node.enr.multiaddrsOf() == relay.routes()
      typed.ip().isNone()
      typed.tcp().isNone()
      node.peerManager.isProtected(relay.peerId())
      client.reservations.lastReservationAddrs == relay.routes()
      clientReservations() == 1.0

    await stopNodes(@[client])
    check:
      client.reservations.lastReservationAddrs.len == 0
      client.reservations.reservedRelayPeers.len == 0
      client.reservations.authorizedStopPeers.len == 0
      not node.peerManager.isProtected(relay.peerId())
      clientReservations() == 0.0

  asyncTest "a reservation report without a change adds no info line":
    let relay = await newLoopbackWaku(externalAddress = true)
    let client = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relay, client])
    defer:
      await stopNodes(@[client, relay])
    await client.reserveOn(relay)

    let changes = countLogs("Circuit relay reservation changed")
    defer:
      changes.stop()
    # AutoRelay reports the same routes again after each failed reservation.
    let report = client.reservations.autoRelayService.onReservation
    report(relay.routes())
    check changes.count == 0
    report(@[])
    report(@[])
    check changes.count == 1

  asyncTest "a false relay cannot push a real relay out of the published records":
    let relay = await newLoopbackWaku(externalAddress = true)
    let hostile = await newLoopbackWaku(hop = false)
    let client =
      await newLoopbackWaku(hop = false, client = true, setOptions = withKademlia)
    let falseRoutes =
      hostile.peerId().shortRoutes(20) & newPeerId().shortRoutes(20) &
      relay.peerId().shortRoutes(20)
    # A reservation has addresses without the circuit part.
    let falseAddresses = falseRoutes.mapIt(it[0 .. 2].get())
    hostile.mountFalseRelay(
      proc(): seq[MultiAddress] {.gcsafe, raises: [].} =
        falseAddresses
    )
    await startNodes(@[relay, hostile, client])
    defer:
      await stopNodes(@[client, hostile, relay])

    await client.connect(hostile)
    await client.connect(relay)
    await client.notifyReachability(NetworkReachability.NotReachable)
    let node = client.node
    let ownRoutes = hostile.peerId().shortRoutes(MaxRelayReservationAddrs)
    checkUntilTimeout:
      node.announcedAddresses.toHashSet() >= (ownRoutes & relay.routes()).toHashSet()
      client.signedAddresses() == node.discoveryAddresses()

    let published = node.discoveryAddresses()
    check:
      relay.routes()[0] in published
      relay.routes()[0] in node.enr.multiaddrsOf()
      # One route of the real relay, and two of the hostile one.
      published.len == 1 + MaxRoutesPerRelay
      extractRelayPeerIds(published).toHashSet() ==
        [relay.peerId(), hostile.peerId()].toHashSet()

  asyncTest "a relay that names other connected relays cannot push out a real relay":
    # The addresses have the same size, so the peer IDs decide the order of the routes.
    # The real relay has the highest peer ID, so its route is the last one.
    let keys = newSeqWith(MaxRelayRoutes + 2, generateSecp256k1Key()).sortedByIt(
        $PeerId.init(it).get()
      )
    proc nodeWith(index: int, isRelay = true): Future[Waku] =
      return newLoopbackWaku(
        externalAddress = isRelay,
        hop = isRelay,
        setOptions = proc(conf: var KernelConf) =
          conf.nodeConf.nodeKey = Opt.some(keys[index]),
      )

    var others: seq[Waku]
    for index in 0 ..< MaxRelayRoutes:
      let other = await nodeWith(index)
      others.add(other)
    let hostile = await nodeWith(MaxRelayRoutes, isRelay = false)
    let relay = await nodeWith(MaxRelayRoutes + 1)
    let client = await newLoopbackWaku(hop = false, client = true)
    var falseAddresses: seq[MultiAddress]
    hostile.mountFalseRelay(
      proc(): seq[MultiAddress] {.gcsafe, raises: [].} =
        falseAddresses
    )
    await startNodes(others & @[hostile, relay, client])
    defer:
      await stopNodes(@[client, relay, hostile] & others)
    # A reservation has addresses without the circuit part.
    falseAddresses = (others & hostile).mapIt(it.routes()[0][0 .. 2].get())

    # The client knows only these two when AutoRelay selects its relays.
    await client.connect(hostile)
    await client.connect(relay)
    await client.notifyReachability(NetworkReachability.NotReachable)
    let reserved = [hostile.peerId(), relay.peerId()].toHashSet()
    checkUntilTimeout:
      reserved <= client.reservations.authorizedStopPeers

    for other in others:
      await client.connect(other)
    let published = client.node.discoveryAddresses()
    check:
      relay.routes()[0] in published
      extractRelayPeerIds(published).toHashSet() == reserved

  asyncTest "a relay that names other relays cannot lock out a real relay":
    let decoy = await newLoopbackWaku(externalAddress = true)
    let relay = await newLoopbackWaku(externalAddress = true)
    let client =
      await newLoopbackWaku(hop = false, client = true, setOptions = withOneRelay)
    let dialer = await newLoopbackWaku(hop = false)
    await startNodes(@[decoy, relay, client, dialer])
    defer:
      await stopNodes(@[dialer, client, relay, decoy])
    await client.connect(decoy)
    await client.connect(relay)
    discard await client.findRelayClient().reserve(relay.peerId())

    # The false answer is the first one, so the decoy takes the only reservation.
    let onReservation = client.reservations.autoRelayService.onReservation
    onReservation(decoy.routes())
    onReservation(relay.routes() & decoy.routes())
    check:
      client.reservations.reservedRelayPeers == [decoy.peerId()].toHashSet()
      client.node.peerManager.isProtected(decoy.peerId())
      not client.node.peerManager.isProtected(relay.peerId())

    await dialer.connectThrough(relay, client)
    check dialer.node.switch.isConnected(client.peerId())

  asyncTest "a relay can open a circuit before AutoRelay reports its reservation":
    let relay = await newLoopbackWaku(externalAddress = true)
    let client = await newLoopbackWaku(hop = false, client = true)
    let dialer = await newLoopbackWaku(hop = false)
    await startNodes(@[relay, client, dialer])
    let autoRelay = client.reservations.autoRelayService
    proc hasReservation(): bool {.gcsafe, raises: [].} =
      return autoRelay.getAddresses().len > 0

    let released = client.holdUpdates(hasReservation)
    defer:
      released.fire()
      await stopNodes(@[dialer, client, relay])
    await client.connect(relay)
    await client.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      hasReservation()

    await dialer.connectThrough(relay, client)
    check:
      dialer.node.switch.isConnected(client.peerId())
      client.reservations.authorizedStopPeers.len == 0

  asyncTest "a relay can open a circuit until AutoRelay ends its stop":
    let relay = await newLoopbackWaku(externalAddress = true)
    let client = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relay, client])
    defer:
      await stopNodes(@[client, relay])
    await client.reserveOn(relay)
    let relayClient = client.findRelayClient()
    let released = client.holdUpdates(
      proc(): bool {.gcsafe, raises: [].} =
        true
    )

    # The node still announces the route while AutoRelay updates the addresses.
    let stopping = client.notifyReachability(NetworkReachability.Reachable)
    checkUntilTimeout:
      client.reservations.autoRelayService.getAddresses().len == 0
    check:
      not stopping.finished()
      relayClient.allowInboundStop(relay.peerId())

    released.fire()
    await stopping
    check not relayClient.allowInboundStop(relay.peerId())

  asyncTest "a peer that a relay only names cannot open a STOP stream":
    let relay = await newLoopbackWaku(externalAddress = true)
    let named = await newLoopbackWaku(hop = false)
    let client = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relay, named, client])
    defer:
      await stopNodes(@[client, named, relay])
    await client.connect(named)
    await client.reserveOn(relay)

    let falseRoute = named.peerId().routeOver("/ip4/127.0.0.1/tcp/1")
    client.reservations.autoRelayService.relayAddresses[relay.peerId()] = @[falseRoute]
    let relayClient = client.findRelayClient()
    check:
      relayClient.allowInboundStop(relay.peerId())
      not relayClient.allowInboundStop(named.peerId())

    # A relay that drops the hop codec loses STOP permission immediately.
    client.node.switch.peerStore[ProtoBook][relay.peerId()] = @[]
    check not relayClient.allowInboundStop(relay.peerId())

  asyncTest "a relay that names another peer leaves STOP streams for a real relay":
    let relay = await newLoopbackWaku(externalAddress = true)
    let named = await newLoopbackWaku(externalAddress = true)
    let client =
      await newLoopbackWaku(hop = false, client = true, setOptions = withOneRelay)
    let dialer = await newLoopbackWaku(hop = false)
    await startNodes(@[relay, named, client, dialer])
    var streams: seq[Stream]
    defer:
      await allFutures(streams.mapIt(it.close()))
      await stopNodes(@[dialer, client, named, relay])
    await client.connect(named)
    await client.connect(relay)
    discard await client.findRelayClient().reserve(relay.peerId())
    let onReservation = client.reservations.autoRelayService.onReservation
    onReservation(relay.routes() & named.routes())

    proc openStop() {.async.} =
      let stream = await named.node.switch.connManager.getStream(client.peerId())
      streams.add(stream)
      # The client answers when it accepted the stream.
      let accepted =
        await MultistreamSelect.select(stream, relay_utils.RelayV2StopCodec)
      check accepted

    proc openStops(): int =
      return client.node.switch.countInboundStops(named.peerId())

    for _ in 1 .. MaxClientInboundStopPerPeer:
      await openStop()
    check openStops() == MaxClientInboundStopPerPeer

    await dialer.connectThrough(relay, client)
    check dialer.node.switch.isConnected(client.peerId())

    # Two relays use STOP streams now, so each one has half of them.
    await streams[0].close()
    checkUntilTimeout:
      openStops() == MaxClientInboundStopPerPeer - 1
    expect LPStreamEOFError:
      await openStop()
      discard await streams[^1].readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)
    check openStops() == MaxClientInboundStopPerPeer - 1

  asyncTest "a relay without protection cannot restart AutoRelay":
    let relay = await newLoopbackWaku(externalAddress = true)
    let named = await newLoopbackWaku(externalAddress = true)
    let client =
      await newLoopbackWaku(hop = false, client = true, setOptions = withOneRelay)
    await startNodes(@[relay, named, client])
    defer:
      await stopNodes(@[client, named, relay])
    await client.reserveOn(relay)
    await client.connect(named)
    let service = client.reachabilityService
    let onReservation = client.reservations.autoRelayService.onReservation
    onReservation(relay.routes() & named.routes())
    check:
      client.reservations.autoRelayService.maxNumRelays == 1
      client.reservations.reservedRelayPeers == [relay.peerId()].toHashSet()
      client.reservations.authorizedStopPeers ==
        [relay.peerId(), named.peerId()].toHashSet()

    service.peerHopSupport.clear()
    client.node.switch.peerStore[ProtoBook][named.peerId()] = @[]
    onReservation(relay.routes())
    check service.nextAutoRelayRefresh == Moment()

  asyncTest "a route over an unknown relay changes no published record":
    let waku = await newLoopbackWaku(client = true)
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let node = waku.node
    let (record, published) = (node.enr, node.discoveryAddresses())
    var adverts = 0
    let listening = AdvertChangedEvent.listenIt(node.advertCtx):
      adverts.inc()
    let listener = listening.get()
    defer:
      await AdvertChangedEvent.dropListener(node.advertCtx, listener)

    # AutoRelay adds `/p2p-circuit` to the text of an address, and a path takes it.
    let hidden = address("/ip4/1.2.3.4/tcp/80/unix/x/p2p-circuit")
    node.switch.peerInfo.addrs.add(newPeerId().shortRoutes(1) & hidden)
    node.switch.peerInfo.notifyObservers()
    check:
      hidden in node.announcedAddresses
      node.enr == record
      node.discoveryAddresses() == published

    let direct = address("/ip4/93.184.216.34/tcp/4001")
    node.switch.peerInfo.addrs.add(direct)
    node.switch.peerInfo.notifyObservers()
    checkUntilTimeout:
      adverts > 0
    check:
      adverts == 1
      node.discoveryAddresses() == published & direct

  asyncTest "a node without a relay client ignores the number of relays":
    let waku = await newLoopbackWaku(
      setOptions = proc(conf: var KernelConf) =
        conf.nodeConf.transport.circuitRelayMaxRelays = -1
    )
    await startNodes(@[waku])
    await stopNodes(@[waku])
    check waku.node.relayReservations.isNil()

  asyncTest "a service dial uses a relay route and the relay mesh does not":
    let relay = await newLoopbackWaku(externalAddress = true)
    let client = await newLoopbackWaku(hop = false, client = true)
    let dialer = await newLoopbackWaku(hop = false)
    await startNodes(@[relay, client, dialer])
    defer:
      await stopNodes(@[dialer, client, relay])
    await client.reserveOn(relay)

    let clientId = client.peerId()
    let peerManager = dialer.node.peerManager
    let failedDials = dialer.node.switch.peerStore[NumberFailedConnBook]
    peerManager.initialBackoffInSec = 0
    proc fillMesh(addrs: seq[MultiAddress]) {.async.} =
      let peer = RemotePeerInfo.init(clientId, addrs, Opt.some(client.node.enr))
      peerManager.addPeer(peer)
      await peerManager.connectToRelayPeers()
      await peerManager.manageRelayPeers()

    await fillMesh(relay.routes())
    check:
      failedDials[clientId] == 0
      not dialer.node.switch.isConnected(clientId)

    # Identify gives the private addresses of a peer behind NAT too.
    await fillMesh(address("/ip4/127.0.0.1/tcp/1") & relay.routes())
    check:
      failedDials[clientId] >= 2
      not dialer.node.switch.isConnected(clientId)

    let stream = await peerManager.dialPeer(clientId, WakuMetadataCodec)
    check:
      stream.isSome()
      dialer.node.switch.isConnected(clientId)

  asyncTest "a reconnect to a saved relay peer uses no relay route":
    let relay = await newLoopbackWaku(externalAddress = true)
    let client = await newLoopbackWaku(hop = false, client = true)
    let dialer = await newLoopbackWaku(hop = false)
    await startNodes(@[relay, client, dialer])
    defer:
      await stopNodes(@[dialer, client, relay])
    await client.reserveOn(relay)

    let clientId = client.peerId()
    let peerManager = dialer.node.peerManager
    let failedDials = dialer.node.switch.peerStore[NumberFailedConnBook]
    proc reconnectTo(addrs: seq[MultiAddress], codec: string) {.async.} =
      # The peers of the last run have the origin `Cache`.
      let peer = RemotePeerInfo.init(clientId, addrs, protocols = @[codec])
      peerManager.addPeer(peer, origin = PeerOrigin.Cache)
      await peerManager.reconnectPeers(codec)

    await reconnectTo(relay.routes(), WakuRelayCodec)
    check:
      failedDials[clientId] == 0
      not dialer.node.switch.isConnected(clientId)

    # The direct address does not work, and the relay route after it gets no dial.
    await reconnectTo(address("/ip4/127.0.0.1/tcp/1") & relay.routes(), WakuRelayCodec)
    check:
      failedDials[clientId] > 0
      not dialer.node.switch.isConnected(clientId)

    # A service protocol works over a circuit.
    dialer.node.switch.peerStore[ConnectionBook][clientId] = NotConnected
    await reconnectTo(relay.routes(), WakuStoreCodec)
    check dialer.node.switch.isConnected(clientId)

  asyncTest "a relay route does not hide the external address of a node":
    let route = newPeerId().routeOver("/ip4/93.184.216.34/tcp/4001")
    let waku = await newLoopbackWaku(
      externalAddress = true,
      client = true,
      setOptions = proc(conf: var KernelConf) =
        conf.nodeConf.transport.extMultiAddrs = @[$route],
    )
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let node = waku.node
    let published = node.discoveryAddresses()
    check:
      published.anyIt(it.isDirectAddress())
      node.enr.multiaddrsOf() == published

    # The node takes no reservation on a relay, so its own address must stay.
    await waku.notifyReachability(NetworkReachability.NotReachable)
    check:
      node.nodeReachability == NetworkReachability.NotReachable
      not waku.reservations.autoRelayService.isRunning()
      node.discoveryAddresses() == published
      node.enr.multiaddrsOf() == published

  asyncTest "a configured relay route needs no connection to its relay":
    let route = newPeerId().routeOver("/ip4/93.184.216.34/tcp/4001")
    let waku = await newLoopbackWaku(
      setOptions = proc(conf: var KernelConf) =
        conf.nodeConf.transport.extMultiAddrs = @[$route]
        conf.withKademlia()
    )
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let node = waku.node
    let direct = node.switch.peerInfo.addrs.filterIt(not it.isCircuitRelayMA())
    let rendezvousRecord = node.getWakuPeerRecordGetter(waku.conf.networkConf.clusterId)
    checkUntilTimeout:
      waku.signedAddresses() == route & direct
    check:
      node.enr.multiaddrsOf() == route & direct
      rendezvousRecord().addresses == route & direct
      waku.backendAddresses(waku.peerId()).get() == route & direct

    # A change of the reachability alone gives new records too.
    await waku.notifyReachability(NetworkReachability.NotReachable)
    check:
      node.enr.multiaddrsOf() == @[route]
      rendezvousRecord().addresses == @[route]
      waku.backendAddresses(waku.peerId()).get() == @[route]
    checkUntilTimeout:
      waku.signedAddresses() == @[route]

  asyncTest "a node that runs gives its addresses only for its own peer ID":
    let waku = await newLoopbackWaku()
    await startNodes(@[waku])
    let
      announced = waku.node.announcedAddresses
      own = waku.backendAddresses(waku.peerId())
      foreign = waku.backendAddresses(newPeerId())
    await stopNodes(@[waku])
    check:
      own.get(@[]) == announced
      foreign.isErr()
      waku.backendAddresses(waku.peerId()).isErr()

  asyncTest "the live discv5 record has only the relay route behind NAT":
    let route = newPeerId().routeOver("/ip4/93.184.216.34/tcp/4001")
    let waku = await newLoopbackWaku(
      setOptions = proc(conf: var KernelConf) =
        conf.nodeConf.transport.extMultiAddrs = @[$route]
        conf.networkConf.discovery.discv5 = true
    )
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let localNode = waku.wakuDiscv5.protocol.localNode
    check localNode.record.multiaddrsOf().len > 1

    await waku.notifyReachability(NetworkReachability.NotReachable)
    check:
      localNode.record.multiaddrsOf() == @[route]
      localNode.record == waku.node.enr

  asyncTest "a bare node publishes its relay route alone while no peer can dial it":
    let route = newPeerId().routeOver("/ip4/93.184.216.34/tcp/4001")
    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("127.0.0.1"), extMultiAddrs = @[route]
    )
    await node.start()
    defer:
      await node.stop()
    check node.enr.multiaddrsOf().len > 1

    node.setNodeReachability(NetworkReachability.NotReachable)
    check node.enr.multiaddrsOf() == @[route]

  asyncTest "node with circuit-relay-client disabled stops advertising STOP yet dials circuits":
    let relay = await newLoopbackWaku(externalAddress = true)
    let natNode = await newLoopbackWaku(hop = false, client = true)
    let edge = await newLoopbackWaku(relay = false, hop = false, client = false)
    await startNodes(@[relay, natNode, edge])
    defer:
      await stopNodes(@[edge, natNode, relay])

    check relay_utils.RelayV2StopCodec notin edge.protocols()
    await natNode.reserveOn(relay)
    await edge.connectThrough(relay, natNode)
    check edge.node.switch.isConnected(natNode.peerId())
