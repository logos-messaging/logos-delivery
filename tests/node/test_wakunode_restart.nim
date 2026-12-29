{.used.}

import std/[importutils, net, os, tables]
import testutils/unittests, chronos, results
import libp2p/switch
import libp2p/crypto/crypto
import libp2p/protocols/connectivity/autonat/service

import
  logos_delivery/waku/[
    waku_node,
    waku_core,
    waku_relay/protocol,
    waku_filter_v2/client,
    discovery/autonat_service,
    rln/rln_plugin,
    rln/types as rln_types,
    waku_store/resume,
    node/health_monitor/online_monitor,
    net/net_config,
    node/peer_manager,
    node/subscription_manager,
  ]
import ../testlib/[wakucore, wakunode, testasync]

type BlockingStartService = ref object of Service
  entered: AsyncEvent
  release: AsyncEvent
  blockOnce: bool
  inStart: bool
  stoppedWhileStarting: bool

method start*(
    s: BlockingStartService, switch: Switch
) {.async: (raises: [CancelledError, LPError]).} =
  if s.blockOnce:
    s.blockOnce = false
    s.inStart = true
    defer:
      s.inStart = false
    s.entered.fire()
    await s.release.wait()

method stop*(
    s: BlockingStartService, switch: Switch
) {.async: (raises: [CancelledError]).} =
  if s.inStart:
    s.stoppedWhileStarting = true
  s.release.fire()

suite "WakuNode - restart (#3979)":
  asyncTest "start -> stop -> start re-opens the listener promptly":
    ## A restart must not block on the relay-reconnect backoff.
    let
      node1 = newTestWakuNode(generateSecp256k1Key())
      node2 = newTestWakuNode(generateSecp256k1Key())

    (await node1.mountRelay()).isOkOr:
      raiseAssert "mountRelay node1: " & error
    (await node2.mountRelay()).isOkOr:
      raiseAssert "mountRelay node2: " & error

    await allFutures(node1.start(), node2.start())

    # node1 learns node2 as a relay peer, so a restart triggers reconnectRelayPeers.
    await node1.connectToNodes(@[node2.peerInfo.toRemotePeerInfo()])

    await node1.stop()

    # The restart must complete promptly and yield a usable, listening node.
    let startFut = node1.start()
    let restarted = await startFut.withTimeout(20.seconds)
    if not restarted:
      await startFut.cancelAndWait()

    check:
      restarted
      node1.started
      node1.switch.peerInfo.listenAddrs.len > 0

    await allFutures(node1.stop(), node2.stop())

  asyncTest "restart rebinds ephemeral port keeps one filter handler and clears stopped unsubscribe":
    privateAccess(WakuFilterClient)
    privateAccess(SubscriptionManager)
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      bindIp = parseIpAddress("127.0.0.1"),
      bindPort = Port(0),
      quicEnabled = false,
    )
    await node.mountFilterClient()
    await node.start()
    defer:
      await node.stop()

    let firstPorts = getPorts(node.switch.peerInfo.listenAddrs).valueOr:
      raiseAssert error
    require firstPorts.tcpPort.isSome()
    let firstTcpPort = firstPorts.tcpPort.get()
    check node.wakuFilterClient.pushHandlers.len == 1

    # Seed an edge filter shard state, stop the node, then unsubscribe while stopped.
    let subRes =
      node.subscriptionManager.subscribe(DefaultPubsubTopic, DefaultContentTopic)
    require subRes.isOk()
    node.subscriptionManager.edgeFilterSubStates[DefaultPubsubTopic] =
      EdgeFilterSubState()

    await node.stopTransport()

    let unsubRes =
      node.subscriptionManager.unsubscribe(DefaultPubsubTopic, DefaultContentTopic)
    check:
      unsubRes.isOk()
      DefaultPubsubTopic notin node.subscriptionManager.edgeFilterSubStates

    # Occupy the previous ephemeral port so restart only succeeds by rebinding Port(0).
    let occupier = createStreamServer(initTAddress("127.0.0.1", firstTcpPort))
    defer:
      await occupier.closeWait()

    await node.start()
    let secondPorts = getPorts(node.switch.peerInfo.listenAddrs).valueOr:
      raiseAssert error
    require secondPorts.tcpPort.isSome()
    check:
      node.started
      secondPorts.tcpPort.get() != firstTcpPort
      node.wakuFilterClient.pushHandlers.len == 1

  asyncTest "stopTransport pauses RLN plugin and start resumes while stop frees it once":
    var
      pauseCalls = 0
      resumeCalls = 0
      stopCalls = 0

    let node = newTestWakuNode(
      generateSecp256k1Key(),
      bindIp = parseIpAddress("127.0.0.1"),
      bindPort = Port(0),
      quicEnabled = false,
    )
    node.rlnPlugin = Opt.some(
      RlnPlugin(
        name: "stub",
        pause: proc(): Future[void] {.async: (raises: [CancelledError]).} =
          pauseCalls.inc(),
        resume: proc() {.gcsafe, raises: [].} =
          resumeCalls.inc(),
        stop: proc(): Future[void] {.async.} =
          stopCalls.inc(),
      )
    )
    node.rlnMountedFromConf = true

    await node.start()
    check:
      pauseCalls == 0
      resumeCalls == 1
      stopCalls == 0

    await node.stopTransport()
    check:
      pauseCalls == 1
      resumeCalls == 1
      stopCalls == 0

    await node.stopTransport()
    check:
      pauseCalls == 1
      resumeCalls == 1
      stopCalls == 0

    await node.start()
    check:
      pauseCalls == 1
      resumeCalls == 2
      stopCalls == 0

    await node.stop()
    check:
      pauseCalls == 2
      stopCalls == 1
      node.rlnPlugin.isNone()

    await node.stop()
    check:
      pauseCalls == 2
      stopCalls == 1
      node.rlnPlugin.isNone()

  asyncTest "stopEdgeFilterLoops tolerates concurrent unsubscribe while cancelling pending":
    privateAccess(SubscriptionManager)
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      bindIp = parseIpAddress("127.0.0.1"),
      bindPort = Port(0),
      quicEnabled = false,
    )
    await node.mountFilterClient()
    await node.start()
    defer:
      await node.stop()

    let subRes =
      node.subscriptionManager.subscribe(DefaultPubsubTopic, DefaultContentTopic)
    require subRes.isOk()

    let blocker = newAsyncEvent()
    proc pendingOp() {.async: (raises: [CancelledError]).} =
      try:
        await blocker.wait()
      finally:
        # Unsubscribe the shard while stopEdgeFilterLoops is awaiting cancelAndWait.
        let unsubRes =
          node.subscriptionManager.unsubscribe(DefaultPubsubTopic, DefaultContentTopic)
        check unsubRes.isOk()

    var state = EdgeFilterSubState()
    state.pending.add(pendingOp())
    node.subscriptionManager.edgeFilterSubStates[DefaultPubsubTopic] = state

    await node.subscriptionManager.stopEdgeFilterLoops()
    check DefaultPubsubTopic notin node.subscriptionManager.edgeFilterSubStates

  asyncTest "reentrant WakuNode stop frees RLN plugin only once":
    var stopCalls = 0
    let stopEntered = newAsyncEvent()
    let stopRelease = newAsyncEvent()

    let node = newTestWakuNode(
      generateSecp256k1Key(),
      bindIp = parseIpAddress("127.0.0.1"),
      bindPort = Port(0),
      quicEnabled = false,
    )
    let stopHook = proc(): Future[void] {.async.} =
      stopCalls.inc()
      stopEntered.fire()
      await stopRelease.wait()
    node.rlnPlugin = Opt.some(RlnPlugin(name: "stub", stop: stopHook))
    node.rlnMountedFromConf = true

    let stop1 = node.stop()
    let stopReached = await stopEntered.wait().withTimeout(chronos.seconds(2))
    check stopReached
    let stop2 = node.stop()
    stopRelease.fire()
    await allFutures(stop1, stop2)
    check:
      stopCalls == 1
      node.rlnPlugin.isNone()

  asyncTest "stopOnlineMonitor clears online state and notifies observers":
    let
      node1 = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
      node2 = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    await allFutures(node1.start(), node2.start())
    defer:
      await allFutures(node1.stop(), node2.stop())

    await node1.connectToNodes(@[node2.peerInfo.toRemotePeerInfo()])

    let monitor = OnlineMonitor.init(@[])
    monitor.setPeerStoreToOnlineMonitor(node1.switch.peerStore)
    var states: seq[bool]
    monitor.addOnlineStateObserver(
      proc(online: bool) {.gcsafe, raises: [].} =
        states.add(online)
    )
    monitor.startOnlineMonitor()

    checkUntilTimeout:
      monitor.amIOnline()

    await monitor.stopOnlineMonitor()
    check:
      not monitor.amIOnline()
      states.len >= 2
      states[0] == true
      states[^1] == false

  asyncTest "remounting RLN after stop replaces validation without duplicate validators":
    privateAccess(WakuRelay)
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      bindIp = parseIpAddress("127.0.0.1"),
      bindPort = Port(0),
      quicEnabled = false,
    )
    let relayRes = await node.mountRelay()
    require relayRes.isOk()

    var plugin1Alive = true
    var plugin1Calls = 0
    var plugin2Calls = 0
    let plugin1 = RlnPlugin(
      name: "rln-1",
      validateProof: proc(
          msg: WakuMessage
      ): Future[Result[rln_types.ValidationResult, RlnError]] {.async.} =
        plugin1Calls.inc()
        if plugin1Alive:
          return ok(rln_types.ValidationResult(verdict: ProofVerdict.Valid))
        return ok(rln_types.ValidationResult(verdict: ProofVerdict.Invalid)),
      stop: proc(): Future[void] {.async.} =
        plugin1Alive = false,
    )
    let plugin2 = RlnPlugin(
      name: "rln-2",
      validateProof: proc(
          msg: WakuMessage
      ): Future[Result[rln_types.ValidationResult, RlnError]] {.async.} =
        plugin2Calls.inc()
        return ok(rln_types.ValidationResult(verdict: ProofVerdict.Valid)),
    )

    node.mountRln(plugin1, RlnCommonConf(disableValidation: false))
    await node.start()
    let msg = fakeWakuMessage()
    let firstValid = await node.wakuRelay.validateMessage(DefaultPubsubTopic, msg)
    check:
      firstValid.isOk()
      plugin1Calls == 1

    await node.stop()
    check:
      not plugin1Alive
      node.rlnPlugin.isSome()

    node.mountRln(plugin2, RlnCommonConf(disableValidation: false))
    await node.start()
    defer:
      await node.stop()
    let secondValid = await node.wakuRelay.validateMessage(DefaultPubsubTopic, msg)
    check:
      node.wakuRelay.wakuValidators.len == 1
      secondValid.isOk()
      plugin1Calls == 1
      plugin2Calls == 1

  asyncTest "cancelling WakuNode start during Switch start stops AutonatService and clears acceptFuts":
    privateAccess(Switch)
    privateAccess(AutonatService)
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      bindIp = parseIpAddress("127.0.0.1"),
      bindPort = Port(0),
      quicEnabled = false,
    )
    let autonat = getAutonatService(crypto.newRng())
    let blocker = BlockingStartService(
      entered: newAsyncEvent(), release: newAsyncEvent(), blockOnce: true
    )
    node.switch.services.add(Service(autonat))
    node.switch.services.add(Service(blocker))

    let startFut = node.start()
    let reached = await blocker.entered.wait().withTimeout(chronos.seconds(2))
    check reached
    startFut.cancelSoon()
    await sleepAsync(chronos.milliseconds(20))
    check not blocker.stoppedWhileStarting
    blocker.release.fire()
    let cancelDone = await allFutures(startFut).withTimeout(chronos.seconds(5))
    check:
      cancelDone
      startFut.cancelled()
      not blocker.stoppedWhileStarting
      autonat.scheduleHandle.isNil()
      node.switch.acceptFuts.len == 0
      not node.started

    await node.start()
    await node.stop()
    check:
      autonat.scheduleHandle.isNil()
      node.switch.acceptFuts.len == 0

  asyncTest "StoreResume start returns promptly after stopWait closes storage":
    privateAccess(StoreResume)
    defer:
      for path in ["lastonline.db", "lastonline.db-wal", "lastonline.db-shm"]:
        if fileExists(path):
          removeFile(path)
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      bindIp = parseIpAddress("127.0.0.1"),
      bindPort = Port(0),
      quicEnabled = false,
    )
    let resume = StoreResume.new(node.peerManager, nil, nil).expect("new store resume")
    await resume.stopWait()
    let restarted = await resume.start().withTimeout(chronos.seconds(2))
    check:
      restarted
      resume.handle.isNil()
