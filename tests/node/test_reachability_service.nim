{.used.}

import std/[importutils, sequtils, sets, tables]
import
  chronos,
  results,
  testutils/unittests,
  libp2p/[connmanager, multiaddress, peerid, peerinfo, peerstore, switch],
  libp2p/protocols/connectivity/autonatv2/service as autonat_v2_service,
  libp2p/protocols/connectivity/relay/utils as relay_utils,
  libp2p/services/[autorelayservice, reachabilityobservers]
import
  logos_delivery/conf/kernel_conf,
  logos_delivery/waku/[
    waku,
    discovery/autonat_service,
    node/circuit_relay_hop,
    node/reachability_service,
    node/relay_reservations,
  ],
  ../testlib/[circuit_relay, common, futures, testasync, wakucore]

privateAccess(Waku)
privateAccess(AutoRelayService)
privateAccess(CircuitRelayHopService)
privateAccess(ConnManager)
privateAccess(DualAutonatService)
privateAccess(ReachabilityService)
privateAccess(RelayReservations)

type HeldAutoRelay = ref object of AutoRelayService
  ## An AutoRelay whose start lasts until `release`.
  release: AsyncEvent
  hasStarted: bool
  stoppedInStart: bool

method start(
    self: HeldAutoRelay, switch: Switch
) {.async: (raises: [CancelledError, LPError]).} =
  self.running = true
  await self.release.wait()
  self.hasStarted = true

method stop(self: HeldAutoRelay, switch: Switch) {.async: (raises: [CancelledError]).} =
  self.running = false
  self.stoppedInStart = not self.hasStarted

proc leftHandlers(switch: Switch): int =
  return switch.connManager.peerEvents[PeerEventKind.Left].len

proc force(reachability: ForceReachability): SetOptions =
  return proc(conf: var KernelConf) {.gcsafe, raises: [].} =
    conf.nodeConf.transport.forceReachability = Opt.some(reachability)

proc transportsAre(waku: Waku, reachability: NetworkReachability): bool =
  return waku.node.switch.transports.allIt(it.networkReachability == reachability)

procSuite "Reachability Service":
  asyncTest "AutoNAT selects between the hop server and AutoRelay":
    let waku = await newLoopbackWaku(client = true)
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let service = waku.reachabilityService

    await waku.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      service.autoRelayService.isRunning()
      not waku.circuitRelayHop.hopMounted
    check waku.transportsAre(NetworkReachability.NotReachable)

    # AutoNAT v1 has no confidence while its answers differ.
    await service.autonatService.autonatService.reachabilityObservers.notify(
      NetworkReachability.Unknown, Opt.none(float)
    )
    check:
      service.autoRelayService.isRunning()
      waku.node.nodeReachability == NetworkReachability.NotReachable

    await waku.notifyReachability(NetworkReachability.Reachable)
    checkUntilTimeout:
      not service.autoRelayService.isRunning()
      waku.circuitRelayHop.hopMounted
    check:
      waku.node.nodeReachability == NetworkReachability.Reachable
      waku.transportsAre(NetworkReachability.Reachable)

  asyncTest "without DCUtR the transports dial from a free port":
    let waku = await newLoopbackWaku(
      client = true,
      setOptions = proc(conf: var KernelConf) =
        conf.nodeConf.transport.dcutr = false,
    )
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])

    await waku.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      waku.reachabilityService.autoRelayService.isRunning()
    check waku.transportsAre(NetworkReachability.Unknown)

  asyncTest "AutoRelay does not run while the node takes a result":
    let waku = await newLoopbackWaku(client = true)
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let service = waku.reachabilityService
    var wasRunning: seq[bool]
    service.onReachability = proc(_: NetworkReachability) {.gcsafe, raises: [].} =
      wasRunning.add(service.autoRelayService.isRunning())

    await waku.notifyReachability(NetworkReachability.NotReachable)
    await waku.notifyReachability(NetworkReachability.Reachable)
    check wasRunning == @[false, false]

  asyncTest "a result of AutoNAT v2 has priority in a relay client":
    let waku = await newLoopbackWaku(client = true)
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let service = waku.reachabilityService
    let autonatV2 = service.autonatService.autonatV2Service.reachabilityObservers

    await waku.notifyReachability(NetworkReachability.NotReachable)
    await autonatV2.notify(NetworkReachability.Reachable, Opt.none(float))
    await waku.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      waku.circuitRelayHop.hopMounted
    check:
      not service.autoRelayService.isRunning()
      waku.node.nodeReachability == NetworkReachability.Reachable

  asyncTest "a restart forgets the last AutoNAT result":
    let waku = await newLoopbackWaku(client = true)
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let service = waku.reachabilityService
    await waku.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      service.autoRelayService.isRunning()

    await stopNodes(@[waku])
    check:
      not service.autoRelayService.isRunning()
      waku.node.nodeReachability == NetworkReachability.Unknown
      waku.transportsAre(NetworkReachability.Unknown)

    await startNodes(@[waku])
    await waku.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      service.autoRelayService.isRunning()

  asyncTest "a stop waits until the start of AutoRelay ends":
    let waku = await newLoopbackWaku(client = true)
    let service = waku.reachabilityService
    let autoRelay = HeldAutoRelay(release: newAsyncEvent())
    service.autoRelayService = autoRelay
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])

    let notified = waku.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      autoRelay.isRunning()
    let stopped = service.stop(waku.node.switch)
    # AutoNAT forgets its result, and then only AutoRelay keeps the stop open.
    checkUntilTimeout:
      service.autonatService.reachabilityObservers.lastReachability ==
        NetworkReachability.Unknown
    autoRelay.release.fire()
    let hasEnded = await allFutures(stopped, notified).withTimeout(FUTURE_TIMEOUT)
    check:
      hasEnded
      not autoRelay.stoppedInStart
      not autoRelay.isRunning()

  asyncTest "the next start works after a start that fails":
    let
      switch = newTestSwitch()
      autonat = DualAutonatService.new(rng())
      service = ReachabilityService.new(autonat)
      client = autonat.autonatV2Service.client
      codecs = client.codecs
    await switch.start()
    defer:
      await service.stop(switch)
      await switch.stop()

    let handlersBefore = switch.leftHandlers()
    # The switch refuses a protocol without a codec.
    client.codecs = @[]
    expect LPError:
      await service.start(switch)
    check:
      not service.started
      autonat.reachabilityObservers.len == 0
      switch.leftHandlers() == handlersBefore

    client.codecs = codecs
    await service.start(switch)
    check:
      service.started
      autonat.reachabilityObservers.len == 1
      switch.leftHandlers() == handlersBefore + 1

  asyncTest "the next start works after a cancelled start":
    let
      switch = newTestSwitch()
      autonat = DualAutonatService.new(rng())
      service = ReachabilityService.new(autonat)
      gate = newAsyncEvent()
    await switch.start()
    defer:
      gate.fire()
      await service.stop(switch)
      await switch.stop()

    # The start of AutoNAT waits for the first update of the addresses.
    var isHeld = false
    let holdOnce: AddressMapper = proc(
        addrs: seq[MultiAddress]
    ): Future[seq[MultiAddress]] {.async: (raises: [CancelledError]).} =
      if not isHeld:
        isHeld = true
        await gate.wait()
      return addrs
    switch.peerInfo.addressMappers.add(holdOnce)
    let handlersBefore = switch.leftHandlers()
    let starting = service.start(switch)
    checkUntilTimeout:
      isHeld
    await starting.cancelAndWait()
    check:
      starting.cancelled()
      not service.started
      autonat.reachabilityObservers.len == 0
      switch.leftHandlers() == handlersBefore

    await service.start(switch)
    check:
      service.started
      autonat.reachabilityObservers.len == 1
      switch.leftHandlers() == handlersBefore + 1

  asyncTest "a cancelled start with a forced reachability stops AutoRelay":
    let
      switch = newTestSwitch()
      autoRelay = HeldAutoRelay(release: newAsyncEvent())
      service = ReachabilityService.new(
        DualAutonatService.new(rng()),
        autoRelay,
        forceReachability = Opt.some(ForceReachability.Private),
      )
    await switch.start()
    defer:
      autoRelay.release.fire()
      await service.stop(switch)
      await switch.stop()

    let handlersBefore = switch.leftHandlers()
    let starting = service.start(switch)
    check autoRelay.isRunning()
    starting.cancelSoon()
    autoRelay.release.fire()
    let hasEnded = await allFutures(starting).withTimeout(FUTURE_TIMEOUT)
    check:
      hasEnded
      starting.cancelled()
      not autoRelay.isRunning()
      not autoRelay.stoppedInStart
      not service.started
      switch.leftHandlers() == handlersBefore

  asyncTest "an unreachable external address keeps hop and withdraws the Mix node":
    let waku = await newLoopbackWaku(externalAddress = true, client = true)
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let service = waku.reachabilityService

    await waku.notifyReachability(NetworkReachability.NotReachable)
    check:
      waku.node.nodeReachability == NetworkReachability.NotReachable
      service.externalUnreachableReported
      waku.circuitRelayHop.hopMounted
      not service.autoRelayService.isRunning()
      waku.transportsAre(NetworkReachability.Unknown)

    await waku.notifyReachability(NetworkReachability.Reachable)
    check:
      waku.node.nodeReachability == NetworkReachability.Reachable
      not service.externalUnreachableReported

  asyncTest "a connected relay that changes its hop server changes the reservation":
    let relay = await newLoopbackWaku()
    let client = await newLoopbackWaku(relay = false, client = true)
    await startNodes(@[relay, client])
    defer:
      await stopNodes(@[client, relay])
    client.reachabilityService.minAutoRelayRefreshInterval = ZeroDuration
    let autoRelay = client.reachabilityService.autoRelayService

    await client.connect(relay)
    await client.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      autoRelay.isRunning()
    check autoRelay.getAddresses().len == 0

    await relay.notifyReachability(NetworkReachability.Reachable)
    checkUntilTimeout:
      autoRelay.getAddresses().len > 0

    await relay.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      autoRelay.getAddresses().len == 0

  asyncTest "only a connected peer has a hop entry":
    let relay = await newLoopbackWaku(externalAddress = true)
    let waku = await newLoopbackWaku(client = true)
    await startNodes(@[relay, waku])
    defer:
      await stopNodes(@[waku, relay])
    let hopSupport = proc(peerId: PeerId): Opt[bool] =
      waku.reachabilityService.peerHopSupport.withValue(peerId, hasHop):
        return Opt.some(hasHop[])
      return Opt.none(bool)

    let stranger = newPeerId()
    waku.node.switch.peerStore[ProtoBook][stranger] = @[relay_utils.RelayV2HopCodec]
    check hopSupport(stranger).isNone()

    await waku.connect(relay)
    checkUntilTimeout:
      hopSupport(relay.peerId()) == Opt.some(true)
    await waku.node.switch.disconnect(relay.peerId())
    checkUntilTimeout:
      hopSupport(relay.peerId()).isNone()

  asyncTest "an early AutoRelay refresh runs after the minimum interval":
    const Interval = chronos.milliseconds(300)
    let waku = await newLoopbackWaku(client = true)
    await startNodes(@[waku])
    defer:
      await stopNodes(@[waku])
    let service = waku.reachabilityService
    var restarts: seq[Moment]
    service.minAutoRelayRefreshInterval = Interval
    service.onAutoRelayStopped = proc() {.gcsafe, raises: [].} =
      restarts.add(Moment.now())
    await waku.notifyReachability(NetworkReachability.NotReachable)
    checkUntilTimeout:
      service.autoRelayService.isRunning()

    let firstRequest = Moment.now()
    service.requestAutoRelayRefresh(waku.node.switch)
    checkUntilTimeout:
      restarts.len == 1
      service.autoRelayService.isRunning()
    for _ in 0 ..< 2:
      service.requestAutoRelayRefresh(waku.node.switch)
    checkUntilTimeout:
      restarts.len >= 2
      service.autoRelayService.isRunning()
    # The interval starts with the request, and a restart ends some time later.
    check restarts[1] - firstRequest >= Interval

  asyncTest "only an accepted relay without hop restarts AutoRelay":
    let hopRelay = await newLoopbackWaku(externalAddress = true)
    let decoy = await newLoopbackWaku(hop = false)
    let client = await newLoopbackWaku(hop = false, client = true)
    await startNodes(@[hopRelay, decoy, client])
    defer:
      await stopNodes(@[client, decoy, hopRelay])
    await client.connect(decoy)
    await client.reserveOn(hopRelay)
    let service = client.reachabilityService
    let onReservation = service.autoRelayService.onReservation

    proc relayedBy(peer: Waku): seq[MultiAddress] =
      return @[peer.peerId().routeOver("/ip4/192.0.2.1/tcp/4001")]

    onReservation(hopRelay.relayedBy() & decoy.relayedBy())
    check:
      client.reservations.authorizedStopPeers == [hopRelay.peerId()].toHashSet()
      service.nextAutoRelayRefresh == Moment()

    service.peerHopSupport.clear()
    client.node.switch.peerStore[ProtoBook][hopRelay.peerId()] = @[]
    check service.nextAutoRelayRefresh == Moment()
    onReservation(hopRelay.relayedBy())
    check:
      client.reservations.authorizedStopPeers.len == 0
      service.nextAutoRelayRefresh > Moment.now()

  asyncTest "a forced reachability replaces AutoNAT":
    let publicWaku =
      await newLoopbackWaku(client = true, setOptions = force(ForceReachability.Public))
    let privateWaku = await newLoopbackWaku(
      externalAddress = true,
      client = true,
      setOptions = force(ForceReachability.Private),
    )
    await startNodes(@[publicWaku, privateWaku])
    defer:
      await stopNodes(@[privateWaku, publicWaku])

    checkUntilTimeout:
      publicWaku.circuitRelayHop.hopMounted
      privateWaku.reachabilityService.autoRelayService.isRunning()
    check:
      publicWaku.node.nodeReachability == NetworkReachability.Reachable
      publicWaku.reachabilityService.statusHandler.isNil()
      not publicWaku.reachabilityService.autoRelayService.isRunning()
      privateWaku.node.nodeReachability == NetworkReachability.NotReachable
      privateWaku.reachabilityService.statusHandler.isNil()
      not privateWaku.circuitRelayHop.hopMounted
