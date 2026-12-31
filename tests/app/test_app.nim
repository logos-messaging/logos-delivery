{.used.}

import
  std/[json, net, os, sequtils, strutils],
  testutils/unittests,
  chronicles,
  chronos,
  libp2p/[address_manager, crypto/crypto, crypto/secp, multiaddress, peerinfo, switch],
  libp2p/services/natservice,
  libp2p/protocols/connectivity/autonat/service,
  tests/testlib/[wakucore, wakunode, resolved_conf],
  logos_delivery/conf/kernel_conf

include logos_delivery/waku/waku, logos_delivery/waku/common/enr/typed_record

suite "Node app - Waku":
  test "compilation version should be reported":
    ## Given
    let conf = defaultTestKernelConf().resolveAll().get()

    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    ## When
    let version = waku.stateInfo.getNodeInfoItem(NodeInfoId.Version)

    ## Then
    check:
      version == git_version

  test "max message size should be reported from node info":
    ## Given
    let conf = defaultTestKernelConf().resolveAll().get()

    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    ## When
    let maxMessageSize = waku.stateInfo.getNodeInfoItem(NodeInfoId.MaxMessageSize)

    ## Then
    check:
      maxMessageSize == $conf.networkConf.maxMessageSizeBytes

  test "store nodes should be reported from node info":
    ## Given
    var conf = defaultTestKernelConf().resolveAll().get()
    conf.networkConf.storeNodes = @[
      "/dns4/store-01.example.com/tcp/30303/p2p/16Uiu2HAmAUdrQ3uwzuE4Gy4D56hX6uLKEeerJAnhKEHZ3DxF1EfT"
    ]

    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    ## When
    let storeNodes = waku.stateInfo.getNodeInfoItem(NodeInfoId.StoreNodes)

    ## Then
    check:
      parseJson(storeNodes).to(seq[string]) == conf.networkConf.storeNodes

  test "store nodes should be an empty list without a preset":
    ## Given
    let conf = defaultTestKernelConf().resolveAll().get()

    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    ## When
    let storeNodes = waku.stateInfo.getNodeInfoItem(NodeInfoId.StoreNodes)

    ## Then
    check:
      storeNodes == "[]"

  test "store nodes should include the storenode":
    ## The node also queries `storenode`, so a consumer that reads this list
    ## must see it.
    ## Given
    var conf = defaultTestKernelConf().resolveAll().get()
    conf.networkConf.storeNodes = @[
      "/dns4/store-01.example.com/tcp/30303/p2p/16Uiu2HAmAUdrQ3uwzuE4Gy4D56hX6uLKEeerJAnhKEHZ3DxF1EfT"
    ]
    conf.protocolsConf.store.storeNode =
      "/dns4/store-02.example.com/tcp/30303/p2p/16Uiu2HAm9aDJPkhGxc2SFcEACTFdZ91Q5TJjp76qZEhq9iF59x7R"

    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    ## When
    let storeNodes = waku.stateInfo.getNodeInfoItem(NodeInfoId.StoreNodes)

    ## Then
    check:
      parseJson(storeNodes).to(seq[string]) ==
        conf.networkConf.storeNodes & conf.protocolsConf.store.storeNode

  test "store nodes should list a storenode from the preset once":
    ## A user can set one of the preset's store nodes as `storenode`.
    ## Given
    var conf = defaultTestKernelConf().resolveAll().get()
    conf.networkConf.storeNodes = @[
      "/dns4/store-01.example.com/tcp/30303/p2p/16Uiu2HAmAUdrQ3uwzuE4Gy4D56hX6uLKEeerJAnhKEHZ3DxF1EfT",
      "/dns4/store-02.example.com/tcp/30303/p2p/16Uiu2HAm9aDJPkhGxc2SFcEACTFdZ91Q5TJjp76qZEhq9iF59x7R",
    ]
    conf.protocolsConf.store.storeNode = conf.networkConf.storeNodes[1]

    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    ## When
    let storeNodes = waku.stateInfo.getNodeInfoItem(NodeInfoId.StoreNodes)

    ## Then
    check:
      parseJson(storeNodes).to(seq[string]) == conf.networkConf.storeNodes

  test "is running should follow start and stop":
    ## Given
    let conf = defaultTestKernelConf().resolveAll().get()

    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    ## When
    let beforeStart = waku.stateInfo.getNodeInfoItem(NodeInfoId.IsRunning)
    (waitFor waku.start()).isOkOr:
      raiseAssert error
    let afterStart = waku.stateInfo.getNodeInfoItem(NodeInfoId.IsRunning)
    (waitFor waku.stop()).isOkOr:
      raiseAssert error
    let afterStop = waku.stateInfo.getNodeInfoItem(NodeInfoId.IsRunning)

    ## Then
    check:
      beforeStart == "false"
      afterStart == "true"
      afterStop == "false"

suite "Node app - Waku initialization":
  test "peer persistence setup should be successfully mounted":
    ## Given
    var conf = defaultTestKernelConf().resolveAll().get()
    conf.nodeConf.peerManager.peerPersistence = true

    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    check:
      not waku.node.peerManager.storage.isNil()

  test "node setup is successful with default configuration":
    ## Given
    var conf = defaultTestKernelConf().resolveAll().get()

    ## When
    var waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    (waitFor waku.start()).isOkOr:
      raiseAssert error

    ## Then
    let node = waku.node
    check:
      not node.isNil()
      node.wakuArchive.isNil()
      node.wakuStore.isNil()
      not node.wakuStoreClient.isNil()
      not node.wakuRendezvous.isNil()

    ## Cleanup
    (waitFor waku.stop()).isOkOr:
      raiseAssert error

  test "production service composition carries NATService":
    ## The test runs the full path from conf to switch services.
    ## The autonat append must keep NATService in switch.services.
    var conf = defaultTestKernelConf()
    conf.nodeConf.transport.nat = parseNatStrategy("upnp").expect("upnp")
    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error
    let services = waku.node.switch.services
    check:
      services.filterIt(it of NATService).len == 1

  test "ext-multiaddr-only leaves automatic NAT port mapping off":
    ## libp2p runs the mappers even with an explicit list, so the factory configures none.
    var conf = defaultTestKernelConf()
    conf.nodeConf.transport.extMultiAddrs = @["/ip4/203.0.113.44/tcp/60123"]
    conf.nodeConf.transport.extMultiAddrsOnly = true
    conf.nodeConf.transport.nat = parseNatStrategy("upnp").expect("upnp")
    let waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error
    check waku.node.switch.services.filterIt(it of NATService).len == 0

  test "a node that serves no protocol runs neither NAT port mapping nor AutoNAT":
    var edge = defaultTestKernelConf()
    edge.protocolsConf = ProtocolsConf.edge()
    edge.nodeConf.transport.nat = parseNatStrategy("upnp").expect("upnp")
    let edgeWaku = (waitFor Waku.new(edge)).valueOr:
      raiseAssert error
    var core = defaultTestKernelConf()
    core.nodeConf.transport.nat = parseNatStrategy("upnp").expect("upnp")
    let coreWaku = (waitFor Waku.new(core)).valueOr:
      raiseAssert error
    check:
      edgeWaku.node.switch.services.filterIt(it of NATService).len == 0
      edgeWaku.node.switch.services.filterIt(it of AutonatService).len == 0
      coreWaku.node.switch.services.filterIt(it of AutonatService).len == 1

  test "a post-start commit reaches the ENR through the production hook":
    ## Deleting the onCommittedAddresses callback fails this.
    ## So does setting it after the first refresh.
    var conf = defaultTestKernelConf().resolveAll().get()
    var waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error
    (waitFor waku.start()).isOkOr:
      raiseAssert error

    let extra = MultiAddress.init("/ip4/203.0.113.55/tcp/60555").get()
    let mapper = proc(
        addrs: seq[MultiAddress]
    ): Future[seq[MultiAddress]] {.gcsafe, async: (raises: [CancelledError]).} =
      return addrs & @[extra]
    waku.node.switch.addressManager.addMapper(mapper, AddrSource.Upnp)
    let fieldBefore = waku.node.enr.tryGet(MultiaddrEnrField, seq[byte])
    waitFor waku.node.switch.refreshAddresses()

    let fieldAfter = waku.node.enr.tryGet(MultiaddrEnrField, seq[byte])
    check:
      extra in waku.node.announcedAddresses
      fieldAfter.isSome()
      fieldAfter != fieldBefore

    (waitFor waku.stop()).isOkOr:
      raiseAssert error

  test "app properly handles dynamic port configuration":
    ## Given
    var conf = defaultTestKernelConf().resolveAll().get()
    conf.nodeConf.transport.tcpPort = Port(0)

    ## When
    var waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    (waitFor waku.start()).isOkOr:
      raiseAssert error

    ## Then
    let
      node = waku.node
      typedNodeEnr = node.enr.toTyped()

    assert typedNodeEnr.isOk(), $typedNodeEnr.error
    let tcpPort = typedNodeEnr.value.tcp()
    assert tcpPort.isSome()
    check tcpPort.get() != 0

    check:
      # Waku started properly
      not node.isNil()
      node.wakuArchive.isNil()
      node.wakuStore.isNil()
      not node.wakuStoreClient.isNil()
      not node.wakuRendezvous.isNil()

      # DS structures are updated with dynamic ports
      typedNodeEnr.get().tcp.get() != 0
      typedNodeEnr.get().tcp.get() == node.ports.tcp

    ## Cleanup
    (waitFor waku.stop()).isOkOr:
      raiseAssert error

  test "an invalid config is rejected before logging is set up":
    var conf = defaultTestKernelConf()
    conf.nodeConf.subscriptions.shards = @[7'u16]
    conf.nodeConf.log.output = "/nonexistent-dir/node.log"
    let res = waitFor Waku.new(conf)
    check "invalid kernel config" in res.errorOr("")

  test "explicit port=0 triggers auto-bind across all services":
    var kernelConf = defaultTestKernelConf()
    kernelConf.nodeConf.transport.tcpPort = Port(0)
    kernelConf.networkConf.discovery.discv5 = true
    kernelConf.nodeConf.discovery.discv5UdpPort = Port(0)
    kernelConf.nodeConf.metrics = Opt.some(
      MetricsServerConf(httpAddress: parseIpAddress("127.0.0.1"), httpPort: Port(0))
    )
    kernelConf.nodeConf.transport.websocket = Opt.some(WebSocketConf(port: Port(0)))

    var conf = kernelConf.resolveAll().valueOr:
      raiseAssert error

    check:
      conf.nodeConf.transport.endpointConf().get().p2pTcpPort == Port(0)
      conf.discv5Conf().get().get().udpPort == Port(0)
      conf.nodeConf.metrics.get().httpPort == Port(0)
      conf.nodeConf.transport.websocket.get().port == Port(0)

    var waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error
    defer:
      (waitFor waku.stop()).isOkOr:
        raiseAssert error

    (waitFor waku.start()).isOkOr:
      raiseAssert error

    let portsJson = waku.stateInfo.getNodeInfoItem(NodeInfoId.BoundPorts)
    let parsed = parseJson(portsJson)

    check:
      parsed.kind == JObject
      parsed["tcp"].getInt() != 0
      parsed["webSocket"].getInt() != 0
      parsed["discv5Udp"].getInt() != 0
      parsed["metrics"].getInt() != 0
      # The bound ports live in the node; the config stays as given.
      waku.conf.nodeConf.transport.tcpPort == Port(0)
      waku.conf.nodeConf.discovery.discv5UdpPort == Port(0)
      waku.conf.nodeConf.metrics.get().httpPort == Port(0)
      waku.conf.nodeConf.transport.websocket.get().port == Port(0)

  test "a restart binds the metrics server port again":
    var kernelConf = defaultTestKernelConf()
    kernelConf.nodeConf.transport.tcpPort = Port(0)
    kernelConf.nodeConf.metrics = Opt.some(
      MetricsServerConf(httpAddress: parseIpAddress("127.0.0.1"), httpPort: Port(0))
    )

    let conf = kernelConf.resolveAll().valueOr:
      raiseAssert error

    var waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    (waitFor waku.start()).isOkOr:
      raiseAssert error
    let port = waku.node.ports.metrics
    (waitFor waku.stop()).isOkOr:
      raiseAssert error

    check:
      port != 0
      (waitFor waku.start()).isOk()
      not waku.metricsServer.isNil()
      waku.node.ports.metrics == port
      (waitFor waku.stop()).isOk()
      not waku.node.started

  test "a start that fails after the node starts stops the node":
    # Take the metrics port, so the metrics server fails to start.
    let taken = createStreamServer(initTAddress("127.0.0.1:0"))
    let takenPort = taken.localAddress().port

    var kernelConf = defaultTestKernelConf()
    kernelConf.nodeConf.transport.tcpPort = Port(0)
    kernelConf.nodeConf.metrics = Opt.some(
      MetricsServerConf(httpAddress: parseIpAddress("127.0.0.1"), httpPort: takenPort)
    )

    let conf = kernelConf.resolveAll().valueOr:
      raiseAssert error

    var waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error

    check:
      (waitFor waku.start()).isErr()
      not waku.node.started

    # The port is free again, so the next start starts the node and the metrics server.
    waitFor taken.closeWait()
    check:
      (waitFor waku.start()).isOk()
      not waku.metricsServer.isNil()
      (waitFor waku.stop()).isOk()

  test "a metrics server that fails to start leaves no thread":
    proc threadCount(): int =
      # The includes at the top of this file leave `raises: []` pushed.
      var count = 0
      try:
        for _ in walkDir("/proc/self/task"):
          inc count
      except OSError:
        raiseAssert "cannot list /proc/self/task: " & getCurrentExceptionMsg()
      return count

    when defined(linux):
      let taken = createStreamServer(initTAddress("127.0.0.1:0"))
      let takenPort = taken.localAddress().port
      let before = threadCount()

      let res = waitFor startMetricsServerAndLogging(
        MetricsServerConf(httpAddress: parseIpAddress("127.0.0.1"), httpPort: takenPort)
      )
      # The kernel lists a joined thread for a short time after the join.
      for _ in 0 ..< 100:
        if threadCount() <= before:
          break
        sleep(10)
      check:
        res.isErr()
        threadCount() <= before # an older thread can end meanwhile

      waitFor taken.closeWait()
    else:
      skip()

  test "QUIC port=0 auto-binds and advertises the real port":
    var kernelConf = defaultTestKernelConf()
    kernelConf.nodeConf.transport.address = parseIpAddress("127.0.0.1")
    kernelConf.nodeConf.transport.tcpPort = Port(0)
    kernelConf.nodeConf.transport.quic = true
    kernelConf.nodeConf.transport.quicPort = Opt.some(Port(0))

    let conf = kernelConf.resolveAll().valueOr:
      raiseAssert error
    check conf.nodeConf.transport.quicConf().get().port == Port(0)

    var waku = (waitFor Waku.new(conf)).valueOr:
      raiseAssert error
    defer:
      (waitFor waku.stop()).isOkOr:
        raiseAssert error

    (waitFor waku.start()).isOkOr:
      raiseAssert error

    let parsed = parseJson(waku.stateInfo.getNodeInfoItem(NodeInfoId.BoundPorts))
    check:
      parsed["quic"].getInt() != 0
      waku.conf.nodeConf.transport.quicPort.get() == Port(0)

    let quicAddrs = waku.node.announcedAddresses.filterIt("/quic-v1" in $it)
    check:
      quicAddrs.len >= 1
      quicAddrs.allIt("/udp/0/quic-v1" notin $it)
