import libp2p/crypto/rng
{.used.}

import
  std/[sequtils, algorithm, net],
  results,
  chronos,
  testutils/unittests,
  libp2p/crypto/crypto as libp2p_keys,
  eth/common/keys as eth_keys,
  eth/p2p/discoveryv5/enr as ethEnr,
  libp2p/crypto/secp,
  brokers/broker_context

import
  logos_delivery/waku/[
    waku_core/codecs,
    waku_enr,
    discovery/waku_discv5,
    discovery/discv5_peer_discovery,
    net/auto_port,
    waku_enr/capabilities,
    factory/conf_builder/conf_builder,
    waku,
    waku_node,
    node/peer_manager,
    node/enr_addresses,
  ],
  ../testlib/[wakucore, testasync, futures, wakunode, testutils],
  ../waku_enr/utils,
  ./utils as discv5_utils

proc ignoreDatagram(
    transp: DatagramTransport, raddr: TransportAddress
): Future[void] {.async: (raises: []).} =
  discard

suite "Waku Discovery v5":
  const validEnr =
    "enr:-K64QGAvsATunmvMT5c3LFjKS0tG39zlQ1195Z2pWu6RoB5fWP3EXz9QPlRXN" &
    "wOtDoRLgm4bATUB53AC8uml-ZtUE_kBgmlkgnY0gmlwhApkZgOKbXVsdGlhZGRyc4" &
    "CCcnOTAAAIAAAAAQACAAMABAAFAAYAB4lzZWNwMjU2azGhAwG-CMmXpAPj84f6dCt" &
    "MZ6xVYOa6bdmgAiKYG6LKGQlbg3RjcILqYIV3YWt1MgE"

  let
    rng = eth_keys.newRng()
    pk1 = eth_keys.PrivateKey.random(eth_keys.newRng()[])
    pk2 = eth_keys.PrivateKey.random(eth_keys.newRng()[])

  suite "shardingPredicate":
    var
      recordCluster21 {.threadvar.}: Record
      recordCluster22Indices1 {.threadvar.}: Record
      recordCluster22Indices2 {.threadvar.}: Record

    asyncSetup:
      recordCluster21 = block:
        let
          enrSeqNum = 1u64
          enrPrivKey = generatesecp256k1key()

        let
          clusterId: uint16 = 21
          shardIds: seq[uint16] = @[1u16, 2u16, 5u16, 7u16, 9u16, 11u16]

        let shardsTopics =
          RelayShards.init(clusterId, shardIds).expect("Valid shardIds")

        var builder = EnrBuilder.init(enrPrivKey, seqNum = enrSeqNum)
        require builder.withWakuRelaySharding(shardsTopics).isOk()
        builder.withWakuCapabilities(Capabilities.Relay)

        let recordRes = builder.build()
        require recordRes.isOk()
        recordRes.tryGet()

      recordCluster22Indices1 = block:
        let
          enrSeqNum = 1u64
          enrPrivKey = generatesecp256k1key()

        let
          clusterId: uint16 = 22
          shardIds: seq[uint16] = @[2u16, 4u16, 5u16, 8u16, 10u16, 12u16]

        let shardsTopics =
          RelayShards.init(clusterId, shardIds).expect("Valid shardIds")

        var builder = EnrBuilder.init(enrPrivKey, seqNum = enrSeqNum)
        require builder.withWakuRelaySharding(shardsTopics).isOk()
        builder.withWakuCapabilities(Capabilities.Relay)

        let recordRes = builder.build()
        require recordRes.isOk()
        recordRes.tryGet()

      recordCluster22Indices2 = block:
        let
          enrSeqNum = 1u64
          enrPrivKey = generatesecp256k1key()

        let
          clusterId: uint16 = 22
          shardIds: seq[uint16] = @[1u16, 3u16, 6u16, 7u16, 9u16, 11u16]

        let shardsTopics =
          RelayShards.init(clusterId, shardIds).expect("Valid shardIds")

        var builder = EnrBuilder.init(enrPrivKey, seqNum = enrSeqNum)
        require builder.withWakuRelaySharding(shardsTopics).isOk()
        builder.withWakuCapabilities(Capabilities.Relay)

        let recordRes = builder.build()
        require recordRes.isOk()
        recordRes.tryGet()

    asyncTest "filter peer per contained shard":
      # When
      let predicateCluster21Op = shardingPredicate(recordCluster21)
      require predicateCluster21Op.isSome()
      let predicateCluster21 = predicateCluster21Op.get()

      let predicateCluster22Op = shardingPredicate(recordCluster22Indices1)
      require predicateCluster22Op.isSome()
      let predicateCluster22 = predicateCluster22Op.get()

      # Then
      check:
        predicateCluster21(recordCluster21) == true
        predicateCluster21(recordCluster22Indices1) == false
        predicateCluster21(recordCluster22Indices2) == false
        predicateCluster22(recordCluster21) == false
        predicateCluster22(recordCluster22Indices1) == true
        predicateCluster22(recordCluster22Indices2) == false

    asyncTest "filter peer per bootnode":
      let
        enrRelay = Record
          .init(
            1,
            pk2,
            extraFields = [
              toFieldPair("waku2", @[1.byte]),
              toFieldPair("rs", @[0.byte, 1.byte, 1.byte, 0.byte, 1.byte]),
            ],
          )
          .value()
        enrNoCapabilities = Record
          .init(
            1,
            pk1,
            extraFields = [toFieldPair("rs", @[0.byte, 0.byte, 1.byte, 0.byte, 0.byte])],
          )
          .value()
        predicateNoCapabilities =
          shardingPredicate(enrNoCapabilities, @[enrNoCapabilities]).get()
        predicateNoCapabilitiesWithBoth =
          shardingPredicate(enrNoCapabilities, @[enrNoCapabilities, enrRelay]).get()

      check:
        predicateNoCapabilities(enrNoCapabilities) == true
        predicateNoCapabilities(enrRelay) == false
        predicateNoCapabilitiesWithBoth(enrNoCapabilities) == true
        predicateNoCapabilitiesWithBoth(enrRelay) == true

      let
        predicateRelay = shardingPredicate(enrRelay, @[enrRelay]).get()
        predicateRelayWithBoth =
          shardingPredicate(enrRelay, @[enrRelay, enrNoCapabilities]).get()

      check:
        predicateRelay(enrNoCapabilities) == false
        predicateRelay(enrRelay) == true
        predicateRelayWithBoth(enrNoCapabilities) == true
        predicateRelayWithBoth(enrRelay) == true

    asyncTest "does not conform to typed record":
      let
        record = ethEnr.Record(raw: @[])
        predicateRecord = shardingPredicate(record, @[])

      check:
        predicateRecord.isNone()

    asyncTest "no relay sharding info":
      let
        enrNoShardingInfo =
          Record.init(1, pk1, extraFields = [toFieldPair("waku2", @[1.byte])]).value()
        predicateNoShardingInfo =
          shardingPredicate(enrNoShardingInfo, @[enrNoShardingInfo])

      check:
        predicateNoShardingInfo.isNone()

  suite "findRandomPeers":
    proc buildNode(
        tcpPort: uint16,
        bindIp: string = "0.0.0.0",
        extIp: string = "127.0.0.1",
        indices: seq[uint64] = @[],
        recordFlags: Opt[CapabilitiesBitfield] = Opt.none(CapabilitiesBitfield),
        bootstrapRecords: seq[waku_enr.Record] = @[],
    ): Future[Result[(WakuDiscoveryV5, waku_enr.Record), string]] {.async.} =
      let privKey = generateSecp256k1Key()
      proc attempt(
          p: Port
      ): Future[Result[(WakuDiscoveryV5, waku_enr.Record), string]] {.
          async: (raises: [])
      .} =
        let (node, record) =
          try:
            let record = newTestEnrRecord(
              privKey = privKey,
              extIp = extIp,
              tcpPort = tcpPort,
              udpPort = uint16(p),
              indices = indices,
              flags = recordFlags,
            )
            (
              discv5_utils.newTestDiscv5(
                privKey = privKey,
                bindIp = bindIp,
                tcpPort = tcpPort,
                udpPort = uint16(p),
                record = record,
                bootstrapRecords = bootstrapRecords,
              ),
              record,
            )
          except CatchableError as e:
            return err("could not build discv5 node: " & e.msg)
        (await node.start()).isOkOr:
          return err(error)
        ok((node, record))

      return await tryWithAutoPort[(WakuDiscoveryV5, waku_enr.Record)](Port(0), attempt)

    asyncTest "find random peers without predicate":
      # Given 3 nodes
      let (node1, record1) = (await buildNode(tcpPort = 61500u16)).valueOr:
        raiseAssert "node1: " & error
      let (node2, record2) = (await buildNode(tcpPort = 61502u16)).valueOr:
        raiseAssert "node2: " & error
      let (node3, record3) = (
        await buildNode(tcpPort = 61504u16, bootstrapRecords = @[record1, record2])
      ).valueOr:
        raiseAssert "node3: " & error

      await sleepAsync(FUTURE_TIMEOUT)

      ## When we find random peers
      let res = await node3.findRandomPeers()

      var tcpPortList = res.mapIt(TypedRecord.fromRecord(it).tcp.get())
      tcpPortList.sort()

      ## Then
      check:
        res.len == 2
        tcpPortList == @[61500, 61502]

      ## Cleanup
      await allFutures(node1.stop(), node2.stop(), node3.stop())

    asyncTest "find random peers with parameter predicate":
      let filterForStore: WakuDiscv5Predicate = proc(record: waku_enr.Record): bool =
        let typedRecord = record.toTyped()
        if typedRecord.isErr():
          return false

        let capabilities = typedRecord.value.waku2
        if capabilities.isNone():
          return false

        return capabilities.get().supportsCapability(Capabilities.Store)

      # Given 4 nodes
      let (node3, record3) = (
        await buildNode(
          tcpPort = 61504u16,
          recordFlags =
            Opt.some(CapabilitiesBitfield.init(Capabilities.Relay, Capabilities.Filter)),
        )
      ).valueOr:
        raiseAssert "node3: " & error
      let (node4, record4) = (
        await buildNode(
          tcpPort = 61506u16,
          recordFlags =
            Opt.some(CapabilitiesBitfield.init(Capabilities.Relay, Capabilities.Store)),
        )
      ).valueOr:
        raiseAssert "node4: " & error
      let (node2, record2) = (
        await buildNode(
          tcpPort = 61502u16,
          recordFlags =
            Opt.some(CapabilitiesBitfield.init(Capabilities.Relay, Capabilities.Store)),
          bootstrapRecords = @[record3, record4],
        )
      ).valueOr:
        raiseAssert "node2: " & error
      let (node1, record1) = (
        await buildNode(
          tcpPort = 61500u16,
          recordFlags = Opt.some(CapabilitiesBitfield.init(Capabilities.Relay)),
          bootstrapRecords = @[record2],
        )
      ).valueOr:
        raiseAssert "node1: " & error

      await sleepAsync(FUTURE_TIMEOUT)

      ## When
      let peers = await node1.findRandomPeers(Opt.some(filterForStore))

      ## Then
      check:
        peers.len >= 1
        peers.allIt(it.supportsCapability(Capabilities.Store))

      # Cleanup
      await allFutures(node1.stop(), node2.stop(), node3.stop(), node4.stop())

    xasyncTest "find random peers with instance predicate":
      ## This is skipped because is flaky and made CI randomly fail but is useful to run manually

      ## Setup
      # Records
      let (node3, record3) = (
        await buildNode(
          tcpPort = 61504u16,
          recordFlags =
            Opt.some(CapabilitiesBitfield.init(Capabilities.Relay, Capabilities.Filter)),
        )
      ).valueOr:
        raiseAssert "node3: " & error
      let (node4, record4) = (
        await buildNode(
          tcpPort = 61506u16,
          recordFlags =
            Opt.some(CapabilitiesBitfield.init(Capabilities.Relay, Capabilities.Store)),
        )
      ).valueOr:
        raiseAssert "node4: " & error
      let (node2, record2) = (
        await buildNode(
          tcpPort = 61502u16,
          recordFlags =
            Opt.some(CapabilitiesBitfield.init(Capabilities.Relay, Capabilities.Store)),
          bootstrapRecords = @[record3, record4],
        )
      ).valueOr:
        raiseAssert "node2: " & error
      let (node1, record1) = (
        await buildNode(
          tcpPort = 61500u16,
          recordFlags = Opt.some(CapabilitiesBitfield.init(Capabilities.Relay)),
          indices = @[0u64, 0u64, 1u64, 0u64, 0u64],
          bootstrapRecords = @[record2],
        )
      ).valueOr:
        raiseAssert "node1: " & error

      ## leave some time for discv5 to act
      await sleepAsync(chronos.seconds(10))

      ## When
      let peers = await node1.findRandomPeers()

      ## Then
      check:
        peers.len >= 1
        peers.allIt(it.supportsCapability(Capabilities.Store))

      # Cleanup
      await allFutures(node1.stop(), node2.stop(), node3.stop(), node4.stop())

  suite "addBootstrapNode":
    asyncTest "address is valid":
      # Given an empty list of enrs
      var enrs: seq[Record] = @[]

      # When adding a valid enr
      addBootstrapNode(validEnr, enrs)

      # Then the enr is added to the list
      check:
        enrs.len == 1
        enrs[0].toBase64() == validEnr[4 ..^ 1]

    asyncTest "address is empty":
      # Given an empty list of enrs
      var enrs: seq[Record] = @[]

      # When adding an empty enr
      addBootstrapNode("", enrs)

      # Then the enr is not added to the list
      check:
        enrs.len == 0

    asyncTest "address is valid but starts with #":
      # Given an empty list of enrs
      var enrs: seq[Record] = @[]

      # When adding any enr that starts with #
      let enr = "#" & validEnr
      addBootstrapNode(enr, enrs)

      # Then the enr is not added to the list
      check:
        enrs.len == 0

    asyncTest "address is not valid":
      # Given an empty list of enrs
      var enrs: seq[Record] = @[]

      # When adding an invalid enr
      let enr = "enr:invalid"
      addBootstrapNode(enr, enrs)

      # Then the enr is not added to the list
      check:
        enrs.len == 0

  suite "waku discv5 initialization":
    asyncTest "Start waku and check discv5 discovered peers":
      let myRng = libp2p_keys.newRng()
      var confBuilder = defaultTestWakuConfBuilder()

      ## A wildcard bind host is not in the ENR, so there would be nothing
      ## to bootstrap from.
      confBuilder.withP2pListenAddress(parseIpAddress("127.0.0.1"))
      confBuilder.withNodeKey(libp2p_keys.PrivateKey.random(Secp256k1, myRng)[])
      confBuilder.discv5Conf.withEnabled(true)
      confBuilder.discv5Conf.withUdpPort(Port(0))
      let conf = confBuilder.build().valueOr:
        raiseAssert error

      let waku0 = (await Waku.new(conf)).valueOr:
        raiseAssert error
      (await waku0.start()).isOkOr:
        raiseAssert error

      confBuilder.withNodeKey(crypto.PrivateKey.random(Secp256k1, myRng)[])
      confBuilder.discv5Conf.withBootstrapNodes(@[waku0.node.enr.toURI()])
      confBuilder.discv5Conf.withEnabled(true)
      confBuilder.discv5Conf.withUdpPort(Port(0))
      confBuilder.withP2pTcpPort(Port(0))

      let conf1 = confBuilder.build().valueOr:
        raiseAssert error

      let waku1 = (await Waku.new(conf1)).valueOr:
        raiseAssert error
      (await waku1.start()).isOkOr:
        raiseAssert error

      await waku1.node.mountPeerExchange()
      await waku1.node.mountRendezvous(conf.clusterId)

      confBuilder.discv5Conf.withBootstrapNodes(@[waku1.node.enr.toURI()])
      confBuilder.withP2pTcpPort(Port(0))
      confBuilder.discv5Conf.withUdpPort(Port(0))
      confBuilder.withNodeKey(crypto.PrivateKey.random(Secp256k1, myRng)[])

      let conf2 = confBuilder.build().valueOr:
        raiseAssert error

      let waku2 = (await Waku.new(conf2)).valueOr:
        raiseAssert error
      (await waku2.start()).isOkOr:
        raiseAssert error

      # leave some time for discv5 to act
      await sleepAsync(chronos.seconds(10))

      # Connect peers via peer manager to ensure identify happens
      discard await waku0.node.peerManager.connectPeer(waku1.node.switch.peerInfo)

      var r = waku0.node.peerManager.selectPeer(WakuPeerExchangeCodec)
      assert r.isSome(), "could not retrieve peer mounting WakuPeerExchangeCodec"

      r = waku1.node.peerManager.selectPeer(WakuRelayCodec)
      assert r.isSome(), "could not retrieve peer mounting WakuRelayCodec"

      r = waku1.node.peerManager.selectPeer(WakuPeerExchangeCodec)
      assert r.isNone(), "should not retrieve peer mounting WakuPeerExchangeCodec"

      r = waku2.node.peerManager.selectPeer(WakuPeerExchangeCodec)
      assert r.isSome(), "could not retrieve peer mounting WakuPeerExchangeCodec"

      r = waku2.node.peerManager.selectPeer(WakuRendezVousCodec)
      assert r.isSome(), "could not retrieve peer mounting RendezVousCodec"

    asyncTest "Discv5 bootstrap nodes should be added to the peer store":
      var confBuilder = defaultTestWakuConfBuilder()
      confBuilder.discv5Conf.withEnabled(true)
      confBuilder.discv5Conf.withUdpPort(9003.Port)
      confBuilder.discv5Conf.withBootstrapNodes(@[validEnr])
      let conf = confBuilder.build().valueOr:
        raiseAssert error

      let waku = (await Waku.new(conf)).valueOr:
        raiseAssert error

      discard setupDiscoveryV5(
        waku.node.enr,
        waku.node.peerManager,
        waku.conf.discv5Conf.get(),
        waku.dynamicBootstrapNodes,
        waku.rng,
        waku.conf.nodeKey,
        waku.conf.endpointConf.p2pListenAddress,
      ).valueOr:
        raiseAssert "failed setup discv5 in test: " & $error

      check:
        waku.node.peerManager.switch.peerStore.peers().anyIt(
          it.enr.isSome() and it.enr.get().toUri() == validEnr
        )

    asyncTest "Invalid discv5 bootstrap node ENRs are ignored":
      var confBuilder = defaultTestWakuConfBuilder()
      confBuilder.discv5Conf.withEnabled(true)
      confBuilder.discv5Conf.withUdpPort(9004.Port)

      let invalidEnr = "invalid-enr"

      confBuilder.discv5Conf.withBootstrapNodes(@[invalidEnr])
      let conf = confBuilder.build().valueOr:
        raiseAssert error

      let waku = (await Waku.new(conf)).valueOr:
        raiseAssert error

      discard setupDiscoveryV5(
        waku.node.enr,
        waku.node.peerManager,
        conf.discv5Conf.get(),
        waku.dynamicBootstrapNodes,
        waku.rng,
        waku.conf.nodeKey,
        waku.conf.endpointConf.p2pListenAddress,
      ).valueOr:
        raiseAssert "failed setup discv5 in test: " & $error

      check:
        not waku.node.peerManager.switch.peerStore.peers().anyIt(
          it.enr.isSome() and it.enr.get().toUri() == invalidEnr
        )

    test "a record that nim-eth cannot sign again is refused":
      let privKey = generateSecp256k1Key()
      let key = eth_keys.PrivateKey(privKey.skkey)
      let conf = WakuDiscoveryV5Config(
        privateKey: key, address: parseIpAddress("0.0.0.0"), port: Port(0)
      )
      proc padded(seqNum: uint64, padLength: int): EnrResult[ethEnr.Record] =
        ethEnr.Record.init(
          seqNum, key, extraFields = [toFieldPair("pad", newSeq[byte](padLength))]
        )

      ## Given the largest records that nim-eth makes
      var padLength = 0
      while padded(127, padLength + 1).isOk():
        padLength.inc()
      # nim-eth signs the record again with the next sequence number.
      # 127 takes as many bytes as 126, and 128 takes one more byte.
      let record126 = padded(126, padLength).get()
      let record127 = padded(127, padLength).get()

      ## Then
      check:
        WakuDiscoveryV5.new(libp2p_keys.newRng(), conf, Opt.some(record126)).isOk()
        WakuDiscoveryV5.new(libp2p_keys.newRng(), conf, Opt.some(record127)).isErr()

    asyncTest "discv5 starts on a record with the announced host and the bound UDP port":
      var confBuilder = defaultTestWakuConfBuilder()
      confBuilder.withP2pListenAddress(parseIpAddress("0.0.0.0"))
      confBuilder.withExtMultiAddrs(@["/ip4/203.0.113.9/tcp/60000"])
      confBuilder.discv5Conf.withEnabled(true)
      confBuilder.discv5Conf.withUdpPort(Port(0))
      let conf = confBuilder.build().valueOr:
        raiseAssert error
      # A new broker context stops this node's providers from reaching later tests.
      lockNewGlobalBrokerContext:
        let waku = (await Waku.new(conf)).valueOr:
          raiseAssert error

        # `node.start` starts discv5 before `Waku.start` rebuilds the record.
        await waku.node.start()
        defer:
          discard await waku.stop()

        ## Then
        let discv5 = waku.discv5Discovery.inner
        check not discv5.isNil()
        if discv5.isNil():
          return
        let typed = discv5.protocol.localNode.record.toTyped().tryGet()
        check:
          typed.ip == Opt.some([203'u8, 0, 113, 9])
          typed.udp == Opt.some(discv5.udpPort.uint16)

    asyncTest "a bootstrap node adds a node on its new random port after a restart":
      var bootBuilder = defaultTestWakuConfBuilder()
      bootBuilder.withP2pListenAddress(parseIpAddress("127.0.0.1"))
      bootBuilder.discv5Conf.withEnabled(true)
      bootBuilder.discv5Conf.withUdpPort(Port(0))
      let bootConf = bootBuilder.build().valueOr:
        raiseAssert error
      var boot: Waku
      # A new broker context stops this node's providers from reaching later tests.
      lockNewGlobalBrokerContext:
        boot = (await Waku.new(bootConf)).valueOr:
          raiseAssert error
      (await boot.start()).isOkOr:
        raiseAssert error
      defer:
        discard await boot.stop()

      var nodeBuilder = defaultTestWakuConfBuilder()
      nodeBuilder.withP2pListenAddress(parseIpAddress("127.0.0.1"))
      nodeBuilder.discv5Conf.withEnabled(true)
      nodeBuilder.discv5Conf.withUdpPort(Port(0))
      nodeBuilder.discv5Conf.withBootstrapNodes(@[boot.node.enr.toURI()])
      # A static node to dial lets discv5 send its first packets before `updateWaku`.
      let bootInfo = boot.node.switch.peerInfo
      nodeBuilder.withStaticNodes(@[$bootInfo.addrs[0] & "/p2p/" & $bootInfo.peerId])
      let nodeConf = nodeBuilder.build().valueOr:
        raiseAssert error
      var node: Waku
      lockNewGlobalBrokerContext:
        node = (await Waku.new(nodeConf)).valueOr:
          raiseAssert error

      proc bootstrapHasCurrentUdpPort(): bool =
        let discv5 = node.wakuDiscv5
        let entry = boot.wakuDiscv5.protocol.getNode(discv5.protocol.localNode.id)
        entry.isSome() and
          entry.get().record.toTyped().tryGet().udp == Opt.some(discv5.udpPort.uint16)

      ## When the node starts, and starts again on a new random port
      (await node.start()).isOkOr:
        raiseAssert error
      defer:
        discard await node.stop()
      checkUntilTimeoutCustom(2.seconds, 10.milliseconds):
        bootstrapHasCurrentUdpPort()
      let firstPort = node.wakuDiscv5.udpPort
      (await node.stop()).isOkOr:
        raiseAssert error
      # The first port stays taken, so the restart must use a new one.
      let firstPortSocket = newDatagramTransport(
        ignoreDatagram, local = initTAddress("127.0.0.1", firstPort)
      )
      defer:
        await firstPortSocket.closeWait()
      (await node.start()).isOkOr:
        raiseAssert error

      ## Then the bootstrap node adds the node with its new port
      check node.wakuDiscv5.udpPort != firstPort
      checkUntilTimeoutCustom(2.seconds, 10.milliseconds):
        bootstrapHasCurrentUdpPort()

    asyncTest "discv5 starts on a record with its new UDP port after a node restart":
      var confBuilder = defaultTestWakuConfBuilder()
      confBuilder.withP2pListenAddress(parseIpAddress("127.0.0.1"))
      confBuilder.discv5Conf.withEnabled(true)
      confBuilder.discv5Conf.withUdpPort(Port(0))
      let conf = confBuilder.build().valueOr:
        raiseAssert error
      # A new broker context stops this node's providers from reaching later tests.
      lockNewGlobalBrokerContext:
        let waku = (await Waku.new(conf)).valueOr:
          raiseAssert error
        (await waku.start()).isOkOr:
          raiseAssert error
        defer:
          discard await waku.stop()
        let firstPort = waku.discv5Discovery.inner.udpPort

        ## When the node restarts on a new port, and `updateWaku` does not run
        await waku.node.stop()
        # The first port stays taken, so the restart must use a new one.
        let firstPortSocket = newDatagramTransport(
          ignoreDatagram, local = initTAddress("127.0.0.1", firstPort)
        )
        defer:
          await firstPortSocket.closeWait()
        await waku.node.start()

        ## Then
        let discv5 = waku.discv5Discovery.inner
        let typed = discv5.protocol.localNode.record.toTyped().tryGet()
        check:
          discv5.udpPort != firstPort
          typed.udp == Opt.some(discv5.udpPort.uint16)

    asyncTest "discv5 keeps the learned UDP port with a fixed port":
      let fixedPort = block:
        let probe = newDatagramTransport(
          ignoreDatagram, local = initTAddress("127.0.0.1", Port(0))
        )
        let p = probe.localAddress().port
        await probe.closeWait()
        p
      var confBuilder = defaultTestWakuConfBuilder()
      confBuilder.withP2pListenAddress(parseIpAddress("127.0.0.1"))
      confBuilder.discv5Conf.withEnabled(true)
      confBuilder.discv5Conf.withUdpPort(fixedPort)
      let conf = confBuilder.build().valueOr:
        raiseAssert error
      # A new broker context stops this node's providers from reaching later tests.
      lockNewGlobalBrokerContext:
        let waku = (await Waku.new(conf)).valueOr:
          raiseAssert error
        # Port 41000 goes into the record, as if discv5 learned it behind a NAT.
        let learned = Opt.some((ip: parseIpAddress("127.0.0.1"), udp: Port(41000)))
        check waku.node.enr
          .updateEnrAddresses(
            waku.node.switch.peerInfo.privateKey, @[], waku.node.enrBaseline(), learned
          )
          .isOk()
        await waku.node.start()
        defer:
          discard await waku.stop()

        ## Then nim-eth signed the node record again, with no other change
        let ethKey = eth_keys.PrivateKey
          .fromRaw(waku.node.switch.peerInfo.privateKey.getRawBytes().get())
          .get()
        var expected = waku.node.enr
        check expected.update(ethKey).isOk()
        let record = waku.discv5Discovery.inner.protocol.localNode.record
        check:
          record == expected
          record.toTyped().tryGet().udp == Opt.some(41000'u16)
