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
  libp2p/crypto/secp

import std/importutils
import
  logos_delivery/waku/[
    waku_core/codecs,
    waku_enr,
    discovery/discv5_peer_discovery,
    discovery/waku_discv5,
    net/auto_port,
    net/net_config,
    waku_enr/capabilities,
    waku,
    waku_node,
    node/enr_addresses,
    node/peer_manager,
  ],
  ../testlib/[wakucore, testasync, futures, wakunode, testutils],
  ../waku_enr/utils,
  ./utils as discv5_utils
import logos_delivery/conf/kernel_conf
import ../testlib/resolved_conf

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
    asyncTest "Startup address refresh leaves room for the automatic UDP port":
      # An encoded Ethereum Node Record (ENR) can hold 300 bytes (MaxEnrSize).
      # Waku caps the ENR at 292 bytes (Discv5SeedMaxSize) when adding addresses.
      # That leaves discv5 up to seven bytes to add its UDP port and one byte
      # in case writing the next sequence number takes more space.
      # Use enough addresses that the record would be 293–300 bytes under
      # the wire limit alone. That makes startup exercise the 292-byte cap.
      var kernelConf = defaultTestKernelConf()
      kernelConf.nodeConf.transport.address = parseIpAddress("127.0.0.1")
      kernelConf.nodeConf.transport.extMultiAddrsOnly = true
      kernelConf.nodeConf.transport.extMultiAddrs =
        (60000 ..< 60020).toSeq().mapIt("/ip4/127.0.0.1/tcp/" & $it)

      kernelConf.networkConf.discovery.discv5 = true
      let conf = kernelConf.resolveAll().expect("discv5 config")
      let withDiscovery = (await Waku.new(conf)).expect("node construction")

      # Part 1. Start Waku and verify that the published ENR fits within
      # 292 bytes and advertises the port discv5 is listening on.
      (await withDiscovery.start()).expect("discv5 startup")
      defer:
        (await withDiscovery.stop()).expect("node shutdown")

      let discovery = withDiscovery.wakuDiscv5
      let record = discovery.protocol.localNode.record
      let endpoint = record.toTyped().expect("discv5 ENR")

      check:
        discovery.udpPort() != Port(0)
        endpoint.udp == Opt.some(discovery.udpPort().uint16)
        record.raw.len <= Discv5SeedMaxSize

      # Part 2. Verify the fixture exercises the 292-byte cap. Build a seed
      # from the same addresses and endpoint without adding UDP. The seed
      # should fit the 300-byte wire limit but exceed Waku's cap.
      let uncappedConfig = NetConfig(
        enrIp: Opt.some(
          IpAddress(family: IpAddressFamily.IPv4, address_v4: endpoint.ip.get())
        ),
        enrPort: Opt.some(Port(endpoint.tcp.get())),
        enrMultiaddrs: withDiscovery.node.enrAddresses(),
        wakuFlags: Opt.some(conf.wakuFlags()),
      )
      let uncappedSeed =
        conf.enrRecord(uncappedConfig, record.seqNum).expect("uncapped ENR fixture")

      check uncappedSeed.raw.len in (Discv5SeedMaxSize + 1) .. MaxEnrSize

    asyncTest "Start waku and check discv5 discovered peers":
      let myRng = libp2p_keys.newRng()
      var kernelConf = defaultTestKernelConf()

      ## A wildcard bind host is not in the ENR, so there would be nothing
      ## to bootstrap from.
      kernelConf.nodeConf.transport.address = parseIpAddress("127.0.0.1")
      kernelConf.nodeConf.nodeKey =
        Opt.some(libp2p_keys.PrivateKey.random(Secp256k1, myRng)[])
      kernelConf.networkConf.discovery.discv5 = true
      kernelConf.nodeConf.discovery.discv5UdpPort = Port(0)
      let conf = kernelConf.resolveAll().valueOr:
        raiseAssert error

      let waku0 = (await Waku.new(conf)).valueOr:
        raiseAssert error
      (await waku0.start()).isOkOr:
        raiseAssert error

      kernelConf.nodeConf.nodeKey =
        Opt.some(crypto.PrivateKey.random(Secp256k1, myRng)[])
      kernelConf.networkConf.discovery.discv5BootstrapNodes = @[waku0.node.enr.toURI()]
      kernelConf.networkConf.discovery.discv5 = true
      kernelConf.nodeConf.discovery.discv5UdpPort = Port(0)
      kernelConf.nodeConf.transport.tcpPort = Port(0)

      let conf1 = kernelConf.resolveAll().valueOr:
        raiseAssert error

      let waku1 = (await Waku.new(conf1)).valueOr:
        raiseAssert error
      (await waku1.start()).isOkOr:
        raiseAssert error

      await waku1.node.mountPeerExchange()
      await waku1.node.mountRendezvous(conf.networkConf.clusterId)

      kernelConf.networkConf.discovery.discv5BootstrapNodes.add(waku1.node.enr.toURI())
      kernelConf.nodeConf.transport.tcpPort = Port(0)
      kernelConf.nodeConf.discovery.discv5UdpPort = Port(0)
      kernelConf.nodeConf.nodeKey =
        Opt.some(crypto.PrivateKey.random(Secp256k1, myRng)[])

      let conf2 = kernelConf.resolveAll().valueOr:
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
      var kernelConf = defaultTestKernelConf()
      kernelConf.networkConf.discovery.discv5 = true
      kernelConf.nodeConf.discovery.discv5UdpPort = 9003.Port
      kernelConf.networkConf.discovery.discv5BootstrapNodes = @[validEnr]
      let conf = kernelConf.resolveAll().valueOr:
        raiseAssert error

      let waku = (await Waku.new(conf)).valueOr:
        raiseAssert error

      discard setupDiscoveryV5(
        waku.node.enr,
        waku.node.peerManager,
        waku.conf.discv5Conf().get().get(),
        waku.dynamicBootstrapNodes,
        waku.rng,
        waku.conf.nodeConf.nodeKey.get(),
        waku.conf.nodeConf.transport.endpointConf().get().p2pListenAddress,
      ).valueOr:
        raiseAssert "failed setup discv5 in test: " & $error

      check:
        waku.node.peerManager.switch.peerStore.peers().anyIt(
          it.enr.isSome() and it.enr.get().toUri() == validEnr
        )

    asyncTest "Invalid discv5 bootstrap node ENRs are ignored":
      var kernelConf = defaultTestKernelConf()
      kernelConf.networkConf.discovery.discv5 = true
      kernelConf.nodeConf.discovery.discv5UdpPort = 9004.Port

      let invalidEnr = "invalid-enr"

      kernelConf.networkConf.discovery.discv5BootstrapNodes = @[invalidEnr]
      let conf = kernelConf.resolveAll().valueOr:
        raiseAssert error

      let waku = (await Waku.new(conf)).valueOr:
        raiseAssert error

      discard setupDiscoveryV5(
        waku.node.enr,
        waku.node.peerManager,
        conf.discv5Conf().get().get(),
        waku.dynamicBootstrapNodes,
        waku.rng,
        waku.conf.nodeConf.nodeKey.get(),
        waku.conf.nodeConf.transport.endpointConf().get().p2pListenAddress,
      ).valueOr:
        raiseAssert "failed setup discv5 in test: " & $error

      check:
        not waku.node.peerManager.switch.peerStore.peers().anyIt(
          it.enr.isSome() and it.enr.get().toUri() == invalidEnr
        )

    asyncTest "Discv5PeerDiscovery stops searchLoop and keeps added bootstrap ENRs across restart":
      privateAccess(WakuDiscoveryV5)
      var kernelConf = defaultTestKernelConf()
      kernelConf.networkConf.discovery.discv5 = true
      kernelConf.nodeConf.discovery.discv5UdpPort = Port(0)
      let conf = kernelConf.resolveAll().valueOr:
        raiseAssert error

      let waku = (await Waku.new(conf)).valueOr:
        raiseAssert error
      let startRes = await waku.start()
      require startRes.isOk()
      defer:
        let stopRes = await waku.stop()
        check stopRes.isOk()

      let addRes = await waku.discv5Discovery.addBootstrapEntries(@[validEnr])
      check addRes.isOk()
      let firstLoop = waku.wakuDiscv5.searchLoopHandle
      check not firstLoop.isNil()

      let stopDiscRes = await waku.discv5Discovery.stopDiscovery()
      check:
        stopDiscRes.isOk()
        firstLoop.finished()

      let restartDiscRes = await waku.discv5Discovery.startDiscovery()
      check:
        restartDiscRes.isOk()
        waku.discv5Discovery.inner.protocol.bootstrapRecords.anyIt(
          it.toUri() == validEnr
        )
