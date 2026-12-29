{.used.}

import std/[algorithm, importutils, sequtils, sets, tables]
import
  chronos,
  metrics,
  results,
  testutils/unittests,
  libp2p/[multiaddress, peerid, peerstore, switch],
  libp2p/protocols/[identify, protocol],
  libp2p/protocols/connectivity/dcutr/core as dcutr_core,
  libp2p/protocols/connectivity/relay/relay,
  libp2p/stream/[bridgestream, bufferstream, connection]
import
  logos_delivery/conf/kernel_conf,
  logos_delivery/waku/node/dcutr_service {.all.},
  logos_delivery/waku/node/peer_manager/peer_manager {.all.},
  logos_delivery/waku/
    [waku, net/net_config, node/peer_manager, node/prefixed_stream, node/waku_switch],
  ../testlib/[circuit_relay, common, futures, testasync, wakucore]

privateAccess(Waku)
privateAccess(DcutrService)
privateAccess(UpgradeOutcome)

type RelayNetwork = object
  relay, responder, dialer: Waku

proc acceptAll(ma: MultiAddress): bool {.gcsafe, raises: [].} =
  return true

proc testDcutr(skipDirectReversal = false): DcutrService =
  ## A service that also dials loopback addresses.
  return DcutrService.new(
    closeGrace = 50.milliseconds,
    addressPolicy = acceptAll,
    skipDirectReversal = skipDirectReversal,
  )

proc useDcutr(waku: Waku, service: DcutrService) =
  ## Replaces the DCUtR service of a node that did not start.
  let i = waku.node.switch.services.find(Service(waku.dcutrService))
  waku.node.switch.services[i] = Service(service)
  waku.dcutrService = service

proc withoutDcutr(conf: var KernelConf) {.gcsafe, raises: [].} =
  conf.nodeConf.transport.dcutr = false

proc startRelayNetwork(
    responderDcutr = testDcutr(),
    dialerDcutr = testDcutr(),
    responderOptions: SetOptions = nil,
    dialerOptions: SetOptions = nil,
): Future[RelayNetwork] {.async.} =
  ## `responder` serves the echo protocol and gets a reservation on `relay`.
  ## A node without a service here keeps the default DCUtR service.
  let relay = await newLoopbackWaku(externalAddress = true)
  let responder =
    await newLoopbackWaku(relay = false, client = true, setOptions = responderOptions)
  let dialer = await newLoopbackWaku(hop = false, setOptions = dialerOptions)
  if not responderDcutr.isNil():
    responder.useDcutr(responderDcutr)
  if not dialerDcutr.isNil():
    dialer.useDcutr(dialerDcutr)
  responder.mountEcho()
  await startNodes(@[relay, responder, dialer])
  await responder.reserveOn(relay)
  return RelayNetwork(relay: relay, responder: responder, dialer: dialer)

proc stop(net: RelayNetwork) {.async.} =
  await stopNodes(@[net.dialer, net.responder, net.relay])

proc hasDirectConnection(waku, peer: Waku): bool =
  return waku.node.switch.directConns(peer.peerId()).len > 0

proc hasRelayedConnection(waku, peer: Waku): bool =
  return waku.node.switch.connManager.getConnections(peer.peerId()).valueOr(@[]).anyIt(
      it.connection.isRelayed()
    )

proc hasOpenRelayedConnection(waku, peer: Waku): bool =
  ## False from the start of the close, which takes some time.
  return waku.node.switch.connManager.getConnections(peer.peerId()).valueOr(@[]).anyIt(
      it.connection.isRelayed() and not it.connection.closed()
    )

proc attempts(role, punchMethod: string): float64 =
  {.cast(gcsafe).}:
    try:
      return logos_delivery_dcutr_punch_attempts.value([role, punchMethod])
    except KeyError:
      return 0.0

proc outcomes(role, punchMethod, punchResult: string): float64 =
  {.cast(gcsafe).}:
    try:
      return logos_delivery_dcutr_punch_results.value([role, punchMethod, punchResult])
    except KeyError:
      return 0.0

proc resultCounts(role: string): seq[float64] =
  ## The count of each result that an attempt of `role` can have.
  var counts: seq[float64]
  for punchMethod in UpgradeMethod:
    for punchResult in UpgradeResult:
      counts.add(outcomes(role, $punchMethod, $punchResult))
  return counts

proc connectWithoutPunch(net: RelayNetwork) {.async.} =
  ## Connects over the relay, and waits until the responder skips its own hole punch.
  let skippedBefore = outcomes("initiator", "dcutr", "skipped")
  await net.dialer.connectThrough(net.relay, net.responder)
  checkUntilTimeout:
    outcomes("initiator", "dcutr", "skipped") >= skippedBefore + 1

proc openDirect(net: RelayNetwork) {.async.} =
  ## The dialer opens a direct connection next to the relayed one.
  await net.dialer.node.switch.connect(
    net.responder.peerId(),
    net.responder.node.switch.peerInfo.listenAddrs,
    reuseConnection = false,
  )
  checkUntilTimeout:
    net.responder.hasDirectConnection(net.dialer)

proc holdRelayedIdentify(waku: Waku): Future[void] =
  ## Leaves each Identify request on a relayed connection open, as a full circuit does.
  ## The result completes when the first such request arrives.
  let requestArrived = newFuture[void]("relayed-identify-arrived")
  let identify = waku.node.switch.peerStore.identify
  let answer = identify.handler
  identify.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    if not stream.isRelayed():
      await answer(stream, proto)
      return
    if not requestArrived.finished():
      requestArrived.complete()
    await stream.join()
  return requestArrived

proc openDcutr(net: RelayNetwork): Future[Stream] {.async.} =
  ## Opens a DCUtR stream from the dialer to the responder.
  return
    await net.dialer.node.switch.dial(net.responder.peerId(), dcutr_core.DcutrCodec)

proc holdPunch(net: RelayNetwork): Future[Future[void]] {.async.} =
  ## Returns the hole punch that the responder starts.
  ## The dialer never answers its Connect message.
  let connectArrived = newFuture[void]("connect-arrived")
  let silentDcutr = LPProtocol(codecs: @[dcutr_core.DcutrCodec])
  silentDcutr.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    try:
      discard await stream.readLp(1024)
      connectArrived.complete()
      discard await stream.readLp(1024)
    except LPStreamError:
      discard
    finally:
      await stream.close()
  await silentDcutr.start()
  net.dialer.node.switch.mount(silentDcutr)

  await net.dialer.connectThrough(net.relay, net.responder)
  await connectArrived.wait(FUTURE_TIMEOUT_MEDIUM)
  return net.responder.dcutrService.inFlight[net.dialer.peerId()]

proc crossPunches(responderIsSmaller: bool): Future[RelayNetwork] {.async.} =
  ## A network where the responder has the smaller or the larger peer ID.
  let keys =
    [generateSecp256k1Key(), generateSecp256k1Key()].sortedByIt($PeerId.init(it).get())
  let responderKey =
    if responderIsSmaller:
      keys[0]
    else:
      keys[1]
  let dialerKey =
    if responderIsSmaller:
      keys[1]
    else:
      keys[0]
  return await startRelayNetwork(
    responderDcutr = testDcutr(skipDirectReversal = true),
    dialerDcutr = nil,
    responderOptions = proc(conf: var KernelConf) =
      conf.nodeConf.nodeKey = Opt.some(responderKey),
    dialerOptions = proc(conf: var KernelConf) =
      conf.nodeConf.nodeKey = Opt.some(dialerKey)
      conf.withoutDcutr(),
  )

proc mountFalseDcutr(waku: Waku, answer: seq[MultiAddress]) {.async.} =
  ## Answers each Connect message with `answer`, and dials nothing.
  let falseDcutr = LPProtocol(codecs: @[dcutr_core.DcutrCodec])
  falseDcutr.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    try:
      discard await stream.readLp(1024)
      await stream.send(MsgType.Connect, answer)
      discard await stream.readLp(1024)
    except LPStreamError:
      discard
    finally:
      await stream.close()
  await falseDcutr.start()
  waku.node.switch.mount(falseDcutr)

proc newQuicSwitch(): Switch =
  ## A switch with a TCP transport and a QUIC transport.
  return newWakuSwitch(
    rng = rng(),
    quicAddress = Opt.some(address("/ip4/127.0.0.1/udp/0/quic-v1")),
    circuitRelay = Relay.new(),
  )

proc quicAddr(i: int): MultiAddress =
  return address("/ip4/93.184.216." & $i & "/udp/4001/quic-v1")

proc tcpAddr(i: int): MultiAddress =
  return address("/ip4/93.184.216." & $i & "/tcp/4001")

proc filteredConnect(
    switch: Switch, addrs: seq[MultiAddress]
): Future[seq[MultiAddress]] {.async.} =
  ## The addresses of a Connect message that the receiver of `switch` gets.
  let stream = BufferStream.new()
  defer:
    await stream.close()
  let connect = DcutrMsg(msgType: MsgType.Connect, addrs: addrs)
  await stream.pushData(encodePrefixedLp(connect.encode()))
  let filterResult =
    await DcutrService.new().readFilteredConnect(switch, stream, newPeerId())
  return filterResult.get()

type StubDialer = ref object of Dialer
  ## Records each dial.
  ## A QUIC dial lasts until its cancel, as a QUIC hole punch does.
  dials: seq[tuple[addrs: seq[MultiAddress], start: Moment]]
  openDials: int
  stream: Stream ## The stream to the peer, for each protocol.

method dial(
    self: StubDialer, peerId: PeerId, protos: seq[string]
): Future[Stream] {.async: (raises: [DialFailedError, CancelledError]).} =
  return self.stream

method connect(
    self: StubDialer,
    peerId: PeerId,
    addrs: seq[MultiAddress],
    forceDial = false,
    reuseConnection = true,
    dir = Direction.Out,
    bypassBackoff = false,
) {.async: (raises: [DialFailedError, CancelledError]).} =
  self.dials.add((addrs: addrs, start: Moment.now()))
  self.openDials.inc()
  defer:
    self.openDials.dec()
  if addrs.anyIt(it.isQuicAddress()):
    await Future[void].Raising([CancelledError]).init("stub-quic-punch")

type SinkStream = ref object of BufferStream

method write(
    s: SinkStream, msg: sink seq[byte]
) {.async: (raises: [CancelledError, LPStreamError]).} =
  discard

procSuite "DCUtR Service":
  asyncTest "every node serves DCUtR unless the configuration disables it":
    let publicCore = await newLoopbackWaku(externalAddress = true)
    let natCore = await newLoopbackWaku(client = true)
    let edge = await newLoopbackWaku(relay = false, client = true)
    let disabled = await newLoopbackWaku(setOptions = withoutDcutr)
    let nodes = @[publicCore, natCore, edge, disabled]
    await startNodes(nodes)
    defer:
      await stopNodes(nodes)

    check:
      dcutr_core.DcutrCodec in publicCore.protocols()
      dcutr_core.DcutrCodec in natCore.protocols()
      dcutr_core.DcutrCodec in edge.protocols()
      dcutr_core.DcutrCodec notin disabled.protocols()

  asyncTest "a direct dial replaces a relayed connection":
    let net = await startRelayNetwork()
    defer:
      await net.stop()
    let attemptsBefore = attempts("initiator", "direct")
    let successesBefore = outcomes("initiator", "direct", "ok")

    await net.dialer.connectThrough(net.relay, net.responder)

    checkUntilTimeout:
      net.responder.hasDirectConnection(net.dialer)
      net.dialer.hasDirectConnection(net.responder)
      not net.responder.hasRelayedConnection(net.dialer)
      attempts("initiator", "direct") >= attemptsBefore + 1
      outcomes("initiator", "direct", "ok") >= successesBefore + 1

  asyncTest "a hole punch replaces a relayed connection":
    let net = await startRelayNetwork(
      responderDcutr = testDcutr(skipDirectReversal = true),
      dialerDcutr = testDcutr(skipDirectReversal = true),
    )
    defer:
      await net.stop()
    let initiatorBefore = outcomes("initiator", "dcutr", "ok")
    let receiverBefore = outcomes("receiver", "dcutr", "ok")

    await net.dialer.connectThrough(net.relay, net.responder)

    checkUntilTimeout:
      net.responder.hasDirectConnection(net.dialer)
      net.dialer.hasDirectConnection(net.responder)
      not net.responder.hasRelayedConnection(net.dialer)
      outcomes("initiator", "dcutr", "ok") >= initiatorBefore + 1
      outcomes("receiver", "dcutr", "ok") >= receiverBefore + 1

  asyncTest "a failed hole punch keeps the relayed connection":
    let net = await startRelayNetwork(
      responderDcutr = testDcutr(skipDirectReversal = true),
      dialerDcutr = nil,
      dialerOptions = withoutDcutr,
    )
    defer:
      await net.stop()
    let failuresBefore = outcomes("initiator", "dcutr", "failed")

    await net.dialer.connectThrough(net.relay, net.responder)
    checkUntilTimeout:
      outcomes("initiator", "dcutr", "failed") >= failuresBefore + 1

    let message = @[byte(1), 2, 3]
    let reply = await net.dialer.sendEcho(net.responder, message)
    check:
      reply == message
      net.responder.hasRelayedConnection(net.dialer)
      not net.responder.hasDirectConnection(net.dialer)

  asyncTest "a node with only private addresses starts no hole punch":
    let net = await startRelayNetwork(responderDcutr = nil, dialerDcutr = nil)
    defer:
      await net.stop()
    let skippedBefore = outcomes("initiator", "dcutr", "skipped")

    await net.dialer.connectThrough(net.relay, net.responder)

    checkUntilTimeout:
      outcomes("initiator", "dcutr", "skipped") >= skippedBefore + 1
    check:
      net.responder.hasRelayedConnection(net.dialer)
      not net.responder.hasDirectConnection(net.dialer)

  asyncTest "the receiver dials no private address of a Connect message":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    await net.connectWithoutPunch()
    let skippedBefore = outcomes("receiver", "dcutr", "skipped")

    let stream = await net.openDcutr()
    defer:
      await stream.close()
    let privateAddrs =
      net.dialer.node.switch.peerInfo.addrs & address("/ip4/169.254.169.254/tcp/80")
    await stream.send(MsgType.Connect, privateAddrs)
    expect LPStreamEOFError:
      discard await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)

    checkUntilTimeout:
      outcomes("receiver", "dcutr", "skipped") >= skippedBefore + 1
    check not net.responder.hasDirectConnection(net.dialer)

  asyncTest "the initiator dials no private address of a Connect answer":
    # The policy lets the initiator send its loopback addresses, and no other.
    var dialedPolicy = false
    let initiatorDcutr = DcutrService.new(
      addressPolicy = proc(ma: MultiAddress): bool {.gcsafe, raises: [].} =
        if ma == address("/ip4/169.254.169.254/tcp/80"):
          dialedPolicy = true
          return false
        return true,
      skipDirectReversal = true,
    )
    let net = await startRelayNetwork(
      responderDcutr = initiatorDcutr, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    await net.dialer.mountFalseDcutr(@[address("/ip4/169.254.169.254/tcp/80")])
    let skippedBefore = outcomes("initiator", "dcutr", "skipped")

    await net.dialer.connectThrough(net.relay, net.responder)

    checkUntilTimeout:
      dialedPolicy
      outcomes("initiator", "dcutr", "skipped") >= skippedBefore + 1
    check not net.responder.hasDirectConnection(net.dialer)

  asyncTest "an initiator without QUIC dials the TCP address after eight QUIC addresses":
    let net = await startRelayNetwork(
      responderDcutr = testDcutr(skipDirectReversal = true),
      dialerDcutr = nil,
      dialerOptions = withoutDcutr,
    )
    defer:
      await net.stop()
    let dialed = newAsyncEvent()
    proc acceptDial(
        server: StreamServer, client: StreamTransport
    ) {.async: (raises: []).} =
      dialed.fire()
      await client.closeWait()

    let server = createStreamServer(initTAddress("127.0.0.1:0"), acceptDial)
    server.start()
    defer:
      server.stop()
      await server.closeWait()
    let tcpAddress = MultiAddress.init(server.localAddress()).get()
    await net.dialer.mountFalseDcutr((1 .. 8).mapIt(quicAddr(it)) & tcpAddress)

    await net.dialer.connectThrough(net.relay, net.responder)
    checkUntilTimeout:
      dialed.isSet()

  asyncTest "a receiver without a public address records a skipped hole punch":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    await net.connectWithoutPunch()
    let skippedBefore = outcomes("receiver", "dcutr", "skipped")
    let failedBefore = outcomes("receiver", "dcutr", "failed")

    let stream = await net.openDcutr()
    defer:
      await stream.close()
    await stream.send(MsgType.Connect, @[address("/ip4/93.184.216.34/tcp/4001")])
    # Receiver has no public address and refuses without leaking private addresses.
    expect LPStreamEOFError:
      discard await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)

    checkUntilTimeout:
      outcomes("receiver", "dcutr", "skipped") >= skippedBefore + 1
    check outcomes("receiver", "dcutr", "failed") == failedBefore

  asyncTest "a receiver that only guesses its public address records a skipped hole punch":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    await net.connectWithoutPunch()
    # Four peers report one IP address with four ports, as for dials from free ports.
    let switch = net.responder.node.switch
    for i in 1 .. 4:
      let observed = address("/ip4/93.184.216.34/tcp/" & $(40000 + i))
      let observer = address("/ip4/198.51.100." & $i & "/tcp/4001")
      check switch.addressManager.addObservation(newPeerId(), observed, observer)
    let skippedBefore = outcomes("receiver", "dcutr", "skipped")
    let failedBefore = outcomes("receiver", "dcutr", "failed")

    let stream = await net.openDcutr()
    defer:
      await stream.close()
    await stream.send(MsgType.Connect, @[address("/ip4/93.184.216.35/tcp/4001")])
    expect LPStreamEOFError:
      discard await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)

    checkUntilTimeout:
      outcomes("receiver", "dcutr", "skipped") >= skippedBefore + 1
    check outcomes("receiver", "dcutr", "failed") == failedBefore

  asyncTest "a stop ends a hole punch in flight and records no result":
    let net = await startRelayNetwork(
      responderDcutr = testDcutr(skipDirectReversal = true),
      dialerDcutr = nil,
      dialerOptions = withoutDcutr,
    )
    defer:
      await net.stop()
    let service = net.responder.dcutrService
    let attemptsBefore = attempts("initiator", "dcutr")
    let resultsBefore = resultCounts("initiator")

    let punch = await net.holdPunch()
    check:
      not punch.finished()
      attempts("initiator", "dcutr") == attemptsBefore + 1
    await service.stop(net.responder.node.switch)

    check:
      punch.finished()
      service.inFlight.len == 0
      service.drainingTasks.len == 0
      service.directWaiters.len == 0
      resultCounts("initiator") == resultsBefore
      net.responder.hasRelayedConnection(net.dialer)

  asyncTest "a stop ends a served hole punch and records no result":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    await net.connectWithoutPunch()
    let service = net.responder.dcutrService
    let attemptsBefore = attempts("receiver", "dcutr")
    let resultsBefore = resultCounts("receiver")

    let stream = await net.openDcutr()
    defer:
      await stream.close()
    checkUntilTimeout:
      attempts("receiver", "dcutr") >= attemptsBefore + 1
    await service.stop(net.responder.node.switch)

    check:
      service.activeHandlers.len == 0
      service.activeReceivers.len == 0
      resultCounts("receiver") == resultsBefore

  asyncTest "a cancelled direct dial records no result":
    let switch = newQuicSwitch()
    let dialer = StubDialer()
    switch.dialer = dialer
    let peerId = newPeerId()
    switch.peerStore[AddressBook][peerId] = @[quicAddr(1)]
    let service = testDcutr()
    let attemptsBefore = attempts("initiator", "direct")
    let resultsBefore = resultCounts("initiator")

    let dial = service.tryStartDirectConn(switch, peerId, service.generation)
    check:
      dialer.openDials == 1
      attempts("initiator", "direct") == attemptsBefore + 1
    await dial.cancelAndWait()

    check:
      dial.cancelled()
      dialer.openDials == 0
      resultCounts("initiator") == resultsBefore

  asyncTest "a cancelled hole punch leaves no dial and expects no connection":
    let switch = newQuicSwitch()
    let (stream, peerStream) = bridgedConnections()
    let dialer = StubDialer(stream: stream)
    switch.dialer = dialer
    switch.peerInfo.addrs = @[quicAddr(1)]
    let peerId = newPeerId()

    let punch = testDcutr().startHolePunch(switch, peerId)
    discard await peerStream.readLp(1024).wait(FUTURE_TIMEOUT)
    await peerStream.send(MsgType.Connect, @[quicAddr(2)])
    checkUntilTimeout:
      dialer.openDials == 1
    await punch.cancelAndWait()

    let expected = switch.connManager.expectConnection(peerId, Direction.In)
    check:
      punch.cancelled()
      dialer.openDials == 0
      not expected.finished()
    await expected.cancelAndWait()

  asyncTest "a served hole punch ends when Sync times out":
    let switch = newTestSwitch()
    switch.peerInfo.addrs = @[address("/ip4/93.184.216.34/tcp/4001")]
    let stream = SinkStream()
    stream.initStream()
    defer:
      await stream.close()

    let service = DcutrService.new(connectTimeout = 50.milliseconds)
    let outcome = await service.serveHolePunch(
      switch, stream, @[address("/ip4/93.184.216.35/tcp/4001")]
    )

    check outcome.result == UpgradeResult.Failed

  asyncTest "the smaller peer id keeps its hole punch when two of them cross":
    let net = await crossPunches(responderIsSmaller = true)
    defer:
      await net.stop()
    let punch = await net.holdPunch()
    let attemptsBefore = attempts("receiver", "dcutr")

    let stream = await net.openDcutr()
    defer:
      await stream.close()
    await stream.send(MsgType.Connect, net.dialer.node.switch.peerInfo.addrs)
    expect LPStreamEOFError:
      discard await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)

    check:
      not punch.finished()
      attempts("receiver", "dcutr") == attemptsBefore

  asyncTest "the larger peer id drops its hole punch and serves the other one":
    let net = await crossPunches(responderIsSmaller = false)
    defer:
      await net.stop()
    let punch = await net.holdPunch()
    let attemptsBefore = attempts("receiver", "dcutr")
    let failedBefore = outcomes("receiver", "dcutr", "failed")
    let initiatorBefore = resultCounts("initiator")

    let stream = await net.openDcutr()
    defer:
      await stream.close()
    await stream.send(MsgType.Connect, net.dialer.node.switch.peerInfo.addrs)
    let rawAnswer = await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)
    check:
      DcutrMsg.decode(rawAnswer).get().msgType == MsgType.Connect
      punch.finished()
      attempts("receiver", "dcutr") == attemptsBefore + 1
      resultCounts("initiator") == initiatorBefore

    # A stream that ends before the Sync message is a failed hole punch.
    await stream.close()
    checkUntilTimeout:
      outcomes("receiver", "dcutr", "failed") >= failedBefore + 1

  asyncTest "QUIC and TCP addresses each get half of the dial budget":
    const Budget = 2.seconds
    let switch = newTestSwitch()
    let dialer = StubDialer()
    switch.dialer = dialer
    let quic = address("/ip4/192.0.2.1/udp/4001/quic-v1")
    let tcp = address("/ip4/192.0.2.1/tcp/4001")
    let peerId = newPeerId()

    let service = DcutrService.new(connectTimeout = Budget)
    let dialed = await service.connectDirectly(switch, peerId, @[tcp, quic])

    check:
      dialed.isOk()
      dialer.dials.mapIt(it.addrs) == @[@[quic], @[tcp]]
    let quicTime = dialer.dials[1].start - dialer.dials[0].start
    check:
      quicTime >= Budget div 2
      quicTime < Budget

  asyncTest "a direct peer cannot start a hole punch":
    let waku = await newLoopbackWaku()
    let peer = await newLoopbackWaku(setOptions = withoutDcutr)
    await startNodes(@[waku, peer])
    defer:
      await stopNodes(@[peer, waku])
    await peer.connect(waku)
    let attemptsBefore = attempts("receiver", "dcutr")

    let stream = await peer.node.switch.dial(waku.peerId(), dcutr_core.DcutrCodec)
    defer:
      await stream.close()
    await stream.send(MsgType.Connect, peer.node.switch.peerInfo.addrs)
    expect LPStreamEOFError:
      discard await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)

    check attempts("receiver", "dcutr") == attemptsBefore

  asyncTest "the relayed connection stays until the direct connection is identified":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    let service = net.responder.dcutrService
    let switch = net.responder.node.switch
    let dialerId = net.dialer.peerId()
    service.closeGrace = ZeroDuration

    await net.dialer.connectThrough(net.relay, net.responder)
    await net.openDirect()
    checkUntilTimeout:
      net.responder.hasRelayedConnection(net.dialer)
      service.hasIdentifiedDirectConn(switch, dialerId)
      service.inFlight.len == 0

    # Two connections wait for Identify, so the first event proves neither of them.
    let identified = PeerEvent(kind: PeerEventKind.Identified, initiator: false)
    service.identifiedConns.del(dialerId)
    await service.handlePeerIdentified(switch, dialerId, identified)
    check not service.hasIdentifiedDirectConn(switch, dialerId)
    await service.closeRelayConns(switch, dialerId)
    check net.responder.hasRelayedConnection(net.dialer)

    await service.handlePeerIdentified(switch, dialerId, identified)
    check service.hasIdentifiedDirectConn(switch, dialerId)
    await service.closeRelayConns(switch, dialerId)
    checkUntilTimeout:
      not net.responder.hasRelayedConnection(net.dialer)

  asyncTest "a new stream uses the direct connection that replaced a relayed one":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    let switch = net.dialer.node.switch
    let responderId = net.responder.peerId()
    let directAddrs = net.responder.node.switch.peerInfo.listenAddrs

    await net.connectWithoutPunch()
    let onRelay = await switch.dial(responderId, IdentifyCodec)
    defer:
      await onRelay.close()
    await switch.connect(responderId, directAddrs, reuseConnection = false)
    check:
      onRelay.isRelayed()
      net.dialer.hasOpenRelayedConnection(net.responder)
      net.dialer.hasDirectConnection(net.responder)

    let byPeer = await switch.dial(responderId, IdentifyCodec)
    defer:
      await byPeer.close()
    let byAddress = await switch.dial(responderId, directAddrs, IdentifyCodec)
    defer:
      await byAddress.close()
    # DCUtR works only on the relayed connection.
    let punch = await net.openDcutr()
    defer:
      await punch.close()
    let punchByAddress =
      await switch.dial(responderId, directAddrs, dcutr_core.DcutrCodec)
    defer:
      await punchByAddress.close()
    check:
      not byPeer.isRelayed()
      not byAddress.isRelayed()
      punch.isRelayed()
      punchByAddress.isRelayed()

  asyncTest "a new stream does not wait for a hole punch in flight":
    let net = await startRelayNetwork(
      responderDcutr = testDcutr(skipDirectReversal = true),
      dialerDcutr = nil,
      dialerOptions = withoutDcutr,
    )
    defer:
      await net.stop()
    let accepted = newAsyncEvent()
    proc holdDial(
        server: StreamServer, client: StreamTransport
    ) {.async: (raises: []).} =
      ## Sends no answer, so the dial of the hole punch waits.
      accepted.fire()
      try:
        discard await client.read()
      except CancelledError, TransportError:
        discard
      await client.closeWait()

    let server = createStreamServer(initTAddress("127.0.0.1:0"), holdDial)
    server.start()
    defer:
      server.stop()
      await server.closeWait()
    await net.dialer.mountFalseDcutr(@[MultiAddress.init(server.localAddress()).get()])
    let switch = net.responder.node.switch
    let dialerId = net.dialer.peerId()
    let dialerAddrs = net.dialer.node.switch.peerInfo.addrs

    await net.dialer.connectThrough(net.relay, net.responder)
    await accepted.wait().wait(FUTURE_TIMEOUT_MEDIUM)
    let punch = net.responder.dcutrService.inFlight[dialerId]

    let stream = await switch.dial(dialerId, dialerAddrs, IdentifyCodec).wait(
      FUTURE_TIMEOUT_MEDIUM
    )
    defer:
      await stream.close()
    check:
      stream.isRelayed()
      not punch.finished()

    # A forced dial stays with libp2p, which waits for the hole punch.
    let forced = switch.dial(dialerId, dialerAddrs, @[IdentifyCodec], forceDial = true)
    let hasEnded = await forced.withTimeout(200.milliseconds)
    check:
      not hasEnded
      not punch.finished()
    await forced.cancelAndWait()

  asyncTest "a direct connection that is older than the relayed one gets no new stream":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    let switch = net.dialer.node.switch
    let relayed =
      net.relay.peerId().routeOver($net.relay.node.switch.peerInfo.listenAddrs[0])

    # The dialer accepts the direct connection, so libp2p prefers the relayed one.
    await net.responder.connect(net.dialer)
    await switch.connect(net.responder.peerId(), @[relayed], reuseConnection = false)
    check net.dialer.hasDirectConnection(net.responder)

    let stream = await switch.dial(net.responder.peerId(), IdentifyCodec)
    defer:
      await stream.close()
    check stream.isRelayed()

  asyncTest "an open store request keeps the relayed connection until it ends":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    let service = net.responder.dcutrService
    let switch = net.responder.node.switch
    let peerManager = net.responder.node.peerManager
    let dialerId = net.dialer.peerId()
    service.closeGrace = ZeroDuration

    await net.connectWithoutPunch()
    await net.openDirect()
    checkUntilTimeout:
      net.responder.hasOpenRelayedConnection(net.dialer)
      service.hasIdentifiedDirectConn(switch, dialerId)
      service.inFlight.len == 0

    peerManager.addActiveStoreRequest(dialerId)
    let closing = service.closeRelayConns(switch, dialerId)
    check:
      not closing.finished()
      net.responder.hasOpenRelayedConnection(net.dialer)

    peerManager.removeActiveStoreRequest(dialerId)
    await closing.wait(FUTURE_TIMEOUT_MEDIUM)
    checkUntilTimeout:
      not net.responder.hasRelayedConnection(net.dialer)

  asyncTest "an open store request keeps a relayed connection that answers no probe":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    let peerManager = net.responder.node.peerManager
    let dialerId = net.dialer.peerId()
    peerManager.connProbeTimeout = 500.milliseconds

    await net.connectWithoutPunch()
    let probeArrived = net.dialer.holdRelayedIdentify()
    peerManager.addActiveStoreRequest(dialerId)
    await net.openDirect()
    await peerManager.closeDeadConns(dialerId)
    check:
      not probeArrived.finished()
      net.responder.hasOpenRelayedConnection(net.dialer)

    peerManager.removeActiveStoreRequest(dialerId)
    await peerManager.closeDeadConns(dialerId)
    check:
      probeArrived.finished()
      not net.responder.hasOpenRelayedConnection(net.dialer)
      net.responder.hasDirectConnection(net.dialer)

  asyncTest "a store request that starts during a probe keeps the relayed connection":
    let net = await startRelayNetwork(
      responderDcutr = nil, dialerDcutr = nil, dialerOptions = withoutDcutr
    )
    defer:
      await net.stop()
    let peerManager = net.responder.node.peerManager
    let dialerId = net.dialer.peerId()
    peerManager.connProbeTimeout = 500.milliseconds

    await net.connectWithoutPunch()
    let probeArrived = net.dialer.holdRelayedIdentify()
    await net.openDirect()
    let probing = peerManager.closeDeadConns(dialerId)
    await probeArrived.wait(FUTURE_TIMEOUT_MEDIUM)
    peerManager.addActiveStoreRequest(dialerId)
    await probing.wait(FUTURE_TIMEOUT_MEDIUM)
    check net.responder.hasOpenRelayedConnection(net.dialer)

  asyncTest "a punched address does not come before the relay route of the peer":
    let net =
      await startRelayNetwork(responderDcutr = nil, responderOptions = withoutDcutr)
    defer:
      await net.stop()
    let dialerId = net.dialer.peerId()
    let punchesBefore = outcomes("receiver", "dcutr", "ok")

    # The test starts the hole punch, so only the receiver dials.
    await net.dialer.connectThrough(net.relay, net.responder)
    let responderSwitch = net.responder.node.switch
    let stream = await responderSwitch.dial(dialerId, dcutr_core.DcutrCodec)
    defer:
      await stream.close()
    await stream.send(MsgType.Connect, responderSwitch.peerInfo.listenAddrs)
    discard await stream.readLp(1024).wait(FUTURE_TIMEOUT_MEDIUM)
    await stream.send(MsgType.Sync, @[])
    checkUntilTimeout:
      outcomes("receiver", "dcutr", "ok") >= punchesBefore + 1

    let addrs = net.dialer.node.peerManager.getPeer(net.responder.peerId()).addrs
    check:
      net.dialer.hasDirectConnection(net.responder)
      addrs[0] in net.relay.routes()

  test "the default policy rejects addresses that are not global unicast":
    let blocked = [
      "/ip4/239.255.255.250/udp/1900/quic-v1", "/ip4/224.0.0.1/tcp/4001",
      "/ip4/240.0.0.1/tcp/4001", "/ip4/127.0.0.1/tcp/4001", "/ip4/192.168.1.5/tcp/4001",
      "/ip4/93.184.216.34/tcp/0", "/ip4/93.184.216.34/udp/0/quic-v1",
      "/ip6/ff02::1/tcp/4001", "/ip6/fec0::1/tcp/4001",
      "/ip6/2002:7f00:0001::1/tcp/4001", "/ip6/64:ff9b::127.0.0.1/tcp/4001",
      "/ip6/::ffff:0:93.184.216.34/tcp/4001", "/ip6/::127.0.0.1/tcp/4001",
      "/dns4/example.com/tcp/4001",
    ].mapIt(address(it))
    let allowed = [
      "/ip4/93.184.216.34/tcp/4001", "/ip6/2606:2800:220:1:248:1893:25c8:1946/tcp/4001"
    ].mapIt(address(it))
    let policy = DcutrService.new().addressPolicy
    check policy.punchableAddrs(blocked & allowed) == allowed

  asyncTest "a direct dial uses no DNS address of the peer":
    let waku = await newLoopbackWaku()
    let peerId = newPeerId()
    let addrs =
      @[address("/dns4/localhost/tcp/8545"), address("/ip4/127.0.0.1/tcp/8545")]
    waku.node.switch.peerStore[AddressBook][peerId] = addrs
    check waku.node.switch.directDialAddrs(peerId, acceptAll) == addrs[1 .. 1]

  asyncTest "the second address of a filtered Connect message uses TCP":
    let switch = newQuicSwitch()
    let mixed = await switch.filteredConnect(
      @[tcpAddr(1), tcpAddr(2), quicAddr(1), quicAddr(2), quicAddr(3)]
    )
    let capped = await switch.filteredConnect(
      (1 .. 6).mapIt(quicAddr(it)) & (1 .. 6).mapIt(tcpAddr(it))
    )
    check:
      mixed == @[quicAddr(1), tcpAddr(1), quicAddr(2), tcpAddr(2), quicAddr(3)]
      capped ==
        @[
          quicAddr(1),
          tcpAddr(1),
          quicAddr(2),
          tcpAddr(2),
          quicAddr(3),
          tcpAddr(3),
          quicAddr(4),
          tcpAddr(4),
        ]

  asyncTest "the QUIC addresses of a peer take no place on a node without QUIC":
    let switch = newTestSwitch()
    let peerId = newPeerId()
    let quicAddrs = (1 .. 8).mapIt(quicAddr(it))
    let tcpAddrs = @[tcpAddr(1), tcpAddr(2)]
    switch.peerStore[AddressBook][peerId] = quicAddrs & tcpAddrs
    let received = await switch.filteredConnect(quicAddrs & tcpAddrs)
    check:
      switch.directDialAddrs(peerId, acceptAll) == tcpAddrs
      received == tcpAddrs

    # The node can dial no address here, and the hole punch waits for the peer.
    switch.peerStore[AddressBook][peerId] = quicAddrs
    let onlyQuic = await switch.filteredConnect(quicAddrs)
    check:
      switch.directDialAddrs(peerId, acceptAll).len == 0
      onlyQuic == quicAddrs

  asyncTest "filteredConnect deduplicates repeated peer addresses":
    let switch = newQuicSwitch()
    let dup = tcpAddr(1)
    let received =
      await switch.filteredConnect(@[dup, dup, dup, quicAddr(1), quicAddr(1)])
    check received == @[quicAddr(1), dup]

  test "inbound and initiator DCUtR cooldowns block rapid repeat attempts from one peer":
    let service = DcutrService.new(inboundCooldown = 10.seconds)
    let peerA = newPeerId()
    let peerB = newPeerId()
    check:
      service.allowInboundAttempt(peerA)
      not service.allowInboundAttempt(peerA)
      service.allowInboundAttempt(peerB)
      service.allowInitiatorAttempt(peerA)
      not service.allowInitiatorAttempt(peerA)
      service.allowInitiatorAttempt(peerB)

  test "forgetPunchedAddrs removes ephemeral pinhole without clobbering prior outbound addr":
    let switch = newTestSwitch()
    let peerId = newPeerId()
    let existing = address("/ip4/93.184.216.34/tcp/4001")
    let ephemeral = address("/ip4/93.184.216.35/tcp/54321")
    switch.peerStore[AddressBook][peerId] = @[existing]
    let knownBefore =
      switch.peerStore[AddressBook][peerId].mapIt(it.stripPeerId()).toHashSet()
    switch.peerStore[AddressBook].markConnected(peerId, ephemeral)
    switch.peerStore[LastSeenOutboundBook][peerId] = Opt.some(existing)

    # A failed punch must not erase a prior valid LastSeenOutboundBook address.
    switch.forgetPunchedAddrs(peerId, @[ephemeral], knownBefore, Opt.some(existing))
    check:
      switch.peerStore[AddressBook][peerId] == @[existing]
      switch.peerStore[LastSeenOutboundBook][peerId] == Opt.some(existing)

    # A punch overwriting LastSeenOutboundBook restores the prior outbound route.
    let priorRelay = newPeerId().routeOver("/ip4/93.184.216.36/tcp/4001")
    switch.peerStore[LastSeenOutboundBook][peerId] = Opt.some(existing)
    switch.forgetPunchedAddrs(peerId, @[existing], knownBefore, Opt.some(priorRelay))
    check switch.peerStore[LastSeenOutboundBook][peerId] == Opt.some(priorRelay)

    # When the pinhole overwrote LastSeenOutboundBook and was the only addr, clean both.
    let peerOnlyPinhole = newPeerId()
    switch.peerStore[AddressBook].markConnected(peerOnlyPinhole, ephemeral)
    switch.peerStore[LastSeenOutboundBook][peerOnlyPinhole] = Opt.some(ephemeral)
    switch.forgetPunchedAddrs(
      peerOnlyPinhole, @[ephemeral], initHashSet[MultiAddress](), Opt.none(MultiAddress)
    )
    check:
      peerOnlyPinhole notin switch.peerStore[AddressBook].book
      peerOnlyPinhole notin switch.peerStore[LastSeenOutboundBook].book

  asyncTest "reconcileOnDisconnect does not mark an unidentified direct conn when relayed closes":
    let
      nodeA = newTestSwitch()
      nodeB = newTestSwitch()
    await allFutures(nodeA.start(), nodeB.start())
    defer:
      await allFutures(nodeA.stop(), nodeB.stop())
    let peerB = nodeB.peerInfo.peerId
    await nodeB.connect(nodeA.peerInfo.peerId, nodeA.peerInfo.addrs)

    let service = DcutrService.new(addressPolicy = acceptAll)
    service.pendingIdentifiedCount[peerB] = 1
    service.reconcileOnDisconnect(nodeA, peerB)
    check:
      not service.hasIdentifiedDirectConn(nodeA, peerB)
      peerB notin service.pendingIdentifiedCount

  asyncTest "connectDirectly waits for inbound on initiator and fails fast on undialable QUIC receiver":
    let nodeA = newTestSwitch()
    await nodeA.start()
    defer:
      await nodeA.stop()

    let service = DcutrService.new(connectTimeout = 500.milliseconds)
    # Initiator waits for Receiver's outbound dial even without QUIC transport.
    let initFut =
      service.connectDirectly(nodeA, newPeerId(), @[quicAddr(1)], dir = Direction.In)
    let initFinishedEarly = await initFut.join().withTimeout(150.milliseconds)
    check not initFinishedEarly
    await initFut.cancelAndWait()

    # Receiver cannot receive a DCUtR handshake over TCP accept and fails promptly.
    let recvFut =
      service.connectDirectly(nodeA, newPeerId(), @[quicAddr(1)], dir = Direction.Out)
    let recvFinishedEarly = await recvFut.join().withTimeout(150.milliseconds)
    check:
      recvFinishedEarly
      recvFut.completed()
      recvFut.value.isErr()
