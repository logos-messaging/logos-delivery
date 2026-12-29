{.used.}

import
  std/[importutils, sequtils, sets, strutils, tables, times],
  chronos,
  metrics,
  testutils/unittests,
  results,
  libp2p/[
    address_manager,
    multiaddress,
    multistream,
    muxers/muxer,
    peerid,
    peerinfo,
    peerstore,
    stream/bufferstream,
    switch,
  ],
  libp2p/protocols/protocol,
  libp2p/protocols/connectivity/relay/
    [client, messages, relay, relay_metrics, utils as relay_utils],
  libp2p/protocols/connectivity/autonat/types as autonat_types,
  libp2p_mix/[exit_layer, serialization]
import
  logos_delivery/conf/kernel_conf,
  logos_delivery/waku/[
    waku,
    waku_core/message/default_values,
    waku_relay/protocol,
    net/relay_route,
    node/circuit_relay_client,
    node/peer_manager,
    node/prefixed_stream,
  ],
  ../testlib/[circuit_relay, futures, log_counter, stub_relay, testasync, wakucore]
import logos_delivery/waku/node/circuit_relay_hop {.all.}

privateAccess(Waku)
privateAccess(CircuitRelayHopService)
privateAccess(PeerInfo)
privateAccess(PeerManager)

const
  LanAddress = "/ip4/192.168.77.7/tcp/4001"
  PublicAddress = "/ip4/93.184.216.34/tcp/4001"

proc openHopStreams(waku: Waku): int =
  ## The hop streams that this node serves now.
  var count = 0
  for muxers in waku.node.switch.connManager.getConnections().values():
    for muxer in muxers:
      count.inc(muxer.getStreams().countIt(it.protocol == relay_utils.RelayV2HopCodec))
  return count

proc activeReservations(): float64 =
  {.cast(gcsafe).}:
    return libp2p_relay_reservations_active.value()

proc reservationLimitRejections(): float64 =
  {.cast(gcsafe).}:
    try:
      return libp2p_relay_reservation_attempts.value(["limit"])
    except KeyError:
      return 0.0

proc circuitLimitRejections(): float64 =
  {.cast(gcsafe).}:
    try:
      return libp2p_relay_connections.value(["limit"])
    except KeyError:
      return 0.0

proc newHopService(
    maxCircuits: int, maxCircuitsPerPeer: int, hasExternalAddress: bool
): CircuitRelayHopService =
  let conf = CircuitRelayHopConf(
    maxCircuits: maxCircuits, maxCircuitsPerPeer: Opt.some(maxCircuitsPerPeer)
  )
  return CircuitRelayHopService.new(conf, hasExternalAddress)

proc newPruningRelay(): (Switch, CircuitRelayHopService, PeerManager) =
  ## A hop server whose peer manager evicts each peer that has no protection.
  let relay = newRelayStubSwitch()
  let hopService = newHopService(
    DefaultCircuitRelayMaxCircuits,
    DefaultCircuitRelayMaxCircuitsPerPeer,
    hasExternalAddress = false,
  )
  relay.services.add(Service(hopService))
  let pm = PeerManager.new(relay)
  pm.isCircuitRelayReservationHolder = proc(
      peerId: PeerId
  ): bool {.gcsafe, raises: [].} =
    return hopService.hasActiveReservation(peerId)
  pm.inRelayPeersTarget = 0
  pm.outRelayPeersTarget = 0
  pm.evictionGrace = ZeroDuration
  pm.idleConnTimeout = ZeroDuration
  return (relay, hopService, pm)

proc announce(node: Switch, addrs: seq[string]) {.async.} =
  node.peerInfo.announcedAddrs = addrs.mapIt(address(it))
  await node.peerInfo.update()

proc startLanNode(): Future[(Switch, CircuitRelayHopService)] {.async.} =
  ## A node that announces only an address of its local network.
  let node = newTestSwitch(address = Opt.some(address("/ip4/0.0.0.0/tcp/0")))
  let hopService = newHopService(1, 1, hasExternalAddress = false)
  node.services.add(Service(hopService))
  await node.start()
  await node.announce(@[LanAddress])
  return (node, hopService)

proc serveHop(hopService: CircuitRelayHopService) {.async.} =
  hopService.onReachabilityChanged(NetworkReachability.Reachable)
  checkUntilTimeout:
    hopService.hopMounted

proc reserveOn(client, relay: Switch) {.async.} =
  let relayClient = CircuitRelayClient.new()
  relayClient.setup(client)
  let reserved = await relayClient.tryReserve(relay.peerInfo.peerId)
  check reserved.isOk()

proc askForReservation(
    client, relay: Waku, protos: seq[string]
): Future[HopMessage] {.async.} =
  ## The answer of `relay` to a reservation request over one of `protos`.
  let stream = await client.node.switch.dial(relay.peerId(), @[], protos)
  defer:
    await stream.close()
  await stream.writeLp(encode(HopMessage(msgType: Opt.some(HopMessageType.Reserve))))
  return HopMessage.decode(await stream.readLp(4096)).get()

proc nestedAddress(relay: Waku, text: string): MultiAddress =
  ## An address of `relay` that goes over a second relay.
  return address($newPeerId().routeOver(text) & "/p2p/" & $relay.peerId())

procSuite "Circuit Relay v2 Hop Server":
  asyncTest "a node with an external address serves hop although AutoNAT cannot reach it":
    let relayWaku = await newLoopbackWaku(
      externalAddress = true,
      setOptions = proc(conf: var KernelConf) =
        conf.nodeConf.transport.circuitRelayHop = CircuitRelayHopConf(
          reservationTtlSec: 1800,
          limitDurationSec: 600,
          limitDataBytes: 2097152,
          maxCircuits: 64,
          maxCircuitsPerPeer: Opt.some(8),
        ),
    )
    let clientWaku = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relayWaku, clientWaku])
    defer:
      await stopNodes(@[clientWaku, relayWaku])

    relayWaku.circuitRelayHop.onReachabilityChanged(NetworkReachability.NotReachable)
    check:
      relayWaku.circuitRelayHop.hopMounted
      relay_utils.RelayV2HopCodec in relayWaku.protocols()

    await clientWaku.connect(relayWaku)
    let rsvp = await clientWaku.findRelayClient().reserve(relayWaku.peerId())
    let hopRelay = relayWaku.circuitRelayHop.hopRelay
    check:
      relayWaku.node.peerManager.isCircuitRelayReservationHolder(clientWaku.peerId())
      rsvp.addrs.len > 0
      rsvp.limitDuration == 600'u32
      rsvp.limitData == 2097152'u64
      hopRelay.maxCircuit == 64
      hopRelay.maxCircuitPerPeer == 8
      hopRelay.reservationTTL == initDuration(seconds = 1800)

  asyncTest "a node without an external address serves hop while AutoNAT can reach it":
    let relayWaku = await newLoopbackWaku()
    let peerWaku = await newLoopbackWaku(hop = false)
    await startNodes(@[relayWaku, peerWaku])
    defer:
      await stopNodes(@[peerWaku, relayWaku])

    await peerWaku.connect(relayWaku)
    check:
      not relayWaku.circuitRelayHop.hopMounted
      relay_utils.RelayV2HopCodec notin relayWaku.protocols()

    # Identify push tells the connected peer about each change.
    let peerView = peerWaku.node.switch.peerStore[ProtoBook]
    await relayWaku.notifyReachability(NetworkReachability.Reachable)
    checkUntilTimeout:
      relayWaku.circuitRelayHop.hopMounted
      relay_utils.RelayV2HopCodec in peerView[relayWaku.peerId()]

    await relayWaku.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      not relayWaku.circuitRelayHop.hopMounted
      relay_utils.RelayV2HopCodec notin peerView[relayWaku.peerId()]

  asyncTest "a restart forgets the reachability and adds no second hop handler":
    let waku = await newLoopbackWaku()
    let peerInfo = waku.node.switch.peerInfo
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    waku.circuitRelayHop.onReachabilityChanged(NetworkReachability.Reachable)
    checkUntilTimeout:
      waku.circuitRelayHop.hopMounted
    let handlerCount = waku.node.switch.ms.handlers.len
    let observerCount = peerInfo.observers.len

    await stopNodes(@[waku])
    await startNodes(@[waku])

    check:
      not waku.circuitRelayHop.hopMounted
      waku.node.switch.ms.handlers.len == handlerCount
      peerInfo.observers.len == observerCount

  asyncTest "a reachable node serves hop only while it announces a public address":
    const Name = "/dns4/relay.example.org/tcp/4001"
    let (relay, hopService) = await startLanNode()
    defer:
      await relay.stop()
    let notices = countLogs("Circuit-relay hop server stays off")
    defer:
      notices.stop()
    hopService.hopOffReportDelay = ZeroDuration
    hopService.onReachabilityChanged(NetworkReachability.Reachable)
    checkUntilTimeout:
      notices.count == 1
    check not hopService.hopMounted

    for text in [PublicAddress, Name]:
      await relay.announce(@[LanAddress, text])
      checkUntilTimeout:
        hopService.hopMounted
        relay_utils.RelayV2HopCodec in relay.peerInfo.protocols

      # The address of a relay that this node uses is not an address of this node.
      await relay.announce(@[LanAddress, $newPeerId().routeOver(Name)])
      checkUntilTimeout:
        not hopService.hopMounted
        relay_utils.RelayV2HopCodec notin relay.peerInfo.protocols

    # A node without a listen address is not a loopback node.
    relay.peerInfo.listenAddrs = @[]
    await relay.announce(@[LanAddress])
    check not hopService.hopMounted

  asyncTest "hop starts when AutoNAT reports before the public address is announced":
    let relay = newTestSwitch(address = Opt.some(address("/ip4/0.0.0.0/tcp/0")))
    let hopService = newHopService(1, 1, hasExternalAddress = false)
    relay.services.add(Service(hopService))
    await relay.start()
    defer:
      await relay.stop()

    let manager = relay.addressManager
    let confirmed = address(PublicAddress)
    var announcedAtReport: seq[MultiAddress]
    manager.onReachabilityChange = proc(
        reachability: NetworkReachability
    ) {.async: (raises: [CancelledError]).} =
      announcedAtReport = relay.peerInfo.addrs
      hopService.onReachabilityChanged(reachability)
    manager.add(confirmed, AddrSource.Identify)
    manager.update(confirmed, AddrState.Confirmed)
    await relay.peerInfo.update()
    checkUntilTimeout:
      hopService.hopMounted
    check:
      announcedAtReport.len > 0
      confirmed notin announcedAtReport

  asyncTest "a node whose public address comes late logs no notice about hop":
    let (relay, hopService) = await startLanNode()
    defer:
      await relay.stop()
    let notices = countLogs("Circuit-relay hop server stays off")
    defer:
      notices.stop()

    # AutoNAT v1 has a result, but too few peers reported the public address yet.
    hopService.onReachabilityChanged(NetworkReachability.Reachable)
    let firstWait = hopService.hopOffReport
    await relay.peerInfo.update()
    check not firstWait.finished()

    # A new result starts a new wait.
    hopService.onReachabilityChanged(NetworkReachability.NotReachable)
    hopService.onReachabilityChanged(NetworkReachability.Reachable)
    checkUntilTimeout:
      firstWait.finished()
    check not hopService.hopOffReport.finished()

    await relay.announce(@[LanAddress, PublicAddress])
    checkUntilTimeout:
      hopService.hopMounted
    hopService.hopOffReportDelay = ZeroDuration
    await hopService.reportHopOff()
    check notices.count == 0

  asyncTest "a stop ends the wait that comes before the notice":
    let (relay, hopService) = await startLanNode()
    defer:
      await relay.stop()

    hopService.onReachabilityChanged(NetworkReachability.Reachable)
    let wait = hopService.hopOffReport
    check not wait.finished()
    await hopService.stop(relay)

    check:
      wait.finished()
      hopService.hopOffReport.isNil()

  asyncTest "a hop change signs no new ENR":
    let waku = await newLoopbackWaku()
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let seqNum = waku.node.enr.seqNum

    waku.circuitRelayHop.onReachabilityChanged(NetworkReachability.Reachable)
    checkUntilTimeout:
      waku.circuitRelayHop.hopMounted
    waku.circuitRelayHop.onReachabilityChanged(NetworkReachability.NotReachable)
    checkUntilTimeout:
      not waku.circuitRelayHop.hopMounted

    check waku.node.enr.seqNum == seqNum

  asyncTest "a hop change does not crash a suspended Mix exit handler":
    let waku = await newLoopbackWaku()
    let gate = newAsyncEvent()
    let entered = newFuture[void]("entered-exit-handler")
    const TestExitCodec = "/test/mix-exit-suspend/1.0.0"

    let exitProto = LPProtocol(codecs: @[TestExitCodec])
    exitProto.handler = proc(
        stream: Stream, proto: string
    ) {.async: (raises: [CancelledError]).} =
      if not entered.finished():
        entered.complete()
      await gate.wait()
    waku.node.switch.mount(exitProto)
    await startNodes(@[waku])
    defer:
      gate.fire()
      await stopNodes(@[waku])

    let exitLayer = ExitLayer.init(
      switch = waku.node.switch,
      onReplyDialer = proc(
          surb: SURB, message: seq[byte]
      ) {.async: (raises: [CancelledError]).} =
        discard,
      destReadBehaviors = newTable[string, DestReadBehavior](),
    )
    let exitFut = exitLayer.onMessage(TestExitCodec, @[byte(42)], Hop(), @[])
    let handlerEntered = await entered.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    require handlerEntered

    # The exit layer iterates `ms.handlers` while its handler is suspended.
    let handlerCount = waku.node.switch.ms.handlers.len
    waku.circuitRelayHop.onReachabilityChanged(NetworkReachability.Reachable)
    checkUntilTimeout:
      waku.circuitRelayHop.hopMounted
    waku.circuitRelayHop.onReachabilityChanged(NetworkReachability.NotReachable)
    checkUntilTimeout:
      not waku.circuitRelayHop.hopMounted
    check waku.node.switch.ms.handlers.len == handlerCount

    gate.fire()
    await exitFut

  asyncTest "a silent hop stream is reset":
    let relayWaku = await newLoopbackWaku(externalAddress = true)
    relayWaku.circuitRelayHop.hopHandshakeTimeout = chronos.milliseconds(200)
    let clientWaku = await newLoopbackWaku(hop = false)
    await startNodes(@[relayWaku, clientWaku])
    defer:
      await stopNodes(@[clientWaku, relayWaku])

    await clientWaku.connect(relayWaku)
    let stream =
      await clientWaku.node.switch.dial(relayWaku.peerId(), relay_utils.RelayV2HopCodec)
    defer:
      await stream.close()

    expect LPStreamResetError:
      discard await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)

  asyncTest "a peer with all its circuits open can renew its reservation":
    const MaxCircuits = 8
    let relayWaku = await newLoopbackWaku(
      externalAddress = true,
      setOptions = proc(conf: var KernelConf) =
        conf.nodeConf.transport.circuitRelayHop.maxCircuitsPerPeer =
          Opt.some(MaxCircuits),
    )
    # The silent streams of this test must not time out before its last check.
    relayWaku.circuitRelayHop.hopHandshakeTimeout = chronos.minutes(1)
    let clientWaku = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relayWaku, clientWaku])
    await clientWaku.connect(relayWaku)
    var streams: seq[Stream]
    defer:
      await allFutures(streams.mapIt(it.close()))
      await stopNodes(@[clientWaku, relayWaku])

    # A silent hop stream counts against the same limit as the stream of a circuit.
    proc openTo(count: int) {.async.} =
      while streams.len < count:
        let stream = await clientWaku.node.switch.dial(
          relayWaku.peerId(), relay_utils.RelayV2HopCodec
        )
        streams.add(stream)
      checkUntilTimeout:
        relayWaku.openHopStreams() == count

    let client = clientWaku.findRelayClient()
    await openTo(MaxCircuits)
    let renewed = await client.tryReserve(relayWaku.peerId())
    check renewed.isOk()

    await openTo(MaxCircuits + 1)
    let refused = await client.tryReserve(relayWaku.peerId())
    check refused.isErr()

  asyncTest "a peer that leaves right after its request keeps no reservation":
    let relay = newTestSwitch()
    let hopService = newHopService(1, 1, hasExternalAddress = true)
    relay.services.add(Service(hopService))
    let (leaver, other) = (newTestSwitch(), newTestSwitch())
    await allFutures(relay.start(), leaver.start(), other.start())
    defer:
      await allFutures(relay.stop(), leaver.stop(), other.stop())
    let (relayId, leaverId) = (relay.peerInfo.peerId, leaver.peerInfo.peerId)
    for peer in [leaver, other]:
      await peer.connect(relayId, relay.peerInfo.addrs)

    proc servesLeaver(): bool =
      let muxers = relay.connManager.getConnections(leaverId).valueOr(@[])
      return
        muxers.anyIt(it.getStreams().anyIt(it.protocol == relay_utils.RelayV2HopCodec))

    let stream = await leaver.dial(relayId, relay_utils.RelayV2HopCodec)
    checkUntilTimeout:
      servesLeaver()

    # The request and the end of the TCP connection get to the relay together.
    # This closes the connection and leaves the muxer, so the peer sends no GoAway.
    await stream.writeLp(encode(HopMessage(msgType: Opt.some(HopMessageType.Reserve))))
    await leaver.connManager.selectMuxer(relayId).connection.close()
    checkUntilTimeout:
      not relay.isConnected(leaverId)

    check not hopService.hasActiveReservation(leaverId)
    # The relay can hold only one reservation, and it must be free.
    await other.reserveOn(relay)

  asyncTest "a reservation protects its peer again when hop returns":
    let (relay, hopService, _) = newPruningRelay()
    let holder = newRelayStubSwitch()
    await allFutures(relay.start(), holder.start())
    defer:
      await allFutures(relay.stop(), holder.stop())
    let holderId = holder.peerInfo.peerId

    await hopService.serveHop()
    await holder.openRelayStream(relay)
    await holder.reserveOn(relay)
    check hopService.hasActiveReservation(holderId)

    hopService.onReachabilityChanged(NetworkReachability.NotReachable)
    checkUntilTimeout:
      not hopService.hopMounted
    check not hopService.hasActiveReservation(holderId)

    # `Relay` kept the reservation, so the relay serves it again.
    await hopService.serveHop()
    check hopService.hasActiveReservation(holderId)

    await relay.stop()
    check hopService.reservationHolders.len == 0

  asyncTest "a reservation keeps only the addresses of its relay":
    let hostile = await newLoopbackWaku(hop = false)
    let client = await newLoopbackWaku(hop = false, client = true)
    let own = address("/ip4/192.0.2.1/tcp/4001/p2p/" & $hostile.peerId())
    let answer = @[
      address("/ip4/192.0.2.2/tcp/4001/p2p/" & $newPeerId()),
      address("/ip4/192.0.2.3/tcp/4001"),
      hostile.nestedAddress("/ip4/192.0.2.4/tcp/4001"),
      own,
    ]
    hostile.mountFalseRelay(
      proc(): seq[MultiAddress] {.gcsafe, raises: [].} =
        answer
    )
    await startNodes(@[hostile, client])
    defer:
      await stopNodes(@[client, hostile])

    await client.connect(hostile)
    let rsvp = await client.findRelayClient().reserve(hostile.peerId())
    check rsvp.addrs == @[own]

    # A later `RelayClient` can add a codec to its request.
    let filtered = await client.askForReservation(
      hostile, @[relay_utils.RelayV2HopCodec, "/test/hop/3"]
    )
    # A dial of `RelayTransport` is not a reservation, so its answer stays as it is.
    let unchanged = await client.askForReservation(
      hostile, @[relay_utils.RelayV2HopCodec, relay_utils.RelayV1Codec]
    )
    check:
      filtered.reservation.get().addrs == @[own]
      unchanged.reservation.get().addrs == answer

  asyncTest "a reservation without an address of its relay is refused":
    let hostile = await newLoopbackWaku(hop = false)
    let client = await newLoopbackWaku(hop = false, client = true)
    let foreign = @[
      address("/ip4/192.0.2.2/tcp/4001/p2p/" & $newPeerId()),
      address("/ip4/192.0.2.3/tcp/4001"),
    ]
    let nested = @[hostile.nestedAddress("/ip4/192.0.2.4/tcp/4001")]
    var answer: seq[MultiAddress]
    hostile.mountFalseRelay(
      proc(): seq[MultiAddress] {.gcsafe, raises: [].} =
        answer
    )
    await startNodes(@[hostile, client])
    defer:
      await stopNodes(@[client, hostile])

    await client.connect(hostile)
    for addrs in [newSeq[MultiAddress](), foreign, nested]:
      answer = addrs
      let reserved = await client.findRelayClient().tryReserve(hostile.peerId())
      let refusal =
        await client.askForReservation(hostile, @[relay_utils.RelayV2HopCodec])
      check:
        reserved.isErr()
        refusal.status == Opt.some(StatusV2.ReservationRefused)
        refusal.reservation.isNone()

  asyncTest "a relay on a public IP address can give only public addresses":
    let relay = await newLoopbackWaku(hop = false)
    let client = await newLoopbackWaku(hop = false, client = true)
    proc addressesOf(texts: seq[string]): seq[MultiAddress] =
      return texts.mapIt(address(it & "/p2p/" & $relay.peerId()))

    let public = addressesOf(
      @[
        "/ip4/93.184.216.34/tcp/4001", "/ip4/93.184.216.34/udp/4001/quic-v1",
        "/dns4/relay.example.org/tcp/443/wss",
      ]
    )
    let private = addressesOf(
      @[
        "/ip4/127.0.0.1/tcp/4001", "/ip4/192.168.77.7/tcp/4001",
        "/ip4/10.0.0.7/udp/4001/quic-v1", "/ip4/0.0.0.0/tcp/4001", "/ip6/::1/tcp/4001",
      ]
    )
    var answer: seq[MultiAddress]
    relay.mountFalseRelay(
      proc(): seq[MultiAddress] {.gcsafe, raises: [].} =
        answer
    )
    await startNodes(@[relay, client])
    defer:
      await stopNodes(@[client, relay])

    await client.connect(relay)
    let connection =
      client.node.switch.connManager.selectMuxer(relay.peerId()).connection
    let relayClient = client.findRelayClient()
    for remote in ["/ip4/93.184.216.34/tcp/4001", "/ip6/::ffff:93.184.216.34/tcp/4001"]:
      connection.observedAddr = Opt.some(address(remote))
      answer = private & public
      let filtered = await relayClient.reserve(relay.peerId())
      answer = private
      let refused = await relayClient.tryReserve(relay.peerId())
      check:
        filtered.addrs == public
        refused.isErr()

    # A relay in the local network can give its concrete private addresses.
    let concretePrivate = private.filterIt(not ($it).startsWith("/ip4/0.0.0.0/"))
    connection.observedAddr = Opt.some(address("/ip4/192.168.77.7/tcp/4001"))
    let unchanged = await relayClient.reserve(relay.peerId())
    check unchanged.addrs == concretePrivate

  asyncTest "a node asks a relay again after a reservation without an address":
    let relay = await newLoopbackWaku(hop = false)
    let client = await newLoopbackWaku(hop = false, client = true)
    let own = address("/ip4/192.0.2.1/tcp/4001/p2p/" & $relay.peerId())
    var requests = 0
    relay.mountFalseRelay(
      proc(): seq[MultiAddress] {.gcsafe, raises: [].} =
        requests.inc()
        if requests == 1:
          return @[]
        return @[own]
    )
    await startNodes(@[relay, client])
    defer:
      await stopNodes(@[client, relay])

    await client.reserveOn(relay)
    check requests == 2

  asyncTest "a relay can open 32 STOP streams to its client":
    let relay = await newLoopbackWaku(externalAddress = true)
    let client = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relay, client])
    var streams: seq[Stream]
    defer:
      await allFutures(streams.mapIt(it.close()))
      await stopNodes(@[client, relay])
    await client.reserveOn(relay)

    proc openStop(): Future[bool] {.async.} =
      let stream = await relay.node.switch.connManager.getStream(client.peerId())
      streams.add(stream)
      return await MultistreamSelect.select(stream, relay_utils.RelayV2StopCodec)

    proc openStops(): int =
      return client.node.switch.countInboundStops(relay.peerId())

    for _ in 1 .. 32:
      let accepted = await openStop()
      check accepted
    let oneMore = await openStop()
    check:
      not oneMore
      openStops() == 32

    await streams[0].close()
    checkUntilTimeout:
      openStops() == 31

    # The client resets a stream that it refuses, and the relay sees EOF or reset.
    client.findRelayClient().allowInboundStop = nil
    expect LPStreamEOFError:
      discard await openStop()
      discard await streams[^1].readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)
    check openStops() == 31

  test "only a complete answer that grants a reservation is recorded":
    let service = CircuitRelayHopService.new(
      CircuitRelayHopConf(maxCircuits: 1, reservationTtlSec: 90),
      hasExternalAddress = true,
    )
    let (first, second) = (newPeerId(), newPeerId())
    proc answerWith(status: StatusV2): seq[byte] =
      let answer =
        HopMessage(msgType: Opt.some(HopMessageType.Status), status: Opt.some(status))
      return encodePrefixedLp(encode(answer))

    service.newReservationObserver(first)(answerWith(StatusV2.ReservationRefused))
    check service.reservationHolders.len == 0

    let granted = answerWith(StatusV2.Ok)
    let observer = service.newReservationObserver(first)
    observer(granted[0 ..< granted.high])
    check service.reservationHolders.len == 0
    observer(granted[granted.high .. granted.high])
    check toSeq(service.reservationHolders.keys) == @[first]

    # The limit of one reservation applies until the first one expires.
    service.newReservationObserver(second)(granted)
    check toSeq(service.reservationHolders.keys) == @[first]
    service.reservationHolders[first] = Moment.now()
    service.newReservationObserver(second)(granted)
    check toSeq(service.reservationHolders.keys) == @[second]

  asyncTest "idle pruning spares a peer until its connection and its reservation end":
    let (relay, hopService, pm) = newPruningRelay()
    let (holder, other) = (newRelayStubSwitch(), newRelayStubSwitch())
    await allFutures(relay.start(), holder.start(), other.start())
    defer:
      await allFutures(relay.stop(), holder.stop(), other.stop())
    let (holderId, otherId) = (holder.peerInfo.peerId, other.peerInfo.peerId)
    let relayId = relay.peerInfo.peerId

    proc isIdleRelayPeer(peerId: PeerId): bool =
      return
        WakuRelayCodec in relay.peerStore[ProtoBook][peerId] and
        pm.connectedSince(peerId).isSome() and
        not pm.hasStreamOtherThan(peerId, WakuRelayCodec)

    await hopService.serveHop()
    for peer in [holder, other]:
      await peer.connect(relayId, relay.peerInfo.addrs)
    await holder.reserveOn(relay)
    checkUntilTimeout:
      isIdleRelayPeer(holderId)
      isIdleRelayPeer(otherId)

    await pm.pruneIdleConns(WakuRelayCodec)
    checkUntilTimeout:
      not relay.isConnected(otherId)
    check:
      relay.isConnected(holderId)
      hopService.hasActiveReservation(holderId)

    await holder.disconnect(relayId)
    checkUntilTimeout:
      not hopService.hasActiveReservation(holderId)
    await holder.connect(relayId, relay.peerInfo.addrs)
    checkUntilTimeout:
      isIdleRelayPeer(holderId)
    await pm.pruneIdleConns(WakuRelayCodec)
    checkUntilTimeout:
      not relay.isConnected(holderId)

  asyncTest "inbound pruning spares a relay peer with a reservation until hop stops":
    let (relay, hopService, pm) = newPruningRelay()
    let (holder, other) = (newRelayStubSwitch(), newRelayStubSwitch())
    await allFutures(relay.start(), holder.start(), other.start())
    defer:
      await allFutures(relay.stop(), holder.stop(), other.stop())
    let (holderId, otherId) = (holder.peerInfo.peerId, other.peerInfo.peerId)

    await hopService.serveHop()
    for peer in [holder, other]:
      await peer.openRelayStream(relay)
    await holder.reserveOn(relay)
    checkUntilTimeout:
      pm.connectedPeers(WakuRelayCodec)[0].toHashSet() == toHashSet([holderId, otherId])
      pm.connectedSince(holderId).isSome()
      pm.connectedSince(otherId).isSome()
      not pm.hasStreamOtherThan(holderId, WakuRelayCodec)

    await pm.connectToRelayPeers()
    checkUntilTimeout:
      not relay.isConnected(otherId)
    check:
      relay.isConnected(holderId)
      hopService.hasActiveReservation(holderId)

    hopService.onReachabilityChanged(NetworkReachability.NotReachable)
    checkUntilTimeout:
      not hopService.hopMounted
    check not hopService.hasActiveReservation(holderId)
    await pm.connectToRelayPeers()
    checkUntilTimeout:
      not relay.isConnected(holderId)

  asyncTest "the ip colocation limit also applies to a peer that holds a reservation":
    let relayWaku = await newLoopbackWaku(externalAddress = true)
    let holder = await newLoopbackWaku(relay = false, hop = false, client = true)
    let newcomer = await newLoopbackWaku(relay = false, hop = false)
    await startNodes(@[relayWaku, holder, newcomer])
    defer:
      await stopNodes(@[newcomer, holder, relayWaku])

    await holder.connect(relayWaku)
    let reserved = await holder.findRelayClient().tryReserve(relayWaku.peerId())
    check:
      reserved.isOk()
      relayWaku.circuitRelayHop.hasActiveReservation(holder.peerId())

    relayWaku.node.peerManager.colocationLimit = 1
    await newcomer.connect(relayWaku)
    checkUntilTimeout:
      not relayWaku.node.switch.isConnected(holder.peerId())
    check relayWaku.node.switch.isConnected(newcomer.peerId())

  asyncTest "a peer that leaves while hop is off keeps the reservation gauge at zero":
    let relayWaku = await newLoopbackWaku()
    let clientA = await newLoopbackWaku(hop = false, client = true)
    let clientB = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relayWaku, clientA, clientB])
    defer:
      await stopNodes(@[clientB, clientA, relayWaku])

    relayWaku.circuitRelayHop.onReachabilityChanged(NetworkReachability.Reachable)
    checkUntilTimeout:
      relayWaku.circuitRelayHop.hopMounted
    for client in [clientA, clientB]:
      await client.connect(relayWaku)
      let reserved = await client.findRelayClient().tryReserve(relayWaku.peerId())
      check reserved.isOk()
    checkUntilTimeout:
      activeReservations() == 2.0

    relayWaku.circuitRelayHop.onReachabilityChanged(NetworkReachability.NotReachable)
    checkUntilTimeout:
      not relayWaku.circuitRelayHop.hopMounted
    await relayWaku.node.switch.disconnect(clientA.peerId())
    checkUntilTimeout:
      not relayWaku.node.switch.isConnected(clientA.peerId())
    check activeReservations() == 0.0

  asyncTest "edge and disabled core nodes have no hop service":
    let edgeWaku = await newLoopbackWaku(externalAddress = true, relay = false)
    let disabledWaku = await newLoopbackWaku(externalAddress = true, hop = false)
    await startNodes(@[edgeWaku, disabledWaku])
    defer:
      await stopNodes(@[disabledWaku, edgeWaku])

    check:
      edgeWaku.circuitRelayHop.isNil()
      disabledWaku.circuitRelayHop.isNil()
      relay_utils.RelayV2HopCodec notin edgeWaku.protocols()
      relay_utils.RelayV2HopCodec notin disabledWaku.protocols()

suite "Circuit Relay v2 Client":
  asyncTest "a node behind NAT gets a full size message over its reserved relay":
    let relayWaku = await newLoopbackWaku(externalAddress = true)
    let natWaku = await newLoopbackWaku(hop = false, client = true)
    let dialerWaku = await newLoopbackWaku(hop = false)
    natWaku.mountEcho()
    await startNodes(@[relayWaku, natWaku, dialerWaku])
    defer:
      await stopNodes(@[dialerWaku, natWaku, relayWaku])

    await natWaku.reserveOn(relayWaku)
    await dialerWaku.connectThrough(relayWaku, natWaku)
    let message = newSeqWith(DefaultMaxWakuMessageSize.int, byte(7))
    let reply = await dialerWaku.sendEcho(natWaku, message)
    check reply == message

    # A reachable node drops its reservations, so no relay can open a STOP stream.
    await natWaku.notifyReachability(NetworkReachability.Reachable)
    check not natWaku.findRelayClient().allowInboundStop(relayWaku.peerId())

  asyncTest "a STOP stream from a relay without a reservation is refused":
    let victimWaku = await newLoopbackWaku(hop = false, client = true)
    let attackerWaku = await newLoopbackWaku(externalAddress = true)
    await startNodes(@[victimWaku, attackerWaku])
    defer:
      await stopNodes(@[attackerWaku, victimWaku])

    await attackerWaku.connect(victimWaku)
    let stopStream = await attackerWaku.node.switch.dial(
      victimWaku.peerId(), relay_utils.RelayV2StopCodec
    )
    defer:
      await stopStream.close()
    let source = newPeerId()
    let stopMsg = StopMessage(
      msgType: Opt.some(StopMessageType.Connect),
      peer: Opt.some(Peer(peerId: Opt.some(source), addrs: @[])),
    )
    await stopStream.writeLp(encode(stopMsg))

    expect LPStreamEOFError:
      discard await stopStream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)
    check not victimWaku.node.switch.isConnected(source)

  asyncTest "a node serves STOP and refuses circuit relay v1":
    let waku = await newLoopbackWaku(hop = false, client = true)
    let peerWaku = await newLoopbackWaku(hop = false)
    await startNodes(@[waku, peerWaku])
    defer:
      await stopNodes(@[peerWaku, waku])
    check:
      relay_utils.RelayV2StopCodec in waku.protocols()
      relay_utils.RelayV1Codec notin waku.protocols()

    await peerWaku.connect(waku)
    expect DialFailedError:
      let stream =
        await peerWaku.node.switch.dial(waku.peerId(), relay_utils.RelayV1Codec)
      await stream.close()

  test "relay peer ids come from the circuit addresses":
    let (relayA, relayB, target) = (newPeerId(), newPeerId(), newPeerId())
    let addrs = [
      "/ip4/192.0.2.1/tcp/4001",
      "/ip4/192.0.2.1/tcp/4001/p2p/" & $target,
      "/ip4/192.0.2.2/tcp/4001/p2p/" & $relayB & "/p2p-circuit",
      "/ip4/192.0.2.3/udp/4001/quic-v1/p2p/" & $relayA & "/p2p-circuit",
      "/ip4/192.0.2.2/udp/4001/quic-v1/p2p/" & $relayB & "/p2p-circuit",
      "/ip4/192.0.2.4/tcp/4001/p2p-circuit",
      "/p2p-circuit",
    ].mapIt(MultiAddress.init(it).get())

    check extractRelayPeerIds(addrs) == @[relayB, relayA]

  asyncTest "self targeted hop connect is refused":
    let relayWaku = await newLoopbackWaku(externalAddress = true)
    let clientWaku = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relayWaku, clientWaku])
    defer:
      await stopNodes(@[clientWaku, relayWaku])

    await clientWaku.reserveOn(relayWaku)
    let stream =
      await clientWaku.node.switch.dial(relayWaku.peerId(), relay_utils.RelayV2HopCodec)
    defer:
      await stream.close()
    let selfConnect = HopMessage(
      msgType: Opt.some(HopMessageType.Connect),
      peer: Opt.some(Peer(peerId: Opt.some(clientWaku.peerId()), addrs: @[])),
    )
    await stream.writeLp(encode(selfConnect))
    let rawReply = await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)
    let reply = HopMessage.decode(rawReply).tryGet()
    check reply.status == Opt.some(StatusV2.MalformedMessage)

  asyncTest "silent accepted STOP stream resets after stopHandshakeTimeout":
    let victimWaku = await newLoopbackWaku(hop = false, client = true)
    let relayWaku = await newLoopbackWaku(externalAddress = true)
    victimWaku.findRelayClient().stopHandshakeTimeout = chronos.milliseconds(150)
    await startNodes(@[victimWaku, relayWaku])
    defer:
      await stopNodes(@[relayWaku, victimWaku])

    await victimWaku.reserveOn(relayWaku)
    let stream = await relayWaku.node.switch.dial(
      victimWaku.peerId(), relay_utils.RelayV2StopCodec
    )
    defer:
      await stream.close()
    expect LPStreamEOFError:
      discard await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)

  asyncTest "STOP stream whose relay loses authorization during handshake is refused":
    let victimWaku = await newLoopbackWaku(hop = false, client = true)
    let relayWaku = await newLoopbackWaku(externalAddress = true)
    await startNodes(@[victimWaku, relayWaku])
    defer:
      await stopNodes(@[relayWaku, victimWaku])

    await victimWaku.reserveOn(relayWaku)
    let stream = await relayWaku.node.switch.dial(
      victimWaku.peerId(), relay_utils.RelayV2StopCodec
    )
    defer:
      await stream.close()
    # Wait until the STOP handler passes the entry check and blocks on readLp.
    checkUntilTimeout:
      victimWaku.node.switch.countInboundStops(relayWaku.peerId()) == 1
    await victimWaku.notifyReachability(NetworkReachability.Reachable)
    check not victimWaku.findRelayClient().allowInboundStop(relayWaku.peerId())

    let source = newPeerId()
    let stopMsg = StopMessage(
      msgType: Opt.some(StopMessageType.Connect),
      peer: Opt.some(Peer(peerId: Opt.some(source), addrs: @[])),
    )
    await stream.writeLp(encode(stopMsg))
    expect LPStreamEOFError:
      discard await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)
    check not victimWaku.node.switch.isConnected(source)

  asyncTest "reservation filter rejects transportless multicast reserved port zero and 32 part addrs":
    let relayId = newPeerId()
    let long32 = "/dns4/a" & "/ws".repeat(30) & "/p2p/" & $relayId
    let longDns = "/dns4/" & "a".repeat(254) & "/tcp/4001/p2p/" & $relayId
    let badAddrs = [
      MultiAddress.init("/dns4/a/p2p/" & $relayId).tryGet(),
      MultiAddress.init("/ip4/224.0.0.1/tcp/4001/p2p/" & $relayId).tryGet(),
      MultiAddress.init("/ip4/240.0.0.1/tcp/4001/p2p/" & $relayId).tryGet(),
      MultiAddress.init("/ip6/64:ff9b::10.0.0.1/tcp/4001/p2p/" & $relayId).tryGet(),
      MultiAddress.init("/ip4/93.184.216.34/tcp/0/p2p/" & $relayId).tryGet(),
      MultiAddress.init(long32).tryGet(),
      MultiAddress.init(longDns).tryGet(),
    ]
    let answer = HopMessage(
      msgType: Opt.some(HopMessageType.Status),
      status: Opt.some(StatusV2.Ok),
      reservation: Opt.some(Reservation(expire: Opt.some(100'u64), addrs: @badAddrs)),
    )
    let inner = BufferStream.new()
    inner.observedAddr =
      Opt.some(MultiAddress.init("/ip4/93.184.216.34/tcp/4001").tryGet())
    await inner.pushData(encodePrefixedLp(encode(answer)))
    let filtered = newReservationStream(inner, relayId)
    let raw = await filtered.readLp(4096).wait(FUTURE_TIMEOUT_MEDIUM)
    let decoded = HopMessage.decode(raw).tryGet()
    check:
      decoded.status == Opt.some(StatusV2.ReservationRefused)
      decoded.reservation.isNone()
    await filtered.close()

  asyncTest "reservation filter deduplicates and caps addresses per relay":
    let relayId = newPeerId()
    var manyAddrs: seq[MultiAddress]
    for port in 1001 .. 1070:
      let ma = MultiAddress
        .init("/ip4/93.184.216.34/tcp/" & $port & "/p2p/" & $relayId)
        .tryGet()
      manyAddrs.add(ma)
      if port == 1001:
        manyAddrs.add(ma)
    let answer = HopMessage(
      msgType: Opt.some(HopMessageType.Status),
      status: Opt.some(StatusV2.Ok),
      reservation: Opt.some(Reservation(expire: Opt.some(100'u64), addrs: manyAddrs)),
    )
    let inner = BufferStream.new()
    inner.observedAddr =
      Opt.some(MultiAddress.init("/ip4/93.184.216.34/tcp/4001").tryGet())
    await inner.pushData(encodePrefixedLp(encode(answer)))
    let filtered = newReservationStream(inner, relayId)
    let raw = await filtered.readLp(8192).wait(FUTURE_TIMEOUT_MEDIUM)
    let decoded = HopMessage.decode(raw).tryGet()
    require decoded.reservation.isSome()
    let kept = decoded.reservation.get().addrs
    check:
      kept.len == MaxRelayReservationAddrs
      kept.mapIt($it).toHashSet().len == MaxRelayReservationAddrs
    await filtered.close()

  asyncTest "early hop limit rejections increment limit metrics":
    let relayWaku = await newLoopbackWaku(externalAddress = true)
    let clientWaku = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relayWaku, clientWaku])
    defer:
      await stopNodes(@[clientWaku, relayWaku])

    await clientWaku.node.switch.connect(
      relayWaku.peerId(), relayWaku.node.switch.peerInfo.addrs
    )
    let hop = relayWaku.circuitRelayHop
    let resBefore = reservationLimitRejections()
    let connBefore = circuitLimitRejections()

    # Fill reservationHolders to the effective cap so Reserve hits the early guard.
    let holderCap = hop.effectiveMaxReservations()
    for _ in 0 ..< holderCap:
      hop.reservationHolders[newPeerId()] = Moment.now() + chronos.hours(1)
    let reserveStream =
      await clientWaku.node.switch.dial(relayWaku.peerId(), relay_utils.RelayV2HopCodec)
    defer:
      await reserveStream.close()
    await reserveStream.writeLp(
      encode(HopMessage(msgType: Opt.some(HopMessageType.Reserve)))
    )
    let reserveReply = HopMessage
      .decode(await reserveStream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM))
      .tryGet()
    check:
      reserveReply.status == Opt.some(StatusV2.ResourceLimitExceeded)
      reservationLimitRejections() == resBefore + 1

    # Fill activeConnects to maxCircuits so Connect hits the early guard.
    hop.activeConnects = hop.conf.maxCircuits
    let connectStream =
      await clientWaku.node.switch.dial(relayWaku.peerId(), relay_utils.RelayV2HopCodec)
    defer:
      await connectStream.close()
    let dst = newPeerId()
    await connectStream.writeLp(
      encode(
        HopMessage(
          msgType: Opt.some(HopMessageType.Connect),
          peer: Opt.some(Peer(peerId: Opt.some(dst), addrs: @[])),
        )
      )
    )
    let connectReply = HopMessage
      .decode(await connectStream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM))
      .tryGet()
    check:
      connectReply.status == Opt.some(StatusV2.ResourceLimitExceeded)
      circuitLimitRejections() == connBefore + 1

  asyncTest "hop admits reservations until free slots drop below AutoNAT headroom":
    let relayWaku = await newLoopbackWaku(
      externalAddress = true,
      setOptions = proc(conf: var KernelConf) =
        conf.nodeConf.peerManager.maxConnections = 20
        conf.nodeConf.peerManager.colocationLimit = 30
        conf.nodeConf.transport.circuitRelayHop =
          CircuitRelayHopConf(maxCircuits: 16, maxCircuitsPerPeer: Opt.some(4)),
    )
    let clientA = await newLoopbackWaku(hop = false, client = true)
    let clientB = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[relayWaku, clientA, clientB])
    defer:
      await stopNodes(@[clientB, clientA, relayWaku])

    # Fill 16 of 20 slots (15 outbound + inbound clientA = availableSlots 4 == reserve).
    var fillers: seq[Switch]
    for _ in 0 ..< 15:
      let s = newTestSwitch()
      await s.start()
      fillers.add(s)
    defer:
      var stops: seq[Future[void]]
      for s in fillers:
        stops.add(s.stop())
      await allFutures(stops)

    let relayAddrs = relayWaku.node.switch.peerInfo.addrs
    for s in fillers:
      await relayWaku.node.switch.connect(s.peerInfo.peerId, s.peerInfo.listenAddrs)
    await clientA.node.switch.connect(relayWaku.peerId(), relayAddrs)
    checkUntilTimeout:
      relayWaku.node.switch.connManager.availableSlots(Direction.In) == 4

    # At availableSlots == 4 (MinAutoNatHeadroom), Reserve succeeds.
    await clientA.reserveOn(relayWaku)
    check relayWaku.circuitRelayHop.hasActiveReservation(clientA.peerId())

    # Connect clientB outbound from relay so availableSlots drops to 3 (< 4).
    await relayWaku.node.switch.connect(
      clientB.peerId(), clientB.node.switch.peerInfo.addrs
    )
    checkUntilTimeout:
      relayWaku.node.switch.connManager.availableSlots(Direction.In) == 3

    let stream =
      await clientB.node.switch.dial(relayWaku.peerId(), relay_utils.RelayV2HopCodec)
    defer:
      await stream.close()
    await stream.writeLp(encode(HopMessage(msgType: Opt.some(HopMessageType.Reserve))))
    let reply =
      HopMessage.decode(await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)).tryGet()
    check reply.status == Opt.some(StatusV2.ResourceLimitExceeded)
