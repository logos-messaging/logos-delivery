{.used.}

import
  std/[importutils, sequtils, sets, strutils, times, sugar, net],
  results,
  testutils/unittests,
  chronos,
  json_rpc/rpcserver,
  json_rpc/rpcclient,
  eth/common/keys,
  eth/p2p/discoveryv5/enr,
  eth/common/eth_types,
  libp2p/[builders, switch, multiaddress],
  libp2p/stream/[bufferstream, connection],
  libp2p/crypto/crypto,
  libp2p/protocols/protocol,
  libp2p/protocols/pubsub/pubsub,
  libp2p/protocols/pubsub/rpc/message,
  libp2p/peerid,
  brokers/broker_context
from metrics import value, valueByName
import
  logos_delivery/waku/[
    common/databases/db_sqlite,
    node/delivery_dialer {.all.},
    node/peer_manager/peer_manager,
    node/peer_manager/peer_store/waku_peer_storage,
    waku_node,
    waku_core,
    waku_enr/capabilities,
    waku_relay/protocol,
    api/events/node_events,
    waku_filter_v2/common,
    waku_store/common,
    waku_peer_exchange,
    waku_metadata,
  ],
  ./testlib/common,
  ./testlib/testasync,
  ./testlib/wakucore,
  ./testlib/wakunode

proc detail(event: EventNodeError, key: string): string =
  for (k, v) in event.details:
    if k == key:
      return v
  return ""

proc dialConfirmed(
    pm: PeerManager, peer: RemotePeerInfo, codec: string
): Future[bool] {.async.} =
  ## Dials `codec` and reads once from the stream. libp2p returns a dialed
  ## stream before the peer acknowledges the protocol, and the stream carries
  ## its protocol only after the first read takes that acknowledgement.
  let conn = (await pm.dialPeer(peer, codec)).valueOr:
    return false
  var buf: array[1, byte]
  discard
    await conn.readOnce(addr buf[0], buf.len).withTimeout(chronos.milliseconds(200))
  return true

proc syncToBoundPort(node: WakuNode, key: keys.PrivateKey) =
  let addrs = node.switch.peerInfo.listenAddrs
  node.switch.peerInfo.addrs = addrs
  node.announcedAddresses = addrs
  node.enr.update(key, tcpPort = Opt.some(node.boundTcpPort())).isOkOr:
    raiseAssert "failed to sync node ENR to bound tcp port: " & $error

proc withDeadQuicFirst(server: WakuNode, udpPort: Port): RemotePeerInfo =
  ## The server's own addresses behind a quic-v1 address on `udpPort`.
  let deadQuic =
    MultiAddress.init("/ip4/127.0.0.1/udp/" & $udpPort & "/quic-v1").tryGet()
  return RemotePeerInfo.init(
    server.peerInfo.peerId, @[deadQuic] & server.peerInfo.toRemotePeerInfo().addrs
  )

proc connectedOverTcpOnly(dialer, server: WakuNode): bool =
  let conns = dialer.peerManager.switch.connManager.getConnections().getOrDefault(
      server.peerInfo.peerId
    )
  return conns.len > 0 and conns.allIt("/tcp/" in $it.connection.observedAddr.get())

proc hasRelayPeers(node: WakuNode, peers: openArray[WakuNode]): bool =
  ## `node`'s peer store holds every peer as connected and supporting relay.
  let peerStore = node.peerManager.switch.peerStore
  return peers.allIt(
    peerStore.isConnected(it.switch.peerInfo.peerId) and
      peerStore.hasPeer(it.switch.peerInfo.peerId, WakuRelayCodec)
  )

proc connectedPeersPerShard(shard: uint16): Opt[float64] =
  ## The peer count the peer manager last set for `shard`, none if it set none.
  try:
    return Opt.some(
      logos_delivery_connected_peers_per_shard.valueByName(
        "logos_delivery_connected_peers_per_shard", [$shard]
      )
    )
  except ValueError:
    return Opt.none(float64)

procSuite "Peer Manager":
  asyncTest "connectPeer() works":
    # Create 2 nodes
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))
    await allFutures(nodes.mapIt(it.start()))

    let connOk =
      await nodes[0].peerManager.connectPeer(nodes[1].peerInfo.toRemotePeerInfo())
    checkUntilTimeout:
      nodes[0].peerManager.switch.peerStore.isConnected(nodes[1].peerInfo.peerId)

    check:
      connOk == true
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[1].peerInfo.peerId
      )
      nodes[0].peerManager.switch.peerStore.connectedness(nodes[1].peerInfo.peerId) ==
        Connectedness.Connected

  asyncTest "connectPeer() prefers quic even when tcp is listed first":
    ## Announced address lists are tcp-first and identify rewrites the
    ## address book with that order after every connection, so dial paths
    ## must reorder quic ahead of tcp themselves.
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))
    await allFutures(nodes.mapIt(it.start()))

    let announced = nodes[1].peerInfo.toRemotePeerInfo().addrs
    let tcpFirst =
      announced.filterIt("/quic-v1" notin $it) & announced.filterIt("/quic-v1" in $it)
    require tcpFirst.anyIt("/quic-v1" in $it)
    require "/quic-v1" notin $tcpFirst[0]

    let peer = RemotePeerInfo.init(nodes[1].peerInfo.peerId, tcpFirst)
    require await nodes[0].peerManager.connectPeer(peer)
    checkUntilTimeout:
      nodes[0].switch.isConnected(nodes[1].peerInfo.peerId)

    let conns = nodes[0].peerManager.switch.connManager.getConnections().getOrDefault(
        nodes[1].peerInfo.peerId
      )
    require conns.len >= 1
    let obsAddr = conns[0].connection.observedAddr
    check:
      obsAddr.isSome()
      "/quic-v1" in $obsAddr.get()

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "reconnect after identify address book refresh still dials quic":
    ## The original quic-to-tcp drift: identify rewrites the address book
    ## with the peer's announced tcp-first order after every connection, so
    ## reconnects from the book must still come out quic.
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))
    await allFutures(nodes.mapIt(it.start()))
    let peerId = nodes[1].peerInfo.peerId

    require await nodes[0].peerManager.connectPeer(nodes[1].peerInfo.toRemotePeerInfo())

    # identify must have populated the book with a dual-stack address set
    checkUntilTimeout:
      nodes[0].switch.peerStore[AddressBook][peerId].anyIt("/quic-v1" in $it)
      nodes[0].switch.peerStore[AddressBook][peerId].anyIt("/quic-v1" notin $it)
    let bookAddrs = nodes[0].peerManager.switch.peerStore[AddressBook][peerId]
    require bookAddrs.anyIt("/quic-v1" in $it)
    require bookAddrs.anyIt("/quic-v1" notin $it)

    # pin the book to tcp-first, as identify writes it today
    let tcpFirst =
      bookAddrs.filterIt("/quic-v1" notin $it) & bookAddrs.filterIt("/quic-v1" in $it)
    nodes[0].peerManager.switch.peerStore[AddressBook][peerId] = tcpFirst

    await nodes[0].peerManager.disconnectNode(peerId)
    checkUntilTimeout:
      not nodes[0].switch.isConnected(peerId)
      not nodes[1].switch.isConnected(nodes[0].switch.peerInfo.peerId)

    require await nodes[0].peerManager.connectPeer(
      RemotePeerInfo.init(peerId, tcpFirst)
    )
    let conns =
      nodes[0].peerManager.switch.connManager.getConnections().getOrDefault(peerId)
    require conns.len >= 1
    let obsAddr = conns[0].connection.observedAddr
    check:
      obsAddr.isSome()
      "/quic-v1" in $obsAddr.get()

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "protocol stream dial from tcp-first address book uses quic":
    ## dialPeer(peerId, proto) resolves addresses from the address book and
    ## must also come out quic when the book is tcp-first.
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))
    await allFutures(nodes.mapIt(it.start()))
    let peerId = nodes[1].peerInfo.peerId

    let announced = nodes[1].peerInfo.toRemotePeerInfo().addrs
    let tcpFirst =
      announced.filterIt("/quic-v1" notin $it) & announced.filterIt("/quic-v1" in $it)
    require "/quic-v1" notin $tcpFirst[0]
    nodes[0].peerManager.addPeer(RemotePeerInfo.init(peerId, tcpFirst))

    let connOpt = await nodes[0].peerManager.dialPeer(peerId, "/ipfs/id/1.0.0")
    require connOpt.isSome()
    let obsAddr = connOpt.get().observedAddr
    check:
      obsAddr.isSome()
      "/quic-v1" in $obsAddr.get()

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "tcp-only dialer connects to a quic-first address list":
    ## A node without quic support must skip quic addresses at no cost and
    ## connect over tcp.
    let dialer = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    let server = newTestWakuNode(generateSecp256k1Key())
    await allFutures(dialer.start(), server.start())

    let announced = server.peerInfo.toRemotePeerInfo().addrs
    let quicFirst =
      announced.filterIt("/quic-v1" in $it) & announced.filterIt("/quic-v1" notin $it)
    require "/quic-v1" in $quicFirst[0]

    let peer = RemotePeerInfo.init(server.peerInfo.peerId, quicFirst)
    require await dialer.peerManager.connectPeer(peer)
    let conns = dialer.peerManager.switch.connManager.getConnections().getOrDefault(
        server.peerInfo.peerId
      )
    require conns.len >= 1
    let obsAddr = conns[0].connection.observedAddr
    check:
      obsAddr.isSome()
      "/quic-v1" notin $obsAddr.get()

    await allFutures(dialer.stop(), server.stop())

  test "a name that starts with quic-v1 is no quic address":
    let
      named = MultiAddress.init("/dns4/quic-v1.example.com/tcp/4001").tryGet()
      tcp = MultiAddress.init("/ip4/1.2.3.4/tcp/4001").tryGet()
      quic = MultiAddress.init("/ip4/1.2.3.4/udp/4001/quic-v1").tryGet()
    # Only one quic address stays, so the name must not take its place.
    check sortQuicFirst(@[named, tcp, quic]) == @[quic, named, tcp]

  test "a dial keeps one quic address of the peer and one quic route over each relay":
    proc multiaddr(text: string): MultiAddress =
      return MultiAddress.init(text).tryGet()

    proc quicRoute(relay: PeerId, port: int): MultiAddress =
      return multiaddr(
        "/ip4/5.6.7.8/udp/" & $port & "/quic-v1/p2p/" & $relay & "/p2p-circuit"
      )

    let
      quic = multiaddr("/ip4/1.2.3.4/udp/4001/quic-v1")
      secondQuic = multiaddr("/ip4/1.2.3.4/udp/4002/quic-v1")
      tcp = multiaddr("/ip4/1.2.3.4/tcp/4001")
      (relay, otherRelay) =
        (PeerId.random(rng()).tryGet(), PeerId.random(rng()).tryGet())
      (route, secondRoute) = (relay.quicRoute(4001), relay.quicRoute(4002))
      otherRoute = otherRelay.quicRoute(4001)
      destination = "/p2p/" & $PeerId.random(rng()).tryGet()

    proc toDestination(addrs: seq[MultiAddress]): seq[MultiAddress] =
      return addrs.mapIt(multiaddr($it & destination))

    # The route can be the only address that works, so it must stay.
    check sortQuicFirst(@[quic, tcp, route]) == @[quic, tcp, route]

    let known = @[tcp, quic, route, secondQuic, secondRoute, otherRoute]
    let sorted = @[quic, tcp, route, otherRoute]
    check:
      sortQuicFirst(known) == sorted
      sortQuicFirst(known.toDestination()) == sorted.toDestination()
      # Without an address to fall back to, each quic address stays.
      sortQuicFirst(@[quic, secondQuic, route]) == @[quic, secondQuic, route]
      sortQuicFirst(@[tcp]) == @[tcp]

  asyncTest "quic dialer connects to a tcp-only peer":
    let dialer = newTestWakuNode(generateSecp256k1Key())
    let server = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    await allFutures(dialer.start(), server.start())

    let peer = server.peerInfo.toRemotePeerInfo()
    require peer.addrs.allIt("/quic-v1" notin $it)
    require await dialer.peerManager.connectPeer(peer)
    let conns = dialer.peerManager.switch.connManager.getConnections().getOrDefault(
        server.peerInfo.peerId
      )
    require conns.len >= 1
    check "/quic-v1" notin $conns[0].connection.observedAddr.get()

    await allFutures(dialer.stop(), server.stop())

  asyncTest "quic dialer falls back to tcp when the peer's quic port is closed":
    ## A stale or wrong quic-v1 address for a tcp-only peer: nothing listens
    ## on that udp port.
    let quicDialTimeout = chronos.milliseconds(300)
    let dialer = newTestWakuNode(generateSecp256k1Key())
    DeliveryDialer.install(dialer.switch, quicDialTimeout)
    let server = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    await allFutures(dialer.start(), server.start())

    let closedUdp = newDatagramTransport(
      proc(t: DatagramTransport, a: TransportAddress) {.async: (raises: []).} =
        discard,
      local = initTAddress("127.0.0.1:0"),
    )
    let peer = withDeadQuicFirst(server, closedUdp.localAddress().port)
    await closedUdp.closeWait()

    let started = Moment.now()
    require await dialer.peerManager.connectPeer(peer)
    check:
      Moment.now() - started < quicDialTimeout + chronos.seconds(2)
      dialer.connectedOverTcpOnly(server)

    await allFutures(dialer.stop(), server.stop())

  asyncTest "quic dialer falls back to tcp when the peer's quic packets are dropped":
    ## A firewall that drops udp silently: a socket that reads and ignores.
    let quicDialTimeout = chronos.milliseconds(300)
    let dialer = newTestWakuNode(generateSecp256k1Key())
    DeliveryDialer.install(dialer.switch, quicDialTimeout)
    let server = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    await allFutures(dialer.start(), server.start())

    let blackhole = newDatagramTransport(
      proc(t: DatagramTransport, a: TransportAddress) {.async: (raises: []).} =
        discard,
      local = initTAddress("127.0.0.1:0"),
    )
    let peer = withDeadQuicFirst(server, blackhole.localAddress().port)

    let started = Moment.now()
    require await dialer.peerManager.connectPeer(peer)
    check:
      Moment.now() - started < quicDialTimeout + chronos.seconds(2)
      dialer.connectedOverTcpOnly(server)

    await blackhole.closeWait()
    await allFutures(dialer.stop(), server.stop())

  asyncTest "quic dialer opens a stream over tcp when the peer's quic packets are dropped":
    ## The stream path (peerManager.dialPeer) goes through the dialer's `dial`,
    ## not `connect`.
    let quicDialTimeout = chronos.milliseconds(300)
    let dialer = newTestWakuNode(generateSecp256k1Key())
    DeliveryDialer.install(dialer.switch, quicDialTimeout)
    let server = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    await allFutures(dialer.start(), server.start())

    let blackhole = newDatagramTransport(
      proc(t: DatagramTransport, a: TransportAddress) {.async: (raises: []).} =
        discard,
      local = initTAddress("127.0.0.1:0"),
    )
    let peer = withDeadQuicFirst(server, blackhole.localAddress().port)

    let started = Moment.now()
    let conn = await dialer.peerManager.dialPeer(peer, "/ipfs/id/1.0.0")
    require conn.isSome()
    check:
      Moment.now() - started < quicDialTimeout + chronos.seconds(2)
      dialer.connectedOverTcpOnly(server)

    await conn.get().close()
    await blackhole.closeWait()
    await allFutures(dialer.stop(), server.stop())

  asyncTest "aborting the dials fails the stalled ones and the next ones":
    ## A mounted protocol (e.g. service discovery) waits, under `noCancel`, for
    ## the dials it left behind, so a stalled dial would hold the node stop.
    let dialer = newTestWakuNode(generateSecp256k1Key())
    DeliveryDialer.install(dialer.switch)
    await dialer.start()

    proc holdConnection(
        server: StreamServer, transp: StreamTransport
    ) {.async: (raises: []).} =
      await noCancel transp.join()

    let stalled = createStreamServer(
      initTAddress("127.0.0.1:0"), holdConnection, flags = {ServerFlags.ReuseAddr}
    )
    stalled.start()
    let stalledId =
      newTestWakuNode(generateSecp256k1Key(), quicEnabled = false).peerInfo.peerId
    let stalledAddr =
      MultiAddress.init("/ip4/127.0.0.1/tcp/" & $stalled.localAddress().port).get()

    let stalledDial = dialer.switch.dial(stalledId, @[stalledAddr], @["/ipfs/id/1.0.0"])
    await sleepAsync(chronos.milliseconds(500))
    require not stalledDial.finished()

    dialer.switch.abortDials()
    let nextDial = dialer.switch.dial(stalledId, @[stalledAddr], @["/ipfs/id/1.0.0"])
    let stalledEnded = await stalledDial.withTimeout(chronos.seconds(1))
    let nextEnded = await nextDial.withTimeout(chronos.seconds(1))
    check:
      stalledEnded
      stalledDial.failed()
      nextEnded
      nextDial.failed()

    stalled.stop()
    await allFutures(stalled.closeWait(), dialer.stop())

  asyncTest "aborting the dials fails the stalled connects and the next ones":
    ## Same as above through `connect`. libp2p adding a parameter to
    ## `Dialer.connect` turns our override into a separate method that is never
    ## called; this is what notices.
    let dialer = newTestWakuNode(generateSecp256k1Key())
    DeliveryDialer.install(dialer.switch)
    await dialer.start()

    proc holdConnection(
        server: StreamServer, transp: StreamTransport
    ) {.async: (raises: []).} =
      await noCancel transp.join()

    let stalled = createStreamServer(
      initTAddress("127.0.0.1:0"), holdConnection, flags = {ServerFlags.ReuseAddr}
    )
    stalled.start()
    let stalledId =
      newTestWakuNode(generateSecp256k1Key(), quicEnabled = false).peerInfo.peerId
    let stalledAddr =
      MultiAddress.init("/ip4/127.0.0.1/tcp/" & $stalled.localAddress().port).get()

    let stalledConnect = dialer.switch.connect(stalledId, @[stalledAddr])
    await sleepAsync(chronos.milliseconds(500))
    require not stalledConnect.finished()

    dialer.switch.abortDials()
    let nextConnect = dialer.switch.connect(stalledId, @[stalledAddr])
    let stalledEnded = await stalledConnect.withTimeout(chronos.seconds(1))
    let nextEnded = await nextConnect.withTimeout(chronos.seconds(1))
    check:
      stalledEnded
      stalledConnect.failed()
      nextEnded
      nextConnect.failed()

    stalled.stop()
    await allFutures(stalled.closeWait(), dialer.stop())

  asyncTest "Peer manager tracks active store request state":
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))

    await allFutures(nodes.mapIt(it.start()))
    await allFutures(nodes.mapIt(it.mountRelay()))

    let peerId = nodes[1].peerInfo.peerId
    require (
      await nodes[0].peerManager.connectPeer(nodes[1].peerInfo.toRemotePeerInfo())
    )
    checkUntilTimeout:
      nodes[0].peerManager.switch.peerStore.isConnected(peerId)

    nodes[0].peerManager.addActiveStoreRequest(peerId)
    check:
      nodes[0].peerManager.hasActiveStoreRequest(peerId)

    await nodes[0].peerManager.evictPeer(peerId)

    check:
      nodes[0].peerManager.switch.peerStore.connectedness(peerId) ==
        Connectedness.Connected

    nodes[0].peerManager.removeActiveStoreRequest(peerId)
    check:
      not nodes[0].peerManager.hasActiveStoreRequest(peerId)

    await nodes[0].peerManager.evictPeer(peerId)
    checkUntilTimeout:
      not nodes[0].peerManager.switch.peerStore.isConnected(peerId)

    check:
      nodes[0].peerManager.switch.peerStore.connectedness(peerId) !=
        Connectedness.Connected

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "dialPeer() works":
    # Create 2 nodes
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))

    await allFutures(nodes.mapIt(it.start()))
    await allFutures(nodes.mapIt(it.mountRelay()))
    await allFutures(nodes.mapIt(it.mountFilter()))

    # Dial node2 from node1
    let conn = await nodes[0].peerManager.dialPeer(
      nodes[1].peerInfo.toRemotePeerInfo(), WakuFilterSubscribeCodec
    )
    checkUntilTimeout:
      nodes[0].peerManager.switch.peerStore.isConnected(nodes[1].peerInfo.peerId)

    # Check connection
    check:
      conn.isSome()
      not conn.get.closed()
      conn.get.peerId == nodes[1].peerInfo.peerId

    # Check that node2 is being managed in node1
    check:
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[1].peerInfo.peerId
      )

    # Check connectedness
    check:
      nodes[0].peerManager.switch.peerStore.connectedness(nodes[1].peerInfo.peerId) ==
        Connectedness.Connected

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "dialPeer() fails gracefully":
    # Create 2 nodes and start them
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))
    await allFutures(nodes.mapIt(it.start()))
    await allFutures(nodes.mapIt(it.mountRelay()))

    let nonExistentPeerRes = parsePeerInfo(
      "/ip4/0.0.0.0/tcp/1000/p2p/16Uiu2HAmQSMNExfUYUqfuXWkD5DaNZnMYnigRxFKbk3tcEFQeQeE"
    )
    require nonExistentPeerRes.isOk()

    let nonExistentPeer = nonExistentPeerRes.value

    # Dial non-existent peer from node1
    let conn1 = await nodes[0].peerManager.dialPeer(nonExistentPeer, WakuStoreCodec)
    check:
      conn1.isNone()

    # Dial peer not supporting given protocol
    let conn2 = await nodes[0].peerManager.dialPeer(
      nodes[1].peerInfo.toRemotePeerInfo(), WakuStoreCodec
    )
    check:
      conn2.isNone()

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "a cancelled dial ends cancelled":
    ## The listener accepts TCP but leaves the libp2p handshake pending.
    let node = newTestWakuNode(generateSecp256k1Key())
    await node.start()
    defer:
      await node.stop()

    let accepted = newAsyncEvent()
    var held: seq[StreamTransport]
    proc mute(server: StreamServer, client: StreamTransport) {.async: (raises: []).} =
      held.add(client)
      accepted.fire()

    let listener = createStreamServer(initTAddress("127.0.0.1:0"), mute, {ReuseAddr})
    listener.start()
    defer:
      for client in held:
        await client.closeWait()
      listener.stop()
      await listener.closeWait()

    let peer = RemotePeerInfo.init(
      PeerId.init(generateSecp256k1Key()).tryGet(),
      @[
        MultiAddress.init("/ip4/127.0.0.1/tcp/" & $listener.localAddress().port).tryGet()
      ],
    )
    let dial = node.peerManager.dialPeer(peer, WakuStoreCodec)
    check await accepted.wait().withTimeout(chronos.seconds(5))

    dial.cancelSoon()
    # Apply the timeout to join() so it cannot cancel the dial under test.
    check:
      await dial.join().withTimeout(chronos.seconds(3))
      dial.cancelled()

  asyncTest "Adding, selecting and filtering peers work":
    let
      node = newTestWakuNode(generateSecp256k1Key())

      # Create filter peer
      filterLoc = MultiAddress.init("/ip4/127.0.0.1/tcp/0").tryGet()
      filterPeer = PeerInfo.new(generateEcdsaKey(), @[filterLoc])
      # Create store peer
      storeLoc = MultiAddress.init("/ip4/127.0.0.3/tcp/4").tryGet()
      storePeer = PeerInfo.new(generateEcdsaKey(), @[storeLoc])

    await node.start()

    node.peerManager.addServicePeer(storePeer.toRemotePeerInfo(), WakuStoreCodec)
    node.peerManager.addServicePeer(
      filterPeer.toRemotePeerInfo(), WakuFilterSubscribeCodec
    )

    # Check peers were successfully added to peer manager
    check:
      node.peerManager.switch.peerStore.peers().len == 2
      node.peerManager.switch.peerStore
        .getPeersByProtocol(WakuFilterSubscribeCodec)
        .allIt(
          it.peerId == filterPeer.peerId and it.addrs.contains(filterLoc) and
            it.protocols.contains(WakuFilterSubscribeCodec)
        )
      node.peerManager.switch.peerStore.getPeersByProtocol(WakuStoreCodec).allIt(
        it.peerId == storePeer.peerId and it.addrs.contains(storeLoc) and
          it.protocols.contains(WakuStoreCodec)
      )

    await node.stop()

  asyncTest "hasPeers() finds a peer that is only in a service slot":
    let
      node = newTestWakuNode(generateSecp256k1Key())
      loc = MultiAddress.init("/ip4/127.0.0.1/tcp/0").tryGet()
      # A configured Store peer has no protocols until a connection learns them.
      storePeer = PeerInfo.new(generateEcdsaKey(), @[loc]).toRemotePeerInfo()

    check not node.peerManager.hasPeers(WakuStoreCodec)

    node.peerManager.addServicePeer(storePeer, WakuStoreCodec)

    check node.peerManager.hasPeers(WakuStoreCodec)

  asyncTest "hasPeers() follows the exclusive peers of a protocol":
    let
      node = newTestWakuNode(generateSecp256k1Key())
      loc = MultiAddress.init("/ip4/127.0.0.1/tcp/0").tryGet()
      discovered = PeerInfo.new(generateEcdsaKey(), @[loc]).toRemotePeerInfo()
      # A configured Store peer has no protocols until a connection learns them.
      exclusive = PeerInfo.new(generateEcdsaKey(), @[loc]).toRemotePeerInfo()
    node.peerManager.switch.peerStore[ProtoBook][discovered.peerId] = @[WakuStoreCodec]

    check node.peerManager.hasPeers(WakuStoreCodec)

    # With an empty exclusive list, selectPeer() skips the discovered peer.
    node.peerManager.setExclusivePeers(WakuStoreCodec, @[])

    check:
      node.peerManager.selectPeer(WakuStoreCodec).isNone()
      not node.peerManager.hasPeers(WakuStoreCodec)

    node.peerManager.setExclusivePeers(WakuStoreCodec, @[exclusive])

    check:
      node.peerManager.selectPeer(WakuStoreCodec).get().peerId == exclusive.peerId
      node.peerManager.hasPeers(WakuStoreCodec)

  asyncTest "total unique peers metric counts each peer once":
    let
      node = newTestWakuNode(generateSecp256k1Key())
      loc = MultiAddress.init("/ip4/127.0.0.1/tcp/0").tryGet()
      peerA = PeerInfo.new(generateEcdsaKey(), @[loc]).toRemotePeerInfo()
      peerB = PeerInfo.new(generateEcdsaKey(), @[loc]).toRemotePeerInfo()
      baseline = logos_delivery_total_unique_peers.value()

    node.peerManager.addPeer(peerA)
    node.peerManager.addPeer(peerA)
    node.peerManager.addPeer(peerA, Discv5)

    check logos_delivery_total_unique_peers.value() == baseline + 1

    node.peerManager.addPeer(peerB)

    check logos_delivery_total_unique_peers.value() == baseline + 2

  asyncTest "A shard of another cluster is refused and the connected peers per shard metric is set":
    let node = newTestWakuNode(generateSecp256k1Key())

    node.mountMetadata(0, @[0'u16]).expect("Mounted Waku Metadata")
    (await node.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    await node.start()

    proc simpleHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.millis)

    # Given a node whose relay is on shard 517 of its cluster
    check node
      .subscribe((kind: PubsubSub, topic: "/waku/2/rs/0/517"), simpleHandler)
      .isOk()

    # When it subscribes to a shard of another cluster
    let otherClusterRes =
      node.subscribe((kind: PubsubSub, topic: "/waku/2/rs/199/0"), simpleHandler)

    # Then it is refused
    check otherClusterRes.isErr()

    # When its peer manager, configured with shard 517, runs
    node.peerManager.metricTopics = TopicLabels.init(0, [517'u16])
    node.peerManager.start()

    # Then the peer count of shard 517 is set
    checkUntilTimeout:
      connectedPeersPerShard(517) == Opt.some(0.0)

  asyncTest "Peer manager keeps track of connections":
    # Create 2 nodes
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))

    await allFutures(nodes.mapIt(it.start()))
    await allFutures(nodes.mapIt(it.mountRelay()))

    # Test default connectedness for new peers
    nodes[0].peerManager.addPeer(nodes[1].peerInfo.toRemotePeerInfo())
    check:
      # No information about node2's connectedness
      nodes[0].peerManager.switch.peerStore.connectedness(nodes[1].peerInfo.peerId) ==
        NotConnected

    # Failed connection
    let nonExistentPeerRes = parsePeerInfo(
      "/ip4/0.0.0.0/tcp/1000/p2p/16Uiu2HAmQSMNExfUYUqfuXWkD5DaNZnMYnigRxFKbk3tcEFQeQeE"
    )
    require:
      nonExistentPeerRes.isOk()

    let nonExistentPeer = nonExistentPeerRes.value
    require:
      (await nodes[0].peerManager.connectPeer(nonExistentPeer)) == false
    checkUntilTimeout:
      nodes[0].peerManager.switch.peerStore.connectedness(nonExistentPeer.peerId) ==
        CannotConnect

    check:
      # Cannot connect to node2
      nodes[0].peerManager.switch.peerStore.connectedness(nonExistentPeer.peerId) ==
        CannotConnect

    # Successful connection
    require:
      (await nodes[0].peerManager.connectPeer(nodes[1].peerInfo.toRemotePeerInfo())) ==
        true
    checkUntilTimeout:
      nodes[0].peerManager.switch.peerStore.isConnected(nodes[1].peerInfo.peerId)

    check:
      # Currently connected to node2
      nodes[0].peerManager.switch.peerStore.connectedness(nodes[1].peerInfo.peerId) ==
        Connected

    # Stop node. Gracefully disconnect from all peers.
    await nodes[0].stop()
    check:
      # Not currently connected to node2, but had recent, successful connection.
      nodes[0].peerManager.switch.peerStore.connectedness(nodes[1].peerInfo.peerId) ==
        CanConnect

    await nodes[1].stop()

  asyncTest "Peer manager updates failed peers correctly":
    # Create 2 nodes
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))

    await allFutures(nodes.mapIt(it.start()))
    await allFutures(nodes.mapIt(it.mountRelay()))

    let nonExistentPeerRes = parsePeerInfo(
      "/ip4/0.0.0.0/tcp/1000/p2p/16Uiu2HAmQSMNExfUYUqfuXWkD5DaNZnMYnigRxFKbk3tcEFQeQeE"
    )
    require nonExistentPeerRes.isOk()

    let nonExistentPeer = nonExistentPeerRes.value

    nodes[0].peerManager.addPeer(nonExistentPeer)

    # Set a low backoff to speed up test: 2, 4, 8, 16
    nodes[0].peerManager.initialBackoffInSec = 2
    nodes[0].peerManager.backoffFactor = 2

    # try to connect to peer that doesnt exist
    let conn1Ok = await nodes[0].peerManager.connectPeer(nonExistentPeer)
    check:
      # Cannot connect to node2
      nodes[0].peerManager.switch.peerStore.connectedness(nonExistentPeer.peerId) ==
        CannotConnect
      nodes[0].peerManager.switch.peerStore[ConnectionBook][nonExistentPeer.peerId] ==
        CannotConnect
      nodes[0].peerManager.switch.peerStore[NumberFailedConnBook][
        nonExistentPeer.peerId
      ] == 1

      # Connection attempt failed
      conn1Ok == false

      # Right after failing there is a backoff period
      nodes[0].peerManager.canBeConnected(nonExistentPeer.peerId) == false

    # The first backoff period has passed
    nodes[0].peerManager.switch.peerStore[LastFailedConnBook][nonExistentPeer.peerId] =
      Moment.init(getTime().toUnix - 2, Second)

    # And backoff period is over
    check:
      nodes[0].peerManager.canBeConnected(nonExistentPeer.peerId) == true

    # After a successful connection, the number of failed connections is reset

    nodes[0].peerManager.switch.peerStore[NumberFailedConnBook][
      nodes[1].peerInfo.peerId
    ] = 4
    let conn2Ok =
      await nodes[0].peerManager.connectPeer(nodes[1].peerInfo.toRemotePeerInfo())
    check:
      conn2Ok == true
      nodes[0].peerManager.switch.peerStore[NumberFailedConnBook][
        nodes[1].peerInfo.peerId
      ] == 0

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "connectPeer() failing after the peer connected in keeps it Connected":
    ## The node's dial stalls on an address that never answers the handshake,
    ## and the peer connects in before that dial times out.
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))
    await allFutures(nodes.mapIt(it.start()))

    var held: seq[StreamTransport]
    proc mute(server: StreamServer, client: StreamTransport) {.async: (raises: []).} =
      held.add(client)

    let listener = createStreamServer(initTAddress("127.0.0.1:0"), mute, {ReuseAddr})
    listener.start()

    let peerId = nodes[1].peerInfo.peerId
    let stalledPeer = RemotePeerInfo.init(
      peerId,
      @[
        MultiAddress.init("/ip4/127.0.0.1/tcp/" & $listener.localAddress().port).tryGet()
      ],
    )
    let dial =
      nodes[0].peerManager.connectPeer(stalledPeer, dialTimeout = chronos.seconds(2))
    check await nodes[1].peerManager.connectPeer(nodes[0].peerInfo.toRemotePeerInfo())

    let peerStore = nodes[0].peerManager.switch.peerStore
    let connOk = await dial
    check:
      nodes[0].switch.isConnected(peerId)
      connOk
      peerStore[ConnectionBook][peerId] == Connected
      peerStore[NumberFailedConnBook][peerId] == 0

    for client in held:
      await client.closeWait()
    listener.stop()
    await listener.closeWait()
    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "connectPeer() on a connected peer neither dials nor counts a connection":
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))
    await allFutures(nodes.mapIt(it.start()))

    let peer = nodes[1].peerInfo.toRemotePeerInfo()
    check await nodes[0].peerManager.connectPeer(peer)

    let peerStore = nodes[0].peerManager.switch.peerStore
    # The state a dial that lost the race to an inbound connection left behind.
    peerStore[ConnectionBook][peer.peerId] = CannotConnect

    let initiatedBefore = logos_delivery_node_conns_initiated.value(["api"])
    check await nodes[0].peerManager.connectPeer(peer)
    check:
      logos_delivery_node_conns_initiated.value(["api"]) == initiatedBefore
      peerStore[ConnectionBook][peer.peerId] == Connected
      nodes[0].switch.connManager.getConnections().getOrDefault(peer.peerId).len == 1

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "reconnectPeers only reconnects persisted (Cache) peers":
    ## Regression: freshly discovered relay peers were wrongly swept into the
    ## reconnect backoff path. reconnectPeers must act only on peers loaded from
    ## persistent storage (origin == Cache); discovered peers are left for the
    ## connectivity loop to dial without any backoff.
    let node = newTestWakuNode(generateSecp256k1Key())
    await node.start()

    let basePeerId = "QmeuZJbXrszW2jdT7GdduSjQskPU3S7vvGWKtKgDfkDvW"
    var cachePeerId, discoveredPeerId: PeerId
    require cachePeerId.init(basePeerId & "1")
    require discoveredPeerId.init(basePeerId & "2")

    # Both peers advertise relay and point at an unreachable address, so a dial
    # attempt fails fast and is observable via the failed-connection counter.
    let unreachableAddr = MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()

    node.peerManager.addPeer(
      RemotePeerInfo.init(
        peerId = cachePeerId, addrs = @[unreachableAddr], protocols = @[WakuRelayCodec]
      ),
      origin = Cache,
    )
    node.peerManager.addPeer(
      RemotePeerInfo.init(
        peerId = discoveredPeerId,
        addrs = @[unreachableAddr],
        protocols = @[WakuRelayCodec],
      ),
      origin = Discv5,
    )

    # Default backoff is zero, so the test stays fast; the origin filter is what
    # we are validating here.
    await node.peerManager.reconnectPeers(WakuRelayCodec)

    let peerStore = node.peerManager.switch.peerStore
    check:
      # The Cache peer was dialed (and failed against the unreachable address).
      peerStore[NumberFailedConnBook][cachePeerId] == 1
      peerStore.connectedness(cachePeerId) == CannotConnect

      # The discovered peer was never touched by reconnectPeers.
      peerStore[NumberFailedConnBook][discoveredPeerId] == 0
      peerStore.connectedness(discoveredPeerId) == NotConnected

    await node.stop()

  asyncTest "reconnectPeers matches protocol codec exactly":
    let node = newTestWakuNode(generateSecp256k1Key())
    await node.start()

    let basePeerId = "QmeuZJbXrszW2jdT7GdduSjQskPU3S7vvGWKtKgDfkDvW"
    var exactPeerId, suffixedPeerId: PeerId
    require exactPeerId.init(basePeerId & "3")
    require suffixedPeerId.init(basePeerId & "4")

    let unreachableAddr = MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()

    node.peerManager.addPeer(
      RemotePeerInfo.init(
        peerId = exactPeerId, addrs = @[unreachableAddr], protocols = @[WakuRelayCodec]
      ),
      origin = Cache,
    )
    node.peerManager.addPeer(
      RemotePeerInfo.init(
        peerId = suffixedPeerId,
        addrs = @[unreachableAddr],
        protocols = @[WakuRelayCodec & "-beta2"],
      ),
      origin = Cache,
    )

    await node.peerManager.reconnectPeers(WakuRelayCodec)

    let peerStore = node.peerManager.switch.peerStore
    check:
      peerStore[NumberFailedConnBook][exactPeerId] == 1
      peerStore.connectedness(exactPeerId) == CannotConnect
      peerStore[NumberFailedConnBook][suffixedPeerId] == 0
      peerStore.connectedness(suffixedPeerId) == NotConnected

    await node.stop()

  asyncTest "Peer manager can use persistent storage and survive restarts":
    let
      database = SqliteDatabase.new(":memory:")[]
      storage = WakuPeerStorage.new(database)[]
      # tcp-only: asserts exact AddressBook contents
      node1 = newTestWakuNode(
        generateSecp256k1Key(),
        getPrimaryIPAddr(),
        Port(0),
        peerStorage = storage,
        quicEnabled = false,
      )
      node2Key = generateSecp256k1Key()
      node2 =
        newTestWakuNode(node2Key, getPrimaryIPAddr(), Port(0), quicEnabled = false)

    node1.mountMetadata(0, @[0'u16]).expect("Mounted Waku Metadata")
    node2.mountMetadata(0, @[0'u16]).expect("Mounted Waku Metadata")

    await node1.start()
    await node2.start()

    (await node1.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    (await node2.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    node2.syncToBoundPort(keys.PrivateKey(node2Key.skkey))

    let peerInfo2 = node2.switch.peerInfo
    var remotePeerInfo2 = peerInfo2.toRemotePeerInfo()
    remotePeerInfo2.enr = Opt.some(node2.enr)

    let is12Connected = await node1.peerManager.connectPeer(remotePeerInfo2)
    assert is12Connected == true, "Node 1 and 2 not connected"

    check:
      node1.peerManager.switch.peerStore[AddressBook][remotePeerInfo2.peerId] ==
        remotePeerInfo2.addrs

    # wait for the peer store update
    checkUntilTimeout:
      node1.peerManager.switch.peerStore.isConnected(peerInfo2.peerId)

    check:
      # Currently connected to node2
      node1.peerManager.switch.peerStore.peers().len == 1
      node1.peerManager.switch.peerStore.peers().anyIt(it.peerId == peerInfo2.peerId)
      node1.peerManager.switch.peerStore.connectedness(peerInfo2.peerId) == Connected

    # Simulate restart by initialising a new node using the same storage
    let node3 = newTestWakuNode(
      generateSecp256k1Key(),
      parseIpAddress("127.0.0.1"),
      Port(0),
      peerStorage = storage,
      quicEnabled = false,
    )

    node3.mountMetadata(0, @[0'u16]).expect("Mounted Waku Metadata")
    (await node3.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    await node3.start()

    check:
      # Node2 has been loaded after "restart", but we have not yet reconnected
      node3.peerManager.switch.peerStore.peers().len == 1
      node3.peerManager.switch.peerStore.peers().anyIt(it.peerId == peerInfo2.peerId)
      node3.peerManager.switch.peerStore.connectedness(peerInfo2.peerId) == NotConnected

    await node3.peerManager.connectToRelayPeers()

    checkUntilTimeout:
      node3.peerManager.switch.peerStore.isConnected(peerInfo2.peerId)

    check:
      # Reconnected to node2 after "restart"
      node3.peerManager.switch.peerStore.peers().len == 1
      node3.peerManager.switch.peerStore.peers().anyIt(it.peerId == peerInfo2.peerId)
      node3.peerManager.switch.peerStore.connectedness(peerInfo2.peerId) == Connected

    await allFutures([node1.stop(), node2.stop(), node3.stop()])

  asyncTest "Sharded peer manager can use persistent storage and survive restarts":
    let
      database = SqliteDatabase.new(":memory:")[]
      storage = WakuPeerStorage.new(database)[]
      # tcp-only: asserts exact AddressBook contents
      node1 = newTestWakuNode(
        generateSecp256k1Key(),
        getPrimaryIPAddr(),
        Port(0),
        peerStorage = storage,
        quicEnabled = false,
      )
      node2Key = generateSecp256k1Key()
      node2 =
        newTestWakuNode(node2Key, getPrimaryIPAddr(), Port(0), quicEnabled = false)

    node1.mountMetadata(0, @[0'u16]).expect("Mounted Waku Metadata")
    node2.mountMetadata(0, @[0'u16]).expect("Mounted Waku Metadata")

    await node1.start()
    await node2.start()

    (await node1.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    (await node2.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    node2.syncToBoundPort(keys.PrivateKey(node2Key.skkey))

    let peerInfo2 = node2.switch.peerInfo
    var remotePeerInfo2 = peerInfo2.toRemotePeerInfo()
    remotePeerInfo2.enr = Opt.some(node2.enr)

    let is12Connected = await node1.peerManager.connectPeer(remotePeerInfo2)
    assert is12Connected == true, "Node 1 and 2 not connected"

    check:
      node1.peerManager.switch.peerStore[AddressBook][remotePeerInfo2.peerId] ==
        remotePeerInfo2.addrs

    # wait for the peer store update
    checkUntilTimeout:
      node1.peerManager.switch.peerStore.isConnected(peerInfo2.peerId)

    check:
      # Currently connected to node2
      node1.peerManager.switch.peerStore.peers().len == 1
      node1.peerManager.switch.peerStore.peers().anyIt(it.peerId == peerInfo2.peerId)
      node1.peerManager.switch.peerStore.connectedness(peerInfo2.peerId) == Connected

    # Simulate restart by initialising a new node using the same storage
    let node3 = newTestWakuNode(
      generateSecp256k1Key(),
      parseIpAddress("127.0.0.1"),
      Port(0),
      peerStorage = storage,
      quicEnabled = false,
    )

    node3.mountMetadata(0, @[0'u16]).expect("Mounted Waku Metadata")
    (await node3.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    # the reconnect after a restart waits out the prune backoff
    node3.wakuRelay.parameters.pruneBackoff = ZeroDuration

    await node3.start()

    check:
      # Node2 has been loaded after "restart", but we have not yet reconnected
      node3.peerManager.switch.peerStore.peers().len == 1
      node3.peerManager.switch.peerStore.peers().anyIt(it.peerId == peerInfo2.peerId)
      node3.peerManager.switch.peerStore.connectedness(peerInfo2.peerId) == NotConnected

    await node3.peerManager.manageRelayPeers()

    checkUntilTimeout:
      node3.peerManager.switch.peerStore.isConnected(peerInfo2.peerId)

    check:
      # Reconnected to node2 after "restart"
      node3.peerManager.switch.peerStore.peers().len == 1
      node3.peerManager.switch.peerStore.peers().anyIt(it.peerId == peerInfo2.peerId)
      node3.peerManager.switch.peerStore.connectedness(peerInfo2.peerId) == Connected

    await allFutures([node1.stop(), node2.stop(), node3.stop()])

  asyncTest "Peer manager drops conections to peers on different networks":
    let
      port = Port(0)
      # different network
      node1 = newTestWakuNode(
        generateSecp256k1Key(),
        parseIpAddress("0.0.0.0"),
        port,
        clusterId = 3,
        subscribeShards = @[uint16(0)],
      )

      # same network
      node2 = newTestWakuNode(
        generateSecp256k1Key(),
        parseIpAddress("0.0.0.0"),
        port,
        clusterId = 4,
        subscribeShards = @[uint16(0)],
      )
      node3 = newTestWakuNode(
        generateSecp256k1Key(),
        parseIpAddress("0.0.0.0"),
        port,
        clusterId = 4,
        subscribeShards = @[uint16(0)],
      )

    node1.mountMetadata(3, @[0'u16]).expect("Mounted Waku Metadata")
    node2.mountMetadata(4, @[0'u16]).expect("Mounted Waku Metadata")
    node3.mountMetadata(4, @[0'u16]).expect("Mounted Waku Metadata")

    # Start nodes
    await allFutures([node1.start(), node2.start(), node3.start()])

    # 1->2 (fails)
    let conn1 = await node1.peerManager.dialPeer(
      node2.switch.peerInfo.toRemotePeerInfo(), WakuMetadataCodec
    )

    # 1->3 (fails)
    let conn2 = await node1.peerManager.dialPeer(
      node3.switch.peerInfo.toRemotePeerInfo(), WakuMetadataCodec
    )

    # 2->3 (succeeds)
    let conn3 = await node2.peerManager.dialPeer(
      node3.switch.peerInfo.toRemotePeerInfo(), WakuMetadataCodec
    )

    check:
      conn1.isNone or conn1.get().isClosed
      conn2.isNone or conn2.get().isClosed
      conn3.isSome and not conn3.get().isClosed

  asyncTest "Peer manager connects to all peers supporting a given protocol":
    # Create 4 nodes
    let nodes = toSeq(0 ..< 4).mapIt(
        newTestWakuNode(
          nodeKey = generateSecp256k1Key(),
          wakuFlags = Opt.some(CapabilitiesBitfield.init(@[Relay])),
        )
      )

    # Start them
    discard nodes.mapIt(it.mountMetadata(0, @[0'u16]))
    await allFutures(nodes.mapIt(it.mountRelay()))
    await allFutures(nodes.mapIt(it.start()))

    # Get all peer infos
    let peerInfos = collect:
      for i in 0 .. nodes.high:
        let peerInfo = nodes[i].switch.peerInfo.toRemotePeerInfo()
        peerInfo.enr = Opt.some(nodes[i].enr)
        peerInfo

    # Add all peers (but self) to node 0
    nodes[0].peerManager.addPeer(peerInfos[1])
    nodes[0].peerManager.addPeer(peerInfos[2])
    nodes[0].peerManager.addPeer(peerInfos[3])

    # Connect to relay peers
    await nodes[0].peerManager.connectToRelayPeers()

    # wait for the connections to settle
    checkUntilTimeout:
      nodes[0].hasRelayPeers(nodes[1 .. 3])

    check:
      # Peerstore track all three peers
      nodes[0].peerManager.switch.peerStore.peers().len == 3

      # All peer ids are correct
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[1].switch.peerInfo.peerId
      )
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[2].switch.peerInfo.peerId
      )
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[3].switch.peerInfo.peerId
      )

      # All peers support the relay protocol
      nodes[0].peerManager.switch.peerStore[ProtoBook][nodes[1].switch.peerInfo.peerId].contains(
        WakuRelayCodec
      )
      nodes[0].peerManager.switch.peerStore[ProtoBook][nodes[2].switch.peerInfo.peerId].contains(
        WakuRelayCodec
      )
      nodes[0].peerManager.switch.peerStore[ProtoBook][nodes[3].switch.peerInfo.peerId].contains(
        WakuRelayCodec
      )

      # All peers are connected
      nodes[0].peerManager.switch.peerStore[ConnectionBook][
        nodes[1].switch.peerInfo.peerId
      ] == Connected
      nodes[0].peerManager.switch.peerStore[ConnectionBook][
        nodes[2].switch.peerInfo.peerId
      ] == Connected
      nodes[0].peerManager.switch.peerStore[ConnectionBook][
        nodes[3].switch.peerInfo.peerId
      ] == Connected

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "Sharded peer manager connects to all peers supporting a given protocol":
    # Create 4 nodes
    let nodes = toSeq(0 ..< 4).mapIt(
        newTestWakuNode(
          nodeKey = generateSecp256k1Key(),
          wakuFlags = Opt.some(CapabilitiesBitfield.init(@[Relay])),
        )
      )

    # Start them
    discard nodes.mapIt(it.mountMetadata(0, @[0'u16]))
    await allFutures(nodes.mapIt(it.mountRelay()))
    await allFutures(nodes.mapIt(it.start()))

    proc simpleHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.millis)

    let topic = "/waku/2/rs/0/0"
    for node in nodes:
      node.wakuRelay.subscribe(topic, simpleHandler)

    # Get all peer infos
    let peerInfos = collect:
      for i in 0 .. nodes.high:
        let peerInfo = nodes[i].switch.peerInfo.toRemotePeerInfo()
        peerInfo.enr = Opt.some(nodes[i].enr)
        peerInfo

    # Add all peers (but self) to node 0
    nodes[0].peerManager.addPeer(peerInfos[1])
    nodes[0].peerManager.addPeer(peerInfos[2])
    nodes[0].peerManager.addPeer(peerInfos[3])

    # Connect to relay peers
    await nodes[0].peerManager.manageRelayPeers()

    # wait for the connections to settle
    checkUntilTimeout:
      nodes[0].hasRelayPeers(nodes[1 .. 3])

    check:
      # Peerstore track all three peers
      nodes[0].peerManager.switch.peerStore.peers().len == 3

      # All peer ids are correct
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[1].switch.peerInfo.peerId
      )
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[2].switch.peerInfo.peerId
      )
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[3].switch.peerInfo.peerId
      )

      # All peers support the relay protocol
      nodes[0].peerManager.switch.peerStore[ProtoBook][nodes[1].switch.peerInfo.peerId].contains(
        WakuRelayCodec
      )
      nodes[0].peerManager.switch.peerStore[ProtoBook][nodes[2].switch.peerInfo.peerId].contains(
        WakuRelayCodec
      )
      nodes[0].peerManager.switch.peerStore[ProtoBook][nodes[3].switch.peerInfo.peerId].contains(
        WakuRelayCodec
      )

      # All peers are connected
      nodes[0].peerManager.switch.peerStore[ConnectionBook][
        nodes[1].switch.peerInfo.peerId
      ] == Connected
      nodes[0].peerManager.switch.peerStore[ConnectionBook][
        nodes[2].switch.peerInfo.peerId
      ] == Connected
      nodes[0].peerManager.switch.peerStore[ConnectionBook][
        nodes[3].switch.peerInfo.peerId
      ] == Connected

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "Peer store keeps track of incoming connections":
    # Create 4 nodes
    let nodes = toSeq(0 ..< 4).mapIt(newTestWakuNode(generateSecp256k1Key()))

    # Start them
    await allFutures(nodes.mapIt(it.start()))
    await allFutures(nodes.mapIt(it.mountRelay()))

    # Get all peer infos
    let peerInfos = nodes.mapIt(it.switch.peerInfo.toRemotePeerInfo())

    # all nodes connect to peer 0
    require:
      (await nodes[1].peerManager.connectPeer(peerInfos[0])) == true
      (await nodes[2].peerManager.connectPeer(peerInfos[0])) == true
      (await nodes[3].peerManager.connectPeer(peerInfos[0])) == true

    checkUntilTimeout:
      nodes[0].hasRelayPeers(nodes[1 .. 3])
      nodes[1 .. 3].allIt(
        it.peerManager.switch.peerStore.getPeersByDirection(Outbound).len == 1
      )

    check:
      # Peerstore track all three peers
      nodes[0].peerManager.switch.peerStore.peers().len == 3

      # Inbound/Outbound number of peers match
      nodes[0].peerManager.switch.peerStore.getPeersByDirection(Inbound).len == 3
      nodes[0].peerManager.switch.peerStore.getPeersByDirection(Outbound).len == 0
      nodes[1].peerManager.switch.peerStore.getPeersByDirection(Inbound).len == 0
      nodes[1].peerManager.switch.peerStore.getPeersByDirection(Outbound).len == 1
      nodes[2].peerManager.switch.peerStore.getPeersByDirection(Inbound).len == 0
      nodes[2].peerManager.switch.peerStore.getPeersByDirection(Outbound).len == 1
      nodes[3].peerManager.switch.peerStore.getPeersByDirection(Inbound).len == 0
      nodes[3].peerManager.switch.peerStore.getPeersByDirection(Outbound).len == 1

      # All peer ids are correct
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[1].switch.peerInfo.peerId
      )
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[2].switch.peerInfo.peerId
      )
      nodes[0].peerManager.switch.peerStore.peers().anyIt(
        it.peerId == nodes[3].switch.peerInfo.peerId
      )

      # All peers support the relay protocol
      nodes[0].peerManager.switch.peerStore[ProtoBook][nodes[1].switch.peerInfo.peerId].contains(
        WakuRelayCodec
      )
      nodes[0].peerManager.switch.peerStore[ProtoBook][nodes[2].switch.peerInfo.peerId].contains(
        WakuRelayCodec
      )
      nodes[0].peerManager.switch.peerStore[ProtoBook][nodes[3].switch.peerInfo.peerId].contains(
        WakuRelayCodec
      )

      # All peers are connected
      nodes[0].peerManager.switch.peerStore[ConnectionBook][
        nodes[1].switch.peerInfo.peerId
      ] == Connected
      nodes[0].peerManager.switch.peerStore[ConnectionBook][
        nodes[2].switch.peerInfo.peerId
      ] == Connected
      nodes[0].peerManager.switch.peerStore[ConnectionBook][
        nodes[3].switch.peerInfo.peerId
      ] == Connected

      # All peers are Inbound in peer 0
      nodes[0].peerManager.switch.peerStore[DirectionBook][
        nodes[1].switch.peerInfo.peerId
      ] == Inbound
      nodes[0].peerManager.switch.peerStore[DirectionBook][
        nodes[2].switch.peerInfo.peerId
      ] == Inbound
      nodes[0].peerManager.switch.peerStore[DirectionBook][
        nodes[3].switch.peerInfo.peerId
      ] == Inbound

      # All peers have an Outbound connection with peer 0
      nodes[1].peerManager.switch.peerStore[DirectionBook][
        nodes[0].switch.peerInfo.peerId
      ] == Outbound
      nodes[2].peerManager.switch.peerStore[DirectionBook][
        nodes[0].switch.peerInfo.peerId
      ] == Outbound
      nodes[3].peerManager.switch.peerStore[DirectionBook][
        nodes[0].switch.peerInfo.peerId
      ] == Outbound

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "Peer store addServicePeer() stores service peers":
    # Valid peer id missing the last digit
    let basePeerId = "16Uiu2HAm7QGEZKujdSbbo1aaQyfDPQ6Bw3ybQnj6fruH5Dxwd7D"

    let
      node = newTestWakuNode(generateSecp256k1Key())
      peers = toSeq(1 .. 4)
        .mapIt(parsePeerInfo("/ip4/0.0.0.0/tcp/30300/p2p/" & basePeerId & $it))
        .filterIt(it.isOk())
        .mapIt(it.value)

    require:
      peers.len == 4

    # service peers
    node.peerManager.addServicePeer(peers[0], WakuStoreCodec)
    node.peerManager.addServicePeer(peers[1], WakuLegacyLightPushCodec)
    node.peerManager.addServicePeer(peers[2], WakuPeerExchangeCodec)

    # relay peers (should not be added)
    node.peerManager.addServicePeer(peers[3], WakuRelayCodec)

    # all peers are stored in the peerstore
    check:
      node.peerManager.switch.peerStore.peers().anyIt(it.peerId == peers[0].peerId)
      node.peerManager.switch.peerStore.peers().anyIt(it.peerId == peers[1].peerId)
      node.peerManager.switch.peerStore.peers().anyIt(it.peerId == peers[2].peerId)

      # but the relay peer is not
      node.peerManager.switch.peerStore.peers().anyIt(it.peerId == peers[3].peerId) ==
        false

    # all service peers are added to its service slot
    check:
      node.peerManager.serviceSlots[WakuStoreCodec].peerId == peers[0].peerId
      node.peerManager.serviceSlots[WakuLegacyLightPushCodec].peerId == peers[1].peerId
      node.peerManager.serviceSlots[WakuPeerExchangeCodec].peerId == peers[2].peerId

      # but the relay peer is not
      node.peerManager.serviceSlots.hasKey(WakuRelayCodec) == false

  asyncTest "connectedPeers() returns expected number of connections per protocol":
    # Create 4 nodes
    let nodes = toSeq(0 ..< 4).mapIt(newTestWakuNode(generateSecp256k1Key()))

    # Start them with relay + filter
    await allFutures(nodes.mapIt(it.start()))
    await allFutures(nodes.mapIt(it.mountRelay()))
    await allFutures(nodes.mapIt(it.mountFilter()))

    let pInfos = nodes.mapIt(it.switch.peerInfo.toRemotePeerInfo())

    # create some connections/streams
    check:
      # some relay connections
      (await nodes[0].peerManager.connectPeer(pInfos[1])) == true
      (await nodes[0].peerManager.connectPeer(pInfos[2])) == true
      (await nodes[1].peerManager.connectPeer(pInfos[2])) == true

      (await nodes[0].peerManager.dialConfirmed(pInfos[1], WakuFilterSubscribeCodec))
      (await nodes[0].peerManager.dialConfirmed(pInfos[2], WakuFilterSubscribeCodec))

      # isolated dial creates a relay conn under the hood (libp2p behaviour)
      (await nodes[2].peerManager.dialConfirmed(pInfos[3], WakuFilterSubscribeCodec))

    # assert physical connections
    check:
      nodes[0].peerManager.connectedPeers(WakuRelayCodec)[0].len == 0
      nodes[0].peerManager.connectedPeers(WakuRelayCodec)[1].len == 2

      nodes[0].peerManager.connectedPeers(WakuFilterSubscribeCodec)[0].len == 0
      nodes[0].peerManager.connectedPeers(WakuFilterSubscribeCodec)[1].len == 2

      nodes[1].peerManager.connectedPeers(WakuRelayCodec)[0].len == 1
      nodes[1].peerManager.connectedPeers(WakuRelayCodec)[1].len == 1

      nodes[1].peerManager.connectedPeers(WakuFilterSubscribeCodec)[0].len == 1
      nodes[1].peerManager.connectedPeers(WakuFilterSubscribeCodec)[1].len == 0

      nodes[2].peerManager.connectedPeers(WakuRelayCodec)[0].len == 2
      nodes[2].peerManager.connectedPeers(WakuRelayCodec)[1].len == 1

      nodes[2].peerManager.connectedPeers(WakuFilterSubscribeCodec)[0].len == 1
      nodes[2].peerManager.connectedPeers(WakuFilterSubscribeCodec)[1].len == 1

      nodes[3].peerManager.connectedPeers(WakuRelayCodec)[0].len == 1
      nodes[3].peerManager.connectedPeers(WakuRelayCodec)[1].len == 0

      nodes[3].peerManager.connectedPeers(WakuFilterSubscribeCodec)[0].len == 1
      nodes[3].peerManager.connectedPeers(WakuFilterSubscribeCodec)[1].len == 0

  asyncTest "getNumStreams() returns expected number of connections per protocol":
    # Create 2 nodes
    let nodes = toSeq(0 ..< 2).mapIt(newTestWakuNode(generateSecp256k1Key()))

    # Start them with relay + filter
    await allFutures(nodes.mapIt(it.start()))
    await allFutures(nodes.mapIt(it.mountRelay()))
    await allFutures(nodes.mapIt(it.mountFilter()))

    let pInfos = nodes.mapIt(it.switch.peerInfo.toRemotePeerInfo())

    require:
      # multiple streams are multiplexed over a single connection.
      # note that a relay connection is created under the hood when dialing a peer (libp2p behaviour)
      (await nodes[0].peerManager.dialConfirmed(pInfos[1], WakuFilterSubscribeCodec))
      (await nodes[0].peerManager.dialConfirmed(pInfos[1], WakuFilterSubscribeCodec))
      (await nodes[0].peerManager.dialConfirmed(pInfos[1], WakuFilterSubscribeCodec))
      (await nodes[0].peerManager.dialConfirmed(pInfos[1], WakuFilterSubscribeCodec))

    check:
      nodes[0].peerManager.getNumStreams(WakuRelayCodec) == (1, 1)
      nodes[0].peerManager.getNumStreams(WakuFilterSubscribeCodec) == (0, 4)

      nodes[1].peerManager.getNumStreams(WakuRelayCodec) == (1, 1)
      nodes[1].peerManager.getNumStreams(WakuFilterSubscribeCodec) == (4, 0)

  test "addServicePeer() and selectPeer() tolerate a peer without addresses":
    let pm = PeerManager.new(
      switch =
        SwitchBuilder.new().withRng(crypto.newRng()).withMplex().withNoise().build(),
      storage = nil,
    )
    let peerId = PeerId.init(generateSecp256k1Key()).tryGet()
    let addrless = RemotePeerInfo.init(peerId, @[])

    pm.addServicePeer(addrless, WakuStoreCodec)

    check:
      pm.selectPeer(WakuStoreCodec).isSome()

  test "selectPeer() returns the correct peer":
    # Valid peer id missing the last digit
    let basePeerId = "16Uiu2HAm7QGEZKujdSbbo1aaQyfDPQ6Bw3ybQnj6fruH5Dxwd7D"

    # Create peer manager
    let pm = PeerManager.new(
      switch =
        SwitchBuilder.new().withRng(crypto.newRng()).withMplex().withNoise().build(),
      storage = nil,
    )

    # Create 3 peer infos
    let peers = toSeq(1 .. 3)
      .mapIt(parsePeerInfo("/ip4/0.0.0.0/tcp/30300/p2p/" & basePeerId & $it))
      .filterIt(it.isOk())
      .mapIt(it.value)
    require:
      peers.len == 3

    # Add a peer[0] to the peerstore
    pm.switch.peerStore[AddressBook][peers[0].peerId] = peers[0].addrs
    pm.switch.peerStore[ProtoBook][peers[0].peerId] =
      @[WakuRelayCodec, WakuStoreCodec, WakuFilterSubscribeCodec]

    # When no service peers, we get one from the peerstore
    let selectedPeer1 = pm.selectPeer(WakuStoreCodec)
    check:
      selectedPeer1.isSome() == true
      selectedPeer1.get().peerId == peers[0].peerId

    # Same for other protocol
    let selectedPeer2 = pm.selectPeer(WakuFilterSubscribeCodec)
    check:
      selectedPeer2.isSome() == true
      selectedPeer2.get().peerId == peers[0].peerId

    # And return none if we dont have any peer for that protocol
    let selectedPeer3 = pm.selectPeer(WakuLegacyLightPushCodec)
    check:
      selectedPeer3.isSome() == false

    # Now we add service peers for different protocols peer[1..3]
    pm.addServicePeer(peers[1], WakuStoreCodec)
    pm.addServicePeer(peers[2], WakuLegacyLightPushCodec)

    # We no longer get one from the peerstore. Slots are being used instead.
    let selectedPeer4 = pm.selectPeer(WakuStoreCodec)
    check:
      selectedPeer4.isSome() == true
      selectedPeer4.get().peerId == peers[1].peerId

    let selectedPeer5 = pm.selectPeer(WakuLegacyLightPushCodec)
    check:
      selectedPeer5.isSome() == true
      selectedPeer5.get().peerId == peers[2].peerId

  test "selectPeer() picks only the exclusive peers and the service slot":
    let pm = PeerManager.new(
      switch =
        SwitchBuilder.new().withRng(crypto.newRng()).withMplex().withNoise().build(),
      storage = nil,
    )
    let peers = toSeq(1 .. 3).mapIt(
        RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
      )
    pm.switch.peerStore[ProtoBook][peers[0].peerId] = @[WakuStoreCodec]

    pm.setExclusivePeers(WakuStoreCodec, @[peers[1]])

    check:
      pm.selectPeers(WakuStoreCodec).mapIt(it.peerId) == @[peers[1].peerId]
      pm.selectPeer(WakuStoreCodec).get().peerId == peers[1].peerId

    pm.addServicePeer(peers[2], WakuStoreCodec)

    check pm.selectPeer(WakuStoreCodec).get().peerId == peers[2].peerId

  test "selectPeer() returns no peer when the exclusive list is empty":
    let pm = PeerManager.new(
      switch =
        SwitchBuilder.new().withRng(crypto.newRng()).withMplex().withNoise().build(),
      storage = nil,
    )
    let discovered =
      RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
    pm.switch.peerStore[ProtoBook][discovered.peerId] = @[WakuStoreCodec]

    pm.setExclusivePeers(WakuStoreCodec, @[])

    check pm.selectPeer(WakuStoreCodec).isNone()

  test "peer manager cant have more max connections than peerstore size":
    # Peerstore size can't be smaller than max connections
    let peerStoreSize = 20
    let maxConnections = 25

    expect(Defect):
      let pm = PeerManager.new(
        switch = SwitchBuilder
          .new()
          .withRng(crypto.newRng())
          .withMplex()
          .withNoise()
          .withPeerStore(peerStoreSize)
          .withMaxConnections(maxConnections)
          .build(),
        storage = nil,
      )

  test "prunePeerStore() correctly removes peers to match max quota":
    # Create peer manager
    let pm = PeerManager.new(
      switch = SwitchBuilder
        .new()
        .withRng(crypto.newRng())
        .withMplex()
        .withNoise()
        .withPeerStore(25)
        .withMaxConnections(20)
        .build(),
      maxFailedAttempts = 1,
      storage = nil,
      maxConnections = 20,
    )

    # Create 30 peers and add them to the peerstore
    let peers = toSeq(1 .. 30)
      .mapIt(
        parsePeerInfo("/ip4/0.0.0.0/tcp/0/p2p/" & $PeerId.random(crypto.newRng()).get())
      )
      .filterIt(it.isOk())
      .mapIt(it.value)
    for p in peers:
      pm.addPeer(p)

    # Check that we have 30 peers in the peerstore
    check:
      pm.switch.peerStore.peers.len == 30

    # fake that some peers failed to connected
    pm.switch.peerStore[NumberFailedConnBook][peers[0].peerId] = 2
    pm.switch.peerStore[NumberFailedConnBook][peers[1].peerId] = 2
    pm.switch.peerStore[NumberFailedConnBook][peers[2].peerId] = 2
    pm.switch.peerStore[NumberFailedConnBook][peers[3].peerId] = 2
    pm.switch.peerStore[NumberFailedConnBook][peers[4].peerId] = 2

    # fake that some peers are connected
    pm.switch.peerStore[ConnectionBook][peers[5].peerId] = Connected
    pm.switch.peerStore[ConnectionBook][peers[8].peerId] = Connected
    pm.switch.peerStore[ConnectionBook][peers[15].peerId] = Connected
    pm.switch.peerStore[ConnectionBook][peers[18].peerId] = Connected
    pm.switch.peerStore[ConnectionBook][peers[24].peerId] = Connected
    pm.switch.peerStore[ConnectionBook][peers[29].peerId] = Connected

    # Prune the peerstore (current=30, target=25)
    pm.prunePeerStore()

    check:
      # ensure peerstore was pruned
      pm.switch.peerStore.peers.len == 25

      # ensure connected peers were not pruned
      pm.switch.peerStore.peers.anyIt(it.peerId == peers[5].peerId)
      pm.switch.peerStore.peers.anyIt(it.peerId == peers[8].peerId)
      pm.switch.peerStore.peers.anyIt(it.peerId == peers[15].peerId)
      pm.switch.peerStore.peers.anyIt(it.peerId == peers[18].peerId)
      pm.switch.peerStore.peers.anyIt(it.peerId == peers[24].peerId)
      pm.switch.peerStore.peers.anyIt(it.peerId == peers[29].peerId)

      # ensure peers that failed were the first to be pruned
      not pm.switch.peerStore.peers.anyIt(it.peerId == peers[0].peerId)
      not pm.switch.peerStore.peers.anyIt(it.peerId == peers[1].peerId)
      not pm.switch.peerStore.peers.anyIt(it.peerId == peers[2].peerId)
      not pm.switch.peerStore.peers.anyIt(it.peerId == peers[3].peerId)
      not pm.switch.peerStore.peers.anyIt(it.peerId == peers[4].peerId)

  test "prunePeerStore() keeps a protected peer with no connection":
    let pm = PeerManager.new(
      switch = SwitchBuilder
        .new()
        .withRng(crypto.newRng())
        .withMplex()
        .withNoise()
        .withPeerStore(25)
        .withMaxConnections(20)
        .build(),
      storage = nil,
      maxConnections = 20,
    )
    proc peerWithoutShard(): RemotePeerInfo =
      ## A peer with no ENR, so the prune puts it with the peers without shard.
      return parsePeerInfo(
          "/ip4/0.0.0.0/tcp/0/p2p/" & $PeerId.random(crypto.newRng()).get()
        )
        .get()

    proc peerOnShard(): RemotePeerInfo =
      ## A peer with an ENR that has relay shard 0, so the prune sorts it by shard.
      let node = newTestWakuNode(
        generateSecp256k1Key(), clusterId = 0, subscribeShards = @[0'u16]
      )
      var info = node.switch.peerInfo.toRemotePeerInfo()
      info.enr = Opt.some(node.enr)
      return info

    # One protected peer and one unprotected peer for each pass of the prune.
    let protectedFailed = peerWithoutShard()
    let failed = peerWithoutShard()
    let protected = peerWithoutShard()
    let other = peerWithoutShard()
    let protectedOnShard = peerOnShard()
    let otherOnShard = peerOnShard()
    for p in [failed, other, otherOnShard]:
      pm.addPeer(p)
    for p in [protectedFailed, protected, protectedOnShard]:
      pm.addPeer(p)
      pm.protect(p.peerId, "mix")
    for p in [protectedFailed, failed]:
      pm.switch.peerStore[NumberFailedConnBook][p.peerId] = pm.maxFailedAttempts

    # A capacity of 0 makes the prune take every peer that it may take.
    pm.switch.peerStore.setCapacity(0)
    pm.prunePeerStore()

    check pm.switch.peerStore.peers.mapIt(it.peerId).toHashSet() ==
      [protected.peerId, protectedOnShard.peerId].toHashSet()

  test "protect() and unprotect() track protection tags independently":
    let pm = PeerManager.new(
      switch = SwitchBuilder
        .new()
        .withRng(crypto.newRng())
        .withMplex()
        .withNoise()
        .withPeerStore(25)
        .withMaxConnections(20)
        .build(),
      storage = nil,
      maxConnections = 20,
    )
    let peer = parsePeerInfo(
        "/ip4/0.0.0.0/tcp/0/p2p/" & $PeerId.random(crypto.newRng()).get()
      )
      .get()
    pm.addPeer(peer)

    check not pm.isProtected(peer.peerId)

    # Unprotecting an absent peer or tag is a no-op.
    pm.unprotect(peer.peerId, "mix")
    check not pm.isProtected(peer.peerId)

    # Duplicate protect calls with the same tag are idempotent.
    pm.protect(peer.peerId, "mix")
    pm.protect(peer.peerId, "mix")
    pm.protect(peer.peerId, "static")
    check pm.isProtected(peer.peerId)

    # Removing an unrelated tag keeps the peer protected.
    pm.unprotect(peer.peerId, "other")
    check pm.isProtected(peer.peerId)

    # Removing one tag leaves the peer protected under the remaining tag.
    pm.unprotect(peer.peerId, "mix")
    check pm.isProtected(peer.peerId)

    pm.switch.peerStore.setCapacity(0)
    pm.prunePeerStore()
    check pm.switch.peerStore.peers.anyIt(it.peerId == peer.peerId)

    # Removing the last tag unprotects the peer so prunePeerStore deletes it.
    pm.unprotect(peer.peerId, "static")
    check not pm.isProtected(peer.peerId)

    pm.prunePeerStore()
    check not pm.switch.peerStore.peers.anyIt(it.peerId == peer.peerId)

  asyncTest "startStaticPeersRedial() protects disconnected static peers and unprotects on stop()":
    let pm = PeerManager.new(
      switch = SwitchBuilder
        .new()
        .withRng(crypto.newRng())
        .withMplex()
        .withNoise()
        .withPeerStore(25)
        .withMaxConnections(20)
        .build(),
      storage = nil,
      maxConnections = 20,
    )
    defer:
      pm.stop()

    let staticAddr = "/ip4/0.0.0.0/tcp/0/p2p/" & $PeerId.random(crypto.newRng()).get()
    let sharedAddr = "/ip4/0.0.0.0/tcp/0/p2p/" & $PeerId.random(crypto.newRng()).get()
    let selfAddr = "/ip4/0.0.0.0/tcp/0/p2p/" & $pm.switch.peerInfo.peerId
    let staticPeer = parsePeerInfo(staticAddr).get()
    let sharedPeer = parsePeerInfo(sharedAddr).get()
    let otherPeer = parsePeerInfo(
        "/ip4/0.0.0.0/tcp/0/p2p/" & $PeerId.random(crypto.newRng()).get()
      )
      .get()
    for p in [staticPeer, sharedPeer, otherPeer]:
      pm.addPeer(p)
    pm.protect(sharedPeer.peerId, "mix")

    pm.startStaticPeersRedial(@[staticAddr, sharedAddr, selfAddr, "not-a-multiaddr"])

    check:
      pm.isProtected(staticPeer.peerId)
      pm.isProtected(sharedPeer.peerId)
      not pm.isProtected(pm.switch.peerInfo.peerId)
      not pm.isProtected(otherPeer.peerId)

    pm.switch.peerStore.setCapacity(0)
    pm.prunePeerStore()
    check pm.switch.peerStore.peers.mapIt(it.peerId).toHashSet() ==
      [staticPeer.peerId, sharedPeer.peerId].toHashSet()

    # Stopping releases only the "static" tag and keeps other tags intact.
    pm.stop()
    check:
      not pm.isProtected(staticPeer.peerId)
      pm.isProtected(sharedPeer.peerId)

    pm.prunePeerStore()
    check pm.switch.peerStore.peers.mapIt(it.peerId).toHashSet() ==
      [sharedPeer.peerId].toHashSet()

  asyncTest "startStaticPeersRedial() replaces previous static peer protection":
    let pm = PeerManager.new(
      switch = SwitchBuilder
        .new()
        .withRng(crypto.newRng())
        .withMplex()
        .withNoise()
        .withPeerStore(25)
        .withMaxConnections(20)
        .build(),
      storage = nil,
      maxConnections = 20,
    )
    defer:
      pm.stop()

    let firstAddr = "/ip4/0.0.0.0/tcp/0/p2p/" & $PeerId.random(crypto.newRng()).get()
    let secondAddr = "/ip4/0.0.0.0/tcp/0/p2p/" & $PeerId.random(crypto.newRng()).get()
    let firstPeer = parsePeerInfo(firstAddr).get()
    let secondPeer = parsePeerInfo(secondAddr).get()

    pm.startStaticPeersRedial(@[firstAddr])
    check pm.isProtected(firstPeer.peerId)

    pm.startStaticPeersRedial(@[secondAddr])
    check:
      not pm.isProtected(firstPeer.peerId)
      pm.isProtected(secondPeer.peerId)

  asyncTest "startStaticPeersRedial() skips loop when no valid remote peer parses":
    privateAccess(PeerManager)
    let pm = PeerManager.new(
      switch = SwitchBuilder
        .new()
        .withRng(crypto.newRng())
        .withMplex()
        .withNoise()
        .withPeerStore(25)
        .withMaxConnections(20)
        .build(),
      storage = nil,
      maxConnections = 20,
    )
    defer:
      pm.stop()

    let selfAddr = "/ip4/0.0.0.0/tcp/0/p2p/" & $pm.switch.peerInfo.peerId
    pm.startStaticPeersRedial(@[selfAddr, "not-a-multiaddr"])

    check:
      pm.staticRedialLoopHandle.isNil()
      not pm.isProtected(pm.switch.peerInfo.peerId)

  asyncTest "prunePeerStore() failed-dial pass prunes a static peer while keeping its static tag":
    let pm = PeerManager.new(
      switch = SwitchBuilder
        .new()
        .withRng(crypto.newRng())
        .withMplex()
        .withNoise()
        .withPeerStore(25)
        .withMaxConnections(20)
        .build(),
      storage = nil,
      maxConnections = 20,
    )
    defer:
      pm.stop()

    let staticAddr = "/ip4/0.0.0.0/tcp/0/p2p/" & $PeerId.random(crypto.newRng()).get()
    let staticPeer = parsePeerInfo(staticAddr).get()
    pm.addPeer(staticPeer)
    pm.startStaticPeersRedial(@[staticAddr])
    pm.switch.peerStore[NumberFailedConnBook][staticPeer.peerId] = pm.maxFailedAttempts

    pm.switch.peerStore.setCapacity(0)
    pm.prunePeerStore()

    check:
      not pm.switch.peerStore.peerExists(staticPeer.peerId)
      pm.isProtected(staticPeer.peerId)

    # When redial adds the peer back, its static tag keeps it through disconnected prunes.
    pm.addPeer(staticPeer)
    pm.prunePeerStore()
    check pm.switch.peerStore.peerExists(staticPeer.peerId)

  asyncTest "canBeConnected() returns correct value":
    let pm = PeerManager.new(
      switch = SwitchBuilder
        .new()
        .withRng(crypto.newRng())
        .withMplex()
        .withNoise()
        .withPeerStore(25)
        .withMaxConnections(20)
        .build(),
      initialBackoffInSec = 1,
        # with InitialBackoffInSec = 1 backoffs are: 1, 2, 4, 8secs.
      backoffFactor = 2,
      maxFailedAttempts = 10,
      storage = nil,
      maxConnections = 20,
    )
    var p1: PeerId
    require p1.init("QmeuZJbXrszW2jdT7GdduSjQskPU3S7vvGWKtKgDfkDvW" & "1")

    # new peer with no errors can be connected
    check:
      pm.canBeConnected(p1) == true

    # peer with ONE error that just failed
    pm.switch.peerStore[NumberFailedConnBook][p1] = 1
    pm.switch.peerStore[LastFailedConnBook][p1] = Moment.init(getTime().toUnix, Second)
    # we cant connect right now
    check:
      pm.canBeConnected(p1) == false

    # but we can after the first backoff of 1 seconds
    pm.switch.peerStore[LastFailedConnBook][p1] =
      Moment.init(getTime().toUnix - 1, Second)
    check:
      pm.canBeConnected(p1) == true

    # peer with TWO errors, we can connect until 2 seconds have passed
    pm.switch.peerStore[NumberFailedConnBook][p1] = 2

    # cant be connected after 1 second
    pm.switch.peerStore[LastFailedConnBook][p1] =
      Moment.init(getTime().toUnix - 1, Second)
    check:
      pm.canBeConnected(p1) == false

    # can be connected after 2 seconds
    pm.switch.peerStore[LastFailedConnBook][p1] =
      Moment.init(getTime().toUnix - 2, Second)
    check:
      pm.canBeConnected(p1) == true

    # can't be connected if failed attempts are equal to maxFailedAttempts
    pm.maxFailedAttempts = 2
    check:
      pm.canBeConnected(p1) == false

  test "peer manager must fail if max backoff is over a week":
    # Should result in overflow exception
    expect(Defect):
      let pm = PeerManager.new(
        switch = SwitchBuilder
          .new()
          .withRng(crypto.newRng())
          .withMplex()
          .withNoise()
          .withPeerStore(25)
          .withMaxConnections(20)
          .build(),
        maxFailedAttempts = 150,
        storage = nil,
        maxConnections = 20,
      )

    # Should result in backoff > 1 week
    expect(Defect):
      let pm = PeerManager.new(
        switch = SwitchBuilder
          .new()
          .withRng(crypto.newRng())
          .withMplex()
          .withNoise()
          .withPeerStore(25)
          .withMaxConnections(20)
          .build(),
        maxFailedAttempts = 10,
        storage = nil,
        maxConnections = 20,
      )

    let pm = PeerManager.new(
      switch = SwitchBuilder
        .new()
        .withRng(crypto.newRng())
        .withMplex()
        .withNoise()
        .withPeerStore(25)
        .withMaxConnections(20)
        .build(),
      maxFailedAttempts = 5,
      storage = nil,
      maxConnections = 20,
    )

  asyncTest "colocationLimit is enforced by pruneConnsByIp()":
    # Create 5 nodes
    let nodes = toSeq(0 ..< 5).mapIt(newTestWakuNode(generateSecp256k1Key()))

    # Start them with relay + filter
    await allFutures(nodes.mapIt(it.start()))
    await allFutures(nodes.mapIt(it.mountRelay()))

    let pInfos = nodes.mapIt(it.switch.peerInfo.toRemotePeerInfo())

    # force max 1 conn per ip
    nodes[0].peerManager.colocationLimit = 1

    var exceeded: seq[EventNodeError]
    let brokerCtx = globalBrokerContext()
    let handle = EventNodeError
      .listen(
        brokerCtx,
        proc(event: EventNodeError) {.async: (raises: []).} =
          if event.kind == NodeErrorKind.IpColocationLimitExceeded:
            exceeded.add(event)
        ,
      )
      .tryGet()

    # 2 in connections
    discard await nodes[1].peerManager.connectPeer(pInfos[0])
    discard await nodes[2].peerManager.connectPeer(pInfos[0])
    checkUntilTimeout:
      nodes[1 .. 2].countIt(it.switch.isConnected(nodes[0].switch.peerInfo.peerId)) == 1

    # but one is pruned
    check nodes[0].peerManager.switch.connManager.getConnections().len == 1

    # 2 out connections
    discard await nodes[0].peerManager.connectPeer(pInfos[3])
    discard await nodes[0].peerManager.connectPeer(pInfos[4])
    checkUntilTimeout:
      nodes[0].peerManager.switch.connManager.getConnections().len == 1

    # they are also prunned
    check nodes[0].peerManager.switch.connManager.getConnections().len == 1

    # we should have 4 peers (2in/2out) but due to collocation limit
    # they are pruned to max 1
    check:
      nodes[0].peerManager.ipTable["127.0.0.1"].len == 1
      nodes[0].peerManager.switch.connManager.getConnections().len == 1
      nodes[0].peerManager.switch.peerStore.peers().len == 1

    # every pruning is reported, naming the ip, the limit and the pruned peer
    checkUntilTimeout:
      exceeded.len >= 3
    check:
      exceeded.allIt(it.detail("ip") == "127.0.0.1")
      exceeded.allIt(it.detail("colocationLimit") == "1")
      exceeded.allIt(it.detail("prunedPeers").len > 0)

    await EventNodeError.dropListener(brokerCtx, handle)
    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "Retrieve peer that mounted peer exchange":
    let
      node1 = newTestWakuNode(generateSecp256k1Key(), getPrimaryIPAddr(), Port(0))
      node2 = newTestWakuNode(generateSecp256k1Key(), getPrimaryIPAddr(), Port(0))

    await allFutures(node1.start(), node2.start())
    await allFutures(node1.mountRelay(), node2.mountRelay())
    await allFutures(node1.mountPeerExchange(), node2.mountPeerExchange())

    await node1.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])

    var r = node1.peerManager.selectPeer(WakuRelayCodec)
    assert r.isSome(), "could not retrieve peer mounting WakuRelayCodec"

    r = node1.peerManager.selectPeer(WakuPeerExchangeCodec)
    assert r.isSome(), "could not retrieve peer mounting WakuPeerExchangeCodec"

  asyncTest "selectPeer() filters peers by shard using ENR":
    ## Given: A peer manager with 3 peers having different shards in their ENRs
    let
      clusterId = 0.uint16
      shardId0 = 0.uint16
      shardId1 = 1.uint16

    # Create 3 nodes with different shards
    let nodes = @[
      newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[shardId0]
      ),
      newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[shardId1]
      ),
      newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[shardId0]
      ),
    ]

    await allFutures(nodes.mapIt(it.start()))
    for node in nodes:
      discard await node.mountRelay()

    # Get peer infos with ENRs
    let peerInfos = collect:
      for node in nodes:
        var peerInfo = node.switch.peerInfo.toRemotePeerInfo()
        peerInfo.enr = Opt.some(node.enr)
        peerInfo

    # Add all peers to node 0's peer manager and peerstore
    for i in 1 .. 2:
      nodes[0].peerManager.addPeer(peerInfos[i])
      nodes[0].peerManager.switch.peerStore[AddressBook][peerInfos[i].peerId] =
        peerInfos[i].addrs
      nodes[0].peerManager.switch.peerStore[ProtoBook][peerInfos[i].peerId] =
        @[WakuRelayCodec]

    ## When: We select a peer for shard 0
    let shard0Topic = Opt.some(PubsubTopic("/waku/2/rs/0/0"))
    let selectedPeer0 = nodes[0].peerManager.selectPeer(WakuRelayCodec, shard0Topic)

    ## Then: Only peers supporting shard 0 are considered (nodes 2, not node 1)
    check:
      selectedPeer0.isSome()
      selectedPeer0.get().peerId != peerInfos[1].peerId # node1 has shard 1
      selectedPeer0.get().peerId == peerInfos[2].peerId # node2 has shard 0

    ## When: We select a peer for shard 1
    let shard1Topic = Opt.some(PubsubTopic("/waku/2/rs/0/1"))
    let selectedPeer1 = nodes[0].peerManager.selectPeer(WakuRelayCodec, shard1Topic)

    ## Then: Only peer with shard 1 is selected
    check:
      selectedPeer1.isSome()
      selectedPeer1.get().peerId == peerInfos[1].peerId # node1 has shard 1

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "selectPeer() filters peers by shard using shards field":
    ## Given: A peer manager with peers having shards in RemotePeerInfo (no ENR)
    let
      clusterId = 0.uint16
      shardId0 = 0.uint16
      shardId1 = 1.uint16

    # Create peer manager
    let pm = PeerManager.new(
      switch = SwitchBuilder.new().withRng(rng()).withMplex().withNoise().build(),
      storage = nil,
    )

    # Create peer infos with shards field populated (simulating metadata exchange)
    let basePeerId = "16Uiu2HAm7QGEZKujdSbbo1aaQyfDPQ6Bw3ybQnj6fruH5Dxwd7D"
    let peers = toSeq(1 .. 3)
      .mapIt(parsePeerInfo("/ip4/0.0.0.0/tcp/30300/p2p/" & basePeerId & $it))
      .filterIt(it.isOk())
      .mapIt(it.value)
    require:
      peers.len == 3

    # Manually populate the shards field (ENR is not available)
    var peerInfos: seq[RemotePeerInfo] = @[]
    for i, peer in peers:
      var peerInfo = RemotePeerInfo.init(peer.peerId, peer.addrs)
      # Peer 0 and 2 have shard 0, peer 1 has shard 1
      peerInfo.shards =
        if i == 1:
          @[shardId1]
        else:
          @[shardId0]
      # Note: ENR is intentionally left as none
      peerInfos.add(peerInfo)

    # Add peers to peerstore
    for peerInfo in peerInfos:
      pm.switch.peerStore[AddressBook][peerInfo.peerId] = peerInfo.addrs
      pm.switch.peerStore[ProtoBook][peerInfo.peerId] = @[WakuRelayCodec]
      # simulate metadata exchange by setting shards field in peerstore
      pm.switch.peerStore.setShardInfo(peerInfo.peerId, peerInfo.shards)

    ## When: We select a peer for shard 0
    let shard0Topic = Opt.some(PubsubTopic("/waku/2/rs/0/0"))
    let selectedPeer0 = pm.selectPeer(WakuRelayCodec, shard0Topic)

    ## Then: Peers with shard 0 in shards field are selected
    check:
      selectedPeer0.isSome()
      selectedPeer0.get().peerId in [peerInfos[0].peerId, peerInfos[2].peerId]

    ## When: We select a peer for shard 1
    let shard1Topic = Opt.some(PubsubTopic("/waku/2/rs/0/1"))
    let selectedPeer1 = pm.selectPeer(WakuRelayCodec, shard1Topic)

    ## Then: Peer with shard 1 in shards field is selected
    check:
      selectedPeer1.isSome()
      selectedPeer1.get().peerId == peerInfos[1].peerId

  asyncTest "selectPeer() handles invalid pubsub topic gracefully":
    ## Given: A peer manager with valid peers
    let node =
      newTestWakuNode(generateSecp256k1Key(), clusterId = 0, subscribeShards = @[0'u16])
    await node.start()

    # Add a peer
    let peer = newTestWakuNode(generateSecp256k1Key())
    await peer.start()
    discard await peer.mountRelay()

    var peerInfo = peer.switch.peerInfo.toRemotePeerInfo()
    peerInfo.enr = Opt.some(peer.enr)
    node.peerManager.addPeer(peerInfo)
    node.peerManager.switch.peerStore[ProtoBook][peerInfo.peerId] = @[WakuRelayCodec]

    ## When: selectPeer is called with malformed pubsub topic
    let invalidTopics = @[
      Opt.some(PubsubTopic("invalid-topic")),
      Opt.some(PubsubTopic("/waku/2/invalid")),
      Opt.some(PubsubTopic("/waku/2/rs/abc/0")), # non-numeric cluster
      Opt.some(PubsubTopic("")), # empty topic
    ]

    ## Then: Returns Opt.none(RemotePeerInfo) without crashing
    for invalidTopic in invalidTopics:
      let selected = node.peerManager.selectPeer(WakuRelayCodec, invalidTopic)
      check:
        selected.isNone()

    await allFutures(node.stop(), peer.stop())

  asyncTest "selectPeer() prioritizes ENR over shards field":
    ## Given: A peer with both ENR and shards field populated
    let
      clusterId = 0.uint16
      shardId0 = 0.uint16
      shardId1 = 1.uint16

    let node = newTestWakuNode(
      generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[shardId0]
    )
    await node.start()
    discard await node.mountRelay()

    # Create peer with ENR containing shard 0
    let peer = newTestWakuNode(
      generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[shardId0]
    )
    await peer.start()
    discard await peer.mountRelay()

    # Create peer info with ENR (shard 0) but set shards field to shard 1
    var peerInfo = peer.switch.peerInfo.toRemotePeerInfo()
    peerInfo.enr = Opt.some(peer.enr) # ENR has shard 0
    peerInfo.shards = @[shardId1] # shards field has shard 1

    node.peerManager.addPeer(peerInfo)
    node.peerManager.switch.peerStore[ProtoBook][peerInfo.peerId] = @[WakuRelayCodec]
    # simulate metadata exchange by setting shards field in peerstore
    node.peerManager.switch.peerStore.setShardInfo(peerInfo.peerId, peerInfo.shards)

    ## When: We select for shard 0
    let shard0Topic = Opt.some(PubsubTopic("/waku/2/rs/0/0"))
    let selectedPeer = node.peerManager.selectPeer(WakuRelayCodec, shard0Topic)

    ## Then: Peer is selected because ENR (shard 0) takes precedence
    check:
      selectedPeer.isSome()
      selectedPeer.get().peerId == peerInfo.peerId

    ## When: We select for shard 1
    let shard1Topic = Opt.some(PubsubTopic("/waku/2/rs/0/1"))
    let selectedPeer1 = node.peerManager.selectPeer(WakuRelayCodec, shard1Topic)

    ## Then: Peer is still selected because shards field is checked as fallback
    check:
      selectedPeer1.isSome()
      selectedPeer1.get().peerId == peerInfo.peerId

    await allFutures(node.stop(), peer.stop())

  asyncTest "selectPeers() and selectPeer() prefer connected peers over unconnected ones":
    let
      clusterId = 0'u16
      shard0Topic = Opt.some(PubsubTopic("/waku/2/rs/0/0"))
      shard1Topic = Opt.some(PubsubTopic("/waku/2/rs/0/1"))
      node = newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[0'u16]
      )
      connA = newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[0'u16]
      )
      connB = newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[0'u16]
      )
      connOtherShard = newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[1'u16]
      )

    await allFutures(node.start(), connA.start(), connB.start(), connOtherShard.start())
    defer:
      await allFutures(node.stop(), connA.stop(), connB.stop(), connOtherShard.stop())

    let
      connAInfo = connA.switch.peerInfo.toRemotePeerInfo()
      connBInfo = connB.switch.peerInfo.toRemotePeerInfo()
      connOtherInfo = connOtherShard.switch.peerInfo.toRemotePeerInfo()
      unconnA = RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
      unconnB = RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
      slotted = RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])

    await node.connectToNodes(@[connAInfo, connBInfo, connOtherInfo])

    let peerStore = node.peerManager.switch.peerStore
    for peer in [connAInfo, connBInfo, unconnA, unconnB]:
      node.peerManager.addPeer(peer)
      peerStore[ProtoBook][peer.peerId] = @[WakuFilterSubscribeCodec]
      peerStore.setShardInfo(peer.peerId, @[0'u16])

    node.peerManager.addPeer(connOtherInfo)
    peerStore[ProtoBook][connOtherInfo.peerId] = @[WakuFilterSubscribeCodec]
    peerStore.setShardInfo(connOtherInfo.peerId, @[1'u16])

    let
      connectedIds = toHashSet([connAInfo.peerId, connBInfo.peerId])
      unconnectedIds = toHashSet([unconnA.peerId, unconnB.peerId])

    var pickedFirst = initHashSet[PeerId]()
    for _ in 0 ..< 40:
      let ranked = node.peerManager.selectPeers(WakuFilterSubscribeCodec, shard0Topic)
      check:
        ranked.len == 4
        toHashSet([ranked[0].peerId, ranked[1].peerId]) == connectedIds
        toHashSet([ranked[2].peerId, ranked[3].peerId]) == unconnectedIds

      let selected = node.peerManager.selectPeer(WakuFilterSubscribeCodec, shard0Topic)
      check:
        selected.isSome()
        selected.get().peerId in connectedIds
      pickedFirst.incl(selected.get().peerId)

    # Connected candidates stay shuffled within their group.
    check pickedFirst == connectedIds

    # Shard filtering still excludes connected peers on another shard.
    let shard1Selected =
      node.peerManager.selectPeer(WakuFilterSubscribeCodec, shard1Topic)
    check:
      shard1Selected.isSome()
      shard1Selected.get().peerId == connOtherInfo.peerId

    # After disconnecting, all candidates are unconnected and selected uniformly.
    await allFutures(
      node.switch.disconnect(connAInfo.peerId), node.switch.disconnect(connBInfo.peerId)
    )
    var sawUnconnectedFirst = false
    for _ in 0 ..< 40:
      let fallback = node.peerManager.selectPeer(WakuFilterSubscribeCodec, shard0Topic)
      check:
        fallback.isSome()
        fallback.get().peerId in connectedIds + unconnectedIds
      if fallback.get().peerId in unconnectedIds:
        sawUnconnectedFirst = true
    check sawUnconnectedFirst

    # Service slot still takes precedence over connected peers in selectPeer.
    await node.connectToNodes(@[connAInfo])
    node.peerManager.addServicePeer(slotted, WakuFilterSubscribeCodec)
    let slotSelected =
      node.peerManager.selectPeer(WakuFilterSubscribeCodec, shard0Topic)
    check:
      slotSelected.isSome()
      slotSelected.get().peerId == slotted.peerId

  asyncTest "selectPeers() and selectPeer() deprioritize failed peers while keeping fallback":
    let
      clusterId = 0'u16
      shard0Topic = Opt.some(PubsubTopic("/waku/2/rs/0/0"))
      node = newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[0'u16]
      )
      connPeer = newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[0'u16]
      )

    await allFutures(node.start(), connPeer.start())
    defer:
      await allFutures(node.stop(), connPeer.stop())

    let
      connInfo = connPeer.switch.peerInfo.toRemotePeerInfo()
      unconnInfo =
        RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
      slotted = RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
      deprioSlot = toHashSet([slotted.peerId])

    # Sole slotted peer stays selectable as fallback when deprioritized.
    node.peerManager.addServicePeer(slotted, WakuLightPushCodec)
    check:
      node.peerManager
        .selectPeer(WakuLightPushCodec, shard0Topic, deprioritize = deprioSlot)
        .get().peerId == slotted.peerId

    # With another candidate available, deprioritizing the slot peer rotates off it.
    await node.connectToNodes(@[connInfo])
    let peerStore = node.peerManager.switch.peerStore
    for peer in [connInfo, unconnInfo]:
      node.peerManager.addPeer(peer)
      peerStore[ProtoBook][peer.peerId] = @[WakuLightPushCodec]
      peerStore.setShardInfo(peer.peerId, @[0'u16])

    check:
      node.peerManager.selectPeer(WakuLightPushCodec, shard0Topic).get().peerId ==
        slotted.peerId
      node.peerManager
        .selectPeer(WakuLightPushCodec, shard0Topic, deprioritize = deprioSlot)
        .get().peerId == connInfo.peerId

    # Deprioritizing a connected peer ranks it behind an unconnected peer.
    let deprioConnAndSlot = toHashSet([slotted.peerId, connInfo.peerId])
    check:
      node.peerManager
        .selectPeers(WakuLightPushCodec, shard0Topic, deprioritize = deprioConnAndSlot)
        .mapIt(it.peerId) == @[unconnInfo.peerId, connInfo.peerId]
      node.peerManager
        .selectPeer(WakuLightPushCodec, shard0Topic, deprioritize = deprioConnAndSlot)
        .get().peerId == unconnInfo.peerId

    # When all candidates are deprioritized, connected peers still precede unconnected ones.
    let deprioAll = toHashSet([slotted.peerId, connInfo.peerId, unconnInfo.peerId])
    for _ in 0 ..< 10:
      check:
        node.peerManager
          .selectPeers(WakuLightPushCodec, shard0Topic, deprioritize = deprioAll)
          .mapIt(it.peerId) == @[connInfo.peerId, unconnInfo.peerId]
        node.peerManager
          .selectPeer(WakuLightPushCodec, shard0Topic, deprioritize = deprioAll)
          .get().peerId == connInfo.peerId

    # Deprioritizing works with exclusivePeers as well.
    let
      exclusiveA =
        RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
      exclusiveB =
        RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
      deprioExclusiveA = toHashSet([exclusiveA.peerId])
    node.peerManager.setExclusivePeers(WakuLightPushCodec, @[exclusiveA, exclusiveB])
    for _ in 0 ..< 10:
      check:
        node.peerManager
          .selectPeers(WakuLightPushCodec, shard0Topic, deprioritize = deprioExclusiveA)
          .mapIt(it.peerId) == @[exclusiveB.peerId, exclusiveA.peerId]

  asyncTest "selectPeers() and selectPeer() skip excluded slot and candidate peers":
    let node = newTestWakuNode(generateSecp256k1Key())
    await node.start()
    defer:
      await node.stop()

    let
      slotted = RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
      discovered =
        RemotePeerInfo.init(PeerId.init(generateSecp256k1Key()).tryGet(), @[])
    node.peerManager.addServicePeer(slotted, WakuLightPushCodec)
    node.peerManager.addPeer(discovered)
    node.peerManager.switch.peerStore[ProtoBook][discovered.peerId] =
      @[WakuLightPushCodec]

    let
      exclSlot = toHashSet([slotted.peerId])
      exclAll = toHashSet([slotted.peerId, discovered.peerId])
    check:
      node.peerManager.selectPeer(WakuLightPushCodec, exclude = exclSlot).get().peerId ==
        discovered.peerId
      node.peerManager.selectPeer(WakuLightPushCodec, exclude = exclAll).isNone()
      node.peerManager.selectPeers(WakuLightPushCodec, exclude = exclAll).len == 0

proc newRelayNodes(
    count: int, maxConnections = MaxConnections, sharded = false, shards = @[0'u16]
): Future[seq[WakuNode]] {.async.} =
  ## Started relay nodes whose own peer managers do not dial or prune. With
  ## `sharded`, each node mounts metadata for `shards` on cluster 0 and
  ## advertises relay in its ENR, as sharded peer management needs.
  let wakuFlags =
    if sharded:
      Opt.some(CapabilitiesBitfield.init(@[Relay]))
    else:
      Opt.none(CapabilitiesBitfield)
  let nodes = toSeq(0 ..< count).mapIt(
      newTestWakuNode(
        generateSecp256k1Key(),
        maxConnections = maxConnections,
        subscribeShards = shards,
        wakuFlags = wakuFlags,
      )
    )
  if sharded:
    for node in nodes:
      node.mountMetadata(0, shards).isOkOr:
        raiseAssert "failed to mount metadata: " & error
  await allFutures(nodes.mapIt(it.start()))
  for node in nodes:
    (await node.mountRelay()).isOkOr:
      raiseAssert "failed to mount relay: " & error
    node.peerManager.stop()
  return nodes

proc connectAllTo(node: WakuNode, peers: seq[WakuNode]) {.async.} =
  for peer in peers:
    doAssert await peer.peerManager.connectPeer(node.peerInfo.toRemotePeerInfo())

proc inRelayPeers(node: WakuNode): int =
  node.peerManager.connectedPeers(WakuRelayCodec)[0].len

proc subscribeShards(node: WakuNode, shards: openArray[uint16]) =
  proc noHandler(topic: PubsubTopic, msg: WakuMessage): Future[void] {.async, gcsafe.} =
    discard

  for shard in shards:
    node.wakuRelay.subscribe("/waku/2/rs/0/" & $shard, noHandler)

proc newRelayLessPeer(node: WakuNode): Future[Switch] {.async.} =
  ## A peer that `node` takes for a relay peer while no relay stream can open
  ## between them, as when the relay peer limit refused it. It speaks filter, so
  ## that `node` keeps it after identify.
  let switch = newTestSwitch()
  let filterStub = LPProtocol(codecs: @[WakuFilterSubscribeCodec])
  filterStub.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    await stream.join()
  switch.mount(filterStub)
  await switch.start()

  await switch.connect(node.peerInfo.peerId, node.peerInfo.addrs)
  let peerStore = node.peerManager.switch.peerStore
  let peerId = switch.peerInfo.peerId
  checkUntilTimeout:
    WakuFilterSubscribeCodec in peerStore[ProtoBook][peerId]
  peerStore[ProtoBook][peerId] = peerStore[ProtoBook][peerId] & @[WakuRelayCodec]
  return switch

suite "Peer Manager - relay limit":
  asyncTest "the join time of a peer is kept while it is connected":
    let nodes = await newRelayNodes(2)
    let peerId = nodes[1].peerInfo.peerId

    await nodes[0].connectAllTo(@[nodes[1]])
    checkUntilTimeout:
      nodes[0].peerManager.connectedSince(peerId).isSome()

    await nodes[0].peerManager.disconnectNode(peerId)
    checkUntilTimeout:
      nodes[0].peerManager.connectedSince(peerId).isNone()

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "hasStreamOtherThan() is true only while a stream of another protocol is open":
    let nodes = await newRelayNodes(2)
    await allFutures(nodes.mapIt(it.mountFilter()))
    let (client, server) = (nodes[0], nodes[1])

    await server.connectAllTo(@[client])
    checkUntilTimeout:
      server.inRelayPeers() == 1
      not server.peerManager.hasStreamOtherThan(client.peerInfo.peerId, WakuRelayCodec)

    let stream = (
      await client.peerManager.dialPeer(
        server.peerInfo.toRemotePeerInfo(), WakuFilterSubscribeCodec
      )
    ).valueOr:
      raiseAssert "failed to open a filter stream"
    # The dialled stream carries its protocol only after a read takes the
    # server's acknowledgement, as in `dialConfirmed`.
    var buf: array[1, byte]
    discard
      await stream.readOnce(addr buf[0], buf.len).withTimeout(chronos.milliseconds(200))
    checkUntilTimeout:
      server.peerManager.hasStreamOtherThan(client.peerInfo.peerId, WakuRelayCodec)
      client.peerManager.hasStreamOtherThan(server.peerInfo.peerId, WakuRelayCodec)

    await stream.close()
    checkUntilTimeout:
      not server.peerManager.hasStreamOtherThan(client.peerInfo.peerId, WakuRelayCodec)

    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "pruning spares a peer with an open service stream and evicts another one":
    # maxConnections 16 gives a relay peer limit of 8: 6 inbound and 2 outbound
    let node = (await newRelayNodes(1, maxConnections = 16))[0]
    await node.mountFilter()
    let peers = await newRelayNodes(8)
    node.peerManager.evictionGrace = ZeroDuration

    await node.connectAllTo(peers)
    let stream = (
      await peers[0].peerManager.dialPeer(
        node.peerInfo.toRemotePeerInfo(), WakuFilterSubscribeCodec
      )
    ).valueOr:
      raiseAssert "failed to open a filter stream"
    checkUntilTimeout:
      node.inRelayPeers() == 8
      node.peerManager.hasStreamOtherThan(peers[0].peerInfo.peerId, WakuRelayCodec)

    await node.peerManager.connectToRelayPeers()

    checkUntilTimeout:
      node.inRelayPeers() == 6
    check node.switch.isConnected(peers[0].peerInfo.peerId)

    await stream.close()
    await allFutures((@[node] & peers).mapIt(it.stop()))

  asyncTest "a node at its relay peer limit dials no relay peer":
    let node = (await newRelayNodes(1, maxConnections = 16))[0]
    let peers = await newRelayNodes(9)
    node.peerManager.evictionGrace = chronos.hours(1)

    await node.connectAllTo(peers[0 ..< 8])
    checkUntilTimeout:
      node.inRelayPeers() == 8
    node.peerManager.addPeer(peers[8].peerInfo.toRemotePeerInfo())

    await node.peerManager.connectToRelayPeers()
    await sleepAsync(chronos.milliseconds(300))

    # Within the grace period pruning frees no slot
    check:
      node.inRelayPeers() == 8
      not node.switch.isConnected(peers[8].peerInfo.peerId)

    await allFutures((@[node] & peers).mapIt(it.stop()))

  asyncTest "a node at its relay peer limit dials a relay peer into the slot that pruning frees":
    let node = (await newRelayNodes(1, maxConnections = 16))[0]
    let peers = await newRelayNodes(9)
    node.peerManager.evictionGrace = ZeroDuration

    await node.connectAllTo(peers[0 ..< 8])
    checkUntilTimeout:
      node.inRelayPeers() == 8
    node.peerManager.addPeer(peers[8].peerInfo.toRemotePeerInfo())

    await node.peerManager.connectToRelayPeers()

    checkUntilTimeout:
      node.inRelayPeers() == 6
      node.peerManager.connectedPeers(WakuRelayCodec)[1] == @[peers[8].peerInfo.peerId]

    await allFutures((@[node] & peers).mapIt(it.stop()))

  asyncTest "a full node admits a new relay peer and the next pass prunes back to the inbound target":
    # maxConnections 16 gives a relay peer limit of 8: 6 inbound and 2 outbound
    let node = (await newRelayNodes(1, maxConnections = 16))[0]
    let peers = await newRelayNodes(9)
    node.peerManager.evictionGrace = ZeroDuration

    await node.connectAllTo(peers[0 ..< 6])
    await node.peerManager.connectToNodes(
      peers[6 ..< 8].mapIt(it.peerInfo.toRemotePeerInfo())
    )
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[0].len == 6
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 2

    # Relay admits 1 peer above a limit of 8
    await node.connectAllTo(@[peers[8]])
    checkUntilTimeout:
      node.inRelayPeers() == 7

    await node.peerManager.connectToRelayPeers()

    checkUntilTimeout:
      node.inRelayPeers() == 6
    check node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 2

    await allFutures((@[node] & peers).mapIt(it.stop()))

  asyncTest "a full node gets a relay link to a peer that it dials with connectToNodes":
    # maxConnections 16 gives a relay peer limit of 8: 6 inbound and 2 outbound
    let node = (await newRelayNodes(1, maxConnections = 16))[0]
    let peers = await newRelayNodes(9)

    await node.connectAllTo(peers[0 ..< 6])
    await node.peerManager.connectToNodes(
      peers[6 ..< 8].mapIt(it.peerInfo.toRemotePeerInfo())
    )
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[0].len == 6
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 2

    # A static peer is dialled in this way, whatever the relay peer limit says
    await node.peerManager.connectToNodes(@[peers[8].peerInfo.toRemotePeerInfo()])

    # The headroom of 1 admits the stream of the ninth peer, so the link has both streams
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 3
      not node.wakuRelay.canAcceptIncoming(PeerId.random(crypto.newRng()).get())

    await allFutures((@[node] & peers).mapIt(it.stop()))

  asyncTest "a sharded node at its relay peer limit dials a relay peer into the slot that pruning frees":
    let node = (await newRelayNodes(1, maxConnections = 16, sharded = true))[0]
    let peers = await newRelayNodes(9, sharded = true)
    node.peerManager.evictionGrace = ZeroDuration

    # Sharded peer management covers the shards that relay is subscribed to
    proc noHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      discard

    node.wakuRelay.subscribe("/waku/2/rs/0/0", noHandler)

    await node.connectAllTo(peers[0 ..< 8])
    let peerStore = node.peerManager.switch.peerStore
    checkUntilTimeout:
      node.inRelayPeers() == 8
      peers[0 ..< 8].allIt(peerStore.hasShard(it.peerInfo.peerId, 0, 0))
    let dialable = peers[8].peerInfo.toRemotePeerInfo()
    dialable.enr = Opt.some(peers[8].enr)
    node.peerManager.addPeer(dialable)

    await node.peerManager.manageRelayPeers()

    checkUntilTimeout:
      node.inRelayPeers() == 6
      node.peerManager.connectedPeers(WakuRelayCodec)[1] == @[peers[8].peerInfo.peerId]

    await allFutures((@[node] & peers).mapIt(it.stop()))

  asyncTest "sharded peer management counts multi-shard inbound peers once":
    # maxConnections 16 gives an inbound relay target of 6.
    let shards = @[0'u16, 1'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 16, sharded = true, shards = shards))[0]
    let peers = await newRelayNodes(7, sharded = true, shards = shards)
    defer:
      await allFutures((@[node] & peers).mapIt(it.stop()))

    node.peerManager.evictionGrace = ZeroDuration
    node.subscribeShards(shards)

    # Six inbound peers on both shards sit at target 6, so none are pruned.
    await node.connectAllTo(peers[0 ..< 6])
    let peerStore = node.peerManager.switch.peerStore
    checkUntilTimeout:
      node.inRelayPeers() == 6
      peers[0 ..< 6].allIt(
        node.peerManager.connectedSince(it.peerInfo.peerId).isSome() and
          peerStore.hasShard(it.peerInfo.peerId, 0, 0) and
          peerStore.hasShard(it.peerInfo.peerId, 0, 1) and
          not node.peerManager.hasStreamOtherThan(it.peerInfo.peerId, WakuRelayCodec)
      )

    await node.peerManager.manageRelayPeers()
    await sleepAsync(chronos.milliseconds(300))
    check:
      node.inRelayPeers() == 6
      peers[0 ..< 6].allIt(node.switch.isConnected(it.peerInfo.peerId))

    # A seventh multi-shard peer puts inbound 1 over target, so only 1 peer is pruned.
    await node.connectAllTo(@[peers[6]])
    checkUntilTimeout:
      node.inRelayPeers() == 7
      node.peerManager.connectedSince(peers[6].peerInfo.peerId).isSome()
      peerStore.hasShard(peers[6].peerInfo.peerId, 0, 0)
      peerStore.hasShard(peers[6].peerInfo.peerId, 0, 1)
      not node.peerManager.hasStreamOtherThan(peers[6].peerInfo.peerId, WakuRelayCodec)

    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.inRelayPeers() == 6
    check peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 6

  asyncTest "sharded peer management still prunes excess inbound peers with no shards":
    # maxConnections 16 gives an inbound relay target of 6.
    let node = (await newRelayNodes(1, maxConnections = 16, sharded = true))[0]
    let peers = await newRelayNodes(7, sharded = true)
    defer:
      await allFutures((@[node] & peers).mapIt(it.stop()))

    node.peerManager.evictionGrace = ZeroDuration
    node.peerManager.setShardGetter(
      proc(): seq[uint16] {.closure, gcsafe, raises: [].} =
        @[]
    )

    await node.connectAllTo(peers)
    let peerStore = node.peerManager.switch.peerStore
    checkUntilTimeout:
      node.inRelayPeers() == 7
      # Wait for remote metadata exchange to settle before pruning.
      peers.allIt(
        node.peerManager.connectedSince(it.peerInfo.peerId).isSome() and
          peerStore.hasShard(it.peerInfo.peerId, 0, 0) and
          not node.peerManager.hasStreamOtherThan(it.peerInfo.peerId, WakuRelayCodec)
      )

    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.inRelayPeers() == 6
    check peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 6

    # Missing metadata must still allow global inbound pruning without dialing.
    let evicted = peers.filterIt(not node.switch.isConnected(it.peerInfo.peerId))
    check evicted.len == 1
    checkUntilTimeout:
      evicted.allIt(not it.switch.isConnected(node.peerInfo.peerId))
    node.peerManager.setShardGetter(
      proc(): seq[uint16] {.closure, gcsafe, raises: [].} =
        @[0'u16]
    )
    node.peerManager.wakuMetadata = nil
    await node.connectAllTo(evicted)
    checkUntilTimeout:
      node.inRelayPeers() == 7
      evicted.allIt(
        node.peerManager.connectedSince(it.peerInfo.peerId).isSome() and
          not node.peerManager.hasStreamOtherThan(it.peerInfo.peerId, WakuRelayCodec)
      )

    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.inRelayPeers() == 6
    check peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 6

  asyncTest "sharded peer management fills outbound target across multi-shard peers":
    # maxConnections 24 gives an outbound relay target of 4, below 5 shards.
    let shards = @[0'u16, 1'u16, 2'u16, 3'u16, 4'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 24, sharded = true, shards = shards))[0]
    let peers = await newRelayNodes(5, sharded = true, shards = shards)
    defer:
      await allFutures((@[node] & peers).mapIt(it.stop()))

    node.subscribeShards(shards)
    for peer in peers:
      let dialable = peer.peerInfo.toRemotePeerInfo()
      dialable.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(dialable)

    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 4
    check peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 4

    # A second pass at target must not dial the remaining fifth peer.
    await node.peerManager.manageRelayPeers()
    check:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 4
      peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 4

  asyncTest "sharded peer management balances outbound dials across shards":
    # maxConnections 24 gives an outbound relay target of 4 across 2 shards.
    let shards = @[0'u16, 1'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 24, sharded = true, shards = shards))[0]
    let bothPeers = await newRelayNodes(2, sharded = true, shards = shards)
    let shard0Peers = await newRelayNodes(2, sharded = true, shards = @[0'u16])
    let shard1Peers = await newRelayNodes(2, sharded = true, shards = @[1'u16])
    let allPeers = bothPeers & shard0Peers & shard1Peers
    defer:
      await allFutures((@[node] & allPeers).mapIt(it.stop()))

    node.subscribeShards(shards)

    # Two connected multi-shard outbound peers already fill a 4 div 2 per-shard slice.
    await node.peerManager.connectToNodes(
      bothPeers.mapIt(it.peerInfo.toRemotePeerInfo())
    )
    let peerStore = node.peerManager.switch.peerStore
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 2
      bothPeers.allIt(
        peerStore.hasShard(it.peerInfo.peerId, 0, 0) and
          peerStore.hasShard(it.peerInfo.peerId, 0, 1)
      )

    for peer in shard0Peers & shard1Peers:
      let dialable = peer.peerInfo.toRemotePeerInfo()
      dialable.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(dialable)

    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 4
    let outPeers = node.peerManager.connectedPeers(WakuRelayCodec)[1]
    check:
      shard0Peers.countIt(it.peerInfo.peerId in outPeers) == 1
      shard1Peers.countIt(it.peerInfo.peerId in outPeers) == 1

  asyncTest "sharded peer management credits multi-shard picks on every shard":
    # maxConnections 36 gives an outbound relay target of 6 across 3 shards.
    let shards = @[0'u16, 1'u16, 2'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 36, sharded = true, shards = shards))[0]
    let connected12 = await newRelayNodes(2, sharded = true, shards = @[1'u16, 2'u16])
    let connected2 = await newRelayNodes(1, sharded = true, shards = @[2'u16])
    let cand01 = await newRelayNodes(2, sharded = true, shards = @[0'u16, 1'u16])
    let cand1 = (await newRelayNodes(1, sharded = true, shards = @[1'u16]))[0]
    let cand2 = (await newRelayNodes(1, sharded = true, shards = @[2'u16]))[0]
    let allPeers = connected12 & connected2 & cand01 & @[cand1, cand2]
    defer:
      await allFutures((@[node] & allPeers).mapIt(it.stop()))

    node.subscribeShards(shards)

    # Initial shard counts are [0, 2, 3] with 3 outbound slots left to fill.
    let initial = connected12 & connected2
    await node.peerManager.connectToNodes(initial.mapIt(it.peerInfo.toRemotePeerInfo()))
    let peerStore = node.peerManager.switch.peerStore
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 3
      connected12.allIt(
        peerStore.hasShard(it.peerInfo.peerId, 0, 1) and
          peerStore.hasShard(it.peerInfo.peerId, 0, 2)
      )
      peerStore.hasShard(connected2[0].peerInfo.peerId, 0, 2)

    for peer in cand01 & @[cand1, cand2]:
      let dialable = peer.peerInfo.toRemotePeerInfo()
      dialable.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(dialable)

    # Picking both cand01 peers lifts counts to [2, 4, 3], so the third pick is cand2.
    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 6
    let outPeers = node.peerManager.connectedPeers(WakuRelayCodec)[1]
    check:
      cand01.allIt(it.peerInfo.peerId in outPeers)
      cand2.peerInfo.peerId in outPeers
      cand1.peerInfo.peerId notin outPeers

  asyncTest "sharded peer management reserves fair share for undiscovered shards":
    # maxConnections 24 gives an outbound target of 4, so share is 2 per shard.
    let shards = @[0'u16, 1'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 24, sharded = true, shards = shards))[0]
    let shard0Peers = await newRelayNodes(3, sharded = true, shards = @[0'u16])
    let shard1Peers = await newRelayNodes(2, sharded = true, shards = @[1'u16])
    defer:
      await allFutures((@[node] & shard0Peers & shard1Peers).mapIt(it.stop()))

    node.subscribeShards(shards)
    for peer in shard0Peers:
      let dialable = peer.peerInfo.toRemotePeerInfo()
      dialable.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(dialable)

    # Shard 1 has no candidates yet, so shard 0 stops at 2 and reserves 2 slots.
    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 2
    check shard0Peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 2

    # Once shard 1 peers arrive, they claim the 2 reserved slots.
    for peer in shard1Peers:
      let dialable = peer.peerInfo.toRemotePeerInfo()
      dialable.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(dialable)

    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 4
    let outPeers = node.peerManager.connectedPeers(WakuRelayCodec)[1]
    check:
      shard0Peers.countIt(it.peerInfo.peerId in outPeers) == 2
      shard1Peers.countIt(it.peerInfo.peerId in outPeers) == 2

  asyncTest "sharded peer management dials a newly subscribed shard at outbound target":
    # maxConnections 24 gives maxRelayPeers 12 and outbound target 4.
    let node = (
      await newRelayNodes(1, maxConnections = 24, sharded = true, shards = @[0'u16])
    )[0]
    let initialShard0 = await newRelayNodes(4, sharded = true, shards = @[0'u16])
    let extraShard0 = await newRelayNodes(2, sharded = true, shards = @[0'u16])
    let shard1Peers = await newRelayNodes(3, sharded = true, shards = @[1'u16])
    let allPeers = initialShard0 & extraShard0 & shard1Peers
    defer:
      await allFutures((@[node] & allPeers).mapIt(it.stop()))

    node.subscribeShards(@[0'u16])
    await node.peerManager.connectToNodes(
      initialShard0.mapIt(it.peerInfo.toRemotePeerInfo())
    )
    let peerStore = node.peerManager.switch.peerStore
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 4
      initialShard0.allIt(peerStore.hasShard(it.peerInfo.peerId, 0, 0))

    # Subscribing shard 1 at target still dials shard 1 up to its share (4 div 2 = 2).
    node.subscribeShards(@[0'u16, 1'u16])
    for peer in extraShard0 & shard1Peers:
      let dialable = peer.peerInfo.toRemotePeerInfo()
      dialable.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(dialable)

    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 6
    let outPeers = node.peerManager.connectedPeers(WakuRelayCodec)[1]
    check:
      shard1Peers.countIt(it.peerInfo.peerId in outPeers) == 2
      extraShard0.countIt(it.peerInfo.peerId in outPeers) == 0

    # Once shard 1 reaches its share, a second pass dials no further peers.
    await node.peerManager.manageRelayPeers()
    check node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 6

  asyncTest "sharded peer management respects free slots and filters bad candidates":
    # maxConnections 16 gives a relay limit of 8: 6 inbound and 2 outbound.
    # Three shards give shardShare = 0 so shard 1 can fill when shard 0 is empty.
    let shards = @[0'u16, 1'u16, 2'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 16, sharded = true, shards = shards))[0]
    let inboundPeers = await newRelayNodes(7, sharded = true, shards = @[0'u16])
    let initialOut = (await newRelayNodes(1, sharded = true, shards = @[1'u16]))[0]
    let noAddrCand = (await newRelayNodes(1, sharded = true, shards = @[0'u16]))[0]
    let healthyCand = (await newRelayNodes(1, sharded = true, shards = @[1'u16]))[0]
    let nonRelayCand = newTestWakuNode(
      generateSecp256k1Key(),
      subscribeShards = @[0'u16],
      wakuFlags = Opt.some(CapabilitiesBitfield.init(@[Store])),
    )
    let otherClusterCand = newTestWakuNode(
      generateSecp256k1Key(),
      clusterId = 1'u16,
      subscribeShards = @[0'u16],
      wakuFlags = Opt.some(CapabilitiesBitfield.init(@[Relay])),
    )
    await allFutures(@[nonRelayCand.start(), otherClusterCand.start()])
    nonRelayCand.peerManager.stop()
    otherClusterCand.peerManager.stop()
    let allPeers =
      inboundPeers &
      @[initialOut, noAddrCand, healthyCand, nonRelayCand, otherClusterCand]
    defer:
      await allFutures((@[node] & allPeers).mapIt(it.stop()))

    node.subscribeShards(shards)
    let peerStore = node.peerManager.switch.peerStore

    # Start with 1 outbound peer on shard 1 so counts are [0, 1, 0].
    await node.peerManager.connectToNodes(@[initialOut.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 1
      peerStore.hasShard(initialOut.peerInfo.peerId, 0, 1)

    let noAddrInfo = noAddrCand.peerInfo.toRemotePeerInfo()
    noAddrInfo.enr = Opt.some(noAddrCand.enr)
    node.peerManager.addPeer(noAddrInfo)
    check peerStore[AddressBook].del(noAddrCand.peerInfo.peerId)

    for badPeer in @[nonRelayCand, otherClusterCand]:
      let badInfo = badPeer.peerInfo.toRemotePeerInfo()
      badInfo.enr = Opt.some(badPeer.enr)
      node.peerManager.addPeer(badInfo)
      check peerStore.hasDialableAddress(badPeer.peerInfo.peerId)

    let healthyInfo = healthyCand.peerInfo.toRemotePeerInfo()
    healthyInfo.enr = Opt.some(healthyCand.enr)
    node.peerManager.addPeer(healthyInfo)

    for peer in inboundPeers:
      let info = peer.peerInfo.toRemotePeerInfo()
      info.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(info)

    node.peerManager.evictionGrace = ZeroDuration
    await node.connectAllTo(inboundPeers)
    checkUntilTimeout:
      node.inRelayPeers() == 7
      inboundPeers.allIt(
        node.peerManager.connectedSince(it.peerInfo.peerId).isSome() and
          peerStore.hasShard(it.peerInfo.peerId, 0, 0) and
          not node.peerManager.hasStreamOtherThan(it.peerInfo.peerId, WakuRelayCodec)
      )

    # Shard 0 has count 0, so only skipping bad shard-0 peers lets healthyCand dial.
    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.inRelayPeers() == 6
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 2
      healthyCand.peerInfo.peerId in node.peerManager.connectedPeers(WakuRelayCodec)[1]
    check:
      not node.switch.isConnected(nonRelayCand.peerInfo.peerId)
      not node.switch.isConnected(otherClusterCand.peerInfo.peerId)
      peerStore[NumberFailedConnBook][noAddrCand.peerInfo.peerId] == 0
      peerStore[NumberFailedConnBook][nonRelayCand.peerInfo.peerId] == 0
      peerStore[NumberFailedConnBook][otherClusterCand.peerInfo.peerId] == 0
      inboundPeers.allIt(peerStore[NumberFailedConnBook][it.peerInfo.peerId] == 0)

    # With 7 un-evictable inbound peers and 0 outbound, freeRelaySlots is 1.
    await node.peerManager.disconnectNode(initialOut.peerInfo.peerId)
    await node.peerManager.disconnectNode(healthyCand.peerInfo.peerId)
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 0
      not initialOut.switch.isConnected(node.peerInfo.peerId)
      not healthyCand.switch.isConnected(node.peerInfo.peerId)
    let evicted = inboundPeers.filterIt(not node.switch.isConnected(it.peerInfo.peerId))
    check evicted.len == 1
    checkUntilTimeout:
      evicted.allIt(not it.switch.isConnected(node.peerInfo.peerId))

    node.peerManager.evictionGrace = chronos.hours(1)
    await node.connectAllTo(evicted)
    checkUntilTimeout:
      node.inRelayPeers() == 7

    let dialableInfo = noAddrCand.peerInfo.toRemotePeerInfo()
    dialableInfo.enr = Opt.some(noAddrCand.enr)
    node.peerManager.addPeer(dialableInfo)
    check peerStore.hasDialableAddress(noAddrCand.peerInfo.peerId)

    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 1
    check @[initialOut, noAddrCand, healthyCand].countIt(
      node.switch.isConnected(it.peerInfo.peerId)
    ) == 1

  asyncTest "sharded peer management dials relay peers without an ENR":
    # maxConnections 16 gives an outbound target of 2.
    let shards = @[0'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 16, sharded = true, shards = shards))[0]
    let peers = await newRelayNodes(4, sharded = true, shards = shards)
    let (storeOnly, otherShard, kadPeer, enrPeer) =
      (peers[0], peers[1], peers[2], peers[3])
    defer:
      await allFutures((@[node] & peers).mapIt(it.stop()))

    node.subscribeShards(shards)

    proc addDiscovered(
        peer: WakuNode, codec: string, shard: uint16, record = Opt.none(enr.Record)
    ) =
      node.peerManager.addPeer(
        RemotePeerInfo.init(
          peer.peerInfo.peerId,
          addrs = peer.peerInfo.addrs,
          enr = record,
          protocols = @[codec],
          advertisedShards = @[shard],
        ),
        PeerOrigin.Kademlia,
      )

    # Neither a peer that does not relay nor one of another shard is dialed.
    storeOnly.addDiscovered(WakuStoreCodec, 0)
    otherShard.addDiscovered(WakuRelayCodec, 1)
    await node.peerManager.manageRelayPeers()
    check node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 0

    # The peer with an ENR is one candidate, so it leaves a slot for the other one.
    kadPeer.addDiscovered(WakuRelayCodec, 0)
    enrPeer.addDiscovered(WakuRelayCodec, 0, Opt.some(enrPeer.enr))
    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 2
    check:
      node.switch.isConnected(kadPeer.peerInfo.peerId)
      node.switch.isConnected(enrPeer.peerInfo.peerId)
      not node.switch.isConnected(storeOnly.peerInfo.peerId)
      not node.switch.isConnected(otherShard.peerInfo.peerId)

  asyncTest "sharded peer management stops follow-up dial batches when offline":
    # maxConnections 72 gives an outbound target of 12, exceeding MaxParallelDials.
    let shards = @[0'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 72, sharded = true, shards = shards))[0]
    let peers = await newRelayNodes(12, sharded = true, shards = shards)
    let setOnline = node.peerManager.getOnlineStateObserver()
    proc goOffline(
        peerId: PeerId, event: PeerEvent
    ) {.async: (raises: [CancelledError]).} =
      setOnline(false)

    let handler: PeerEventHandler = goOffline
    node.switch.addPeerEventHandler(handler, PeerEventKind.Joined)
    defer:
      node.switch.removePeerEventHandler(handler, PeerEventKind.Joined)
      await allFutures((@[node] & peers).mapIt(it.stop()))

    node.subscribeShards(shards)
    for peer in peers:
      let dialable = peer.peerInfo.toRemotePeerInfo()
      dialable.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(dialable)

    # First batch dials 10 peers and flips offline, so the second batch of 2 stops.
    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 10
    check peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 10

    # Returning online lets the next pass dial the remaining 2 peers.
    node.switch.removePeerEventHandler(handler, PeerEventKind.Joined)
    setOnline(true)
    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 12
    check peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 12

  asyncTest "sharded peer management caps follow-up dial batches by live relay headroom":
    # maxConnections 78 gives target 13 (1 initial + 10 batch 1 + 2 batch 2).
    let shards = @[0'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 78, sharded = true, shards = shards))[0]
    let initialOut = (await newRelayNodes(1, sharded = true, shards = shards))[0]
    let peers = await newRelayNodes(12, sharded = true, shards = shards)
    let allPeers = @[initialOut] & peers
    proc shrinkCap(
        peerId: PeerId, event: PeerEvent
    ) {.async: (raises: [CancelledError]).} =
      node.peerManager.maxRelayPeers = 1

    let handler: PeerEventHandler = shrinkCap
    defer:
      node.switch.removePeerEventHandler(handler, PeerEventKind.Joined)
      await allFutures((@[node] & allPeers).mapIt(it.stop()))

    node.subscribeShards(shards)
    await node.peerManager.connectToNodes(@[initialOut.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 1

    node.switch.addPeerEventHandler(handler, PeerEventKind.Joined)
    for peer in peers:
      let dialable = peer.peerInfo.toRemotePeerInfo()
      dialable.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(dialable)

    # Shrinking maxRelayPeers to 1 during batch 1 leaves 0 headroom for batch 2.
    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 11
    check peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 10

  asyncTest "sharded peer management skips backed-off peers in follow-up dial batches":
    # maxConnections 72 gives an outbound target of 12 across 2 dial batches (10 + 2).
    let shards = @[0'u16]
    let node =
      (await newRelayNodes(1, maxConnections = 72, sharded = true, shards = shards))[0]
    let peers = await newRelayNodes(12, sharded = true, shards = shards)
    let peerStore = node.peerManager.switch.peerStore
    var
      joinedCount = 0
      backedOff = Opt.none(PeerId)
    proc markBackoff(
        peerId: PeerId, event: PeerEvent
    ) {.async: (raises: [CancelledError]).} =
      joinedCount.inc()
      if joinedCount == 10:
        for peer in peers:
          let pid = peer.peerInfo.peerId
          if not node.switch.isConnected(pid):
            peerStore[NumberFailedConnBook][pid] = 1
            peerStore[LastFailedConnBook][pid] = Moment.init(getTime().toUnix, Second)
            backedOff = Opt.some(pid)
            break

    let handler: PeerEventHandler = markBackoff
    node.switch.addPeerEventHandler(handler, PeerEventKind.Joined)
    defer:
      node.switch.removePeerEventHandler(handler, PeerEventKind.Joined)
      await allFutures((@[node] & peers).mapIt(it.stop()))

    node.subscribeShards(shards)
    for peer in peers:
      let dialable = peer.peerInfo.toRemotePeerInfo()
      dialable.enr = Opt.some(peer.enr)
      node.peerManager.addPeer(dialable)

    # Batch 2 skips the backed-off candidate and dials only the other remaining peer.
    await node.peerManager.manageRelayPeers()
    checkUntilTimeout:
      node.peerManager.connectedPeers(WakuRelayCodec)[1].len == 11
    require backedOff.isSome()
    check:
      peers.countIt(node.switch.isConnected(it.peerInfo.peerId)) == 11
      not node.switch.isConnected(backedOff.get())
      peerStore[NumberFailedConnBook][backedOff.get()] == 1

  asyncTest "pruneIdleConns() closes a relay peer with no stream and keeps one with a service stream":
    let node = (await newRelayNodes(1))[0]
    await node.mountFilter()
    let peer = (await newRelayNodes(1))[0]
    node.peerManager.idleConnTimeout = ZeroDuration

    await node.connectAllTo(@[peer])
    let idle = await node.newRelayLessPeer()
    let busy = await node.newRelayLessPeer()
    let stream = await busy.dial(
      node.peerInfo.peerId, node.peerInfo.addrs, WakuFilterSubscribeCodec
    )
    checkUntilTimeout:
      node.inRelayPeers() == 1
      node.peerManager.hasStreamOtherThan(busy.peerInfo.peerId, WakuRelayCodec)
      @[idle.peerInfo.peerId, busy.peerInfo.peerId].allIt(
        node.peerManager.connectedSince(it).isSome()
      )

    await node.peerManager.pruneIdleConns(WakuRelayCodec)

    checkUntilTimeout:
      not node.switch.isConnected(idle.peerInfo.peerId)
    check:
      node.switch.isConnected(busy.peerInfo.peerId)
      node.switch.isConnected(peer.peerInfo.peerId)

    await stream.close()
    await allFutures(idle.stop(), busy.stop(), node.stop(), peer.stop())

  asyncTest "colocation skips peers with active store request without wiping peerStore":
    let node = (await newRelayNodes(1))[0]
    node.peerManager.colocationLimit = 1
    let peerA = (await newRelayNodes(1))[0]
    let peerB = (await newRelayNodes(1))[0]
    defer:
      await allFutures(peerA.stop(), peerB.stop(), node.stop())

    await peerA.connectToNodes(@[node.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      node.switch.isConnected(peerA.peerInfo.peerId)
      node.peerManager.switch.peerStore.peerExists(peerA.peerInfo.peerId)

    node.peerManager.activeStoreRequests[peerA.peerInfo.peerId] = 1
    await peerB.connectToNodes(@[node.peerInfo.toRemotePeerInfo()])
    checkUntilTimeout:
      not node.switch.isConnected(peerB.peerInfo.peerId)
    check:
      node.switch.isConnected(peerA.peerInfo.peerId)
      node.switch.peerStore.peerExists(peerA.peerInfo.peerId)
    node.peerManager.activeStoreRequests.del(peerA.peerInfo.peerId)
