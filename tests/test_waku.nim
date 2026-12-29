{.used.}

import std/strutils, results

import chronos, testutils/unittests

import logos_delivery
import logos_delivery/waku/api/capabilities
import ./testlib/wakunodeconf

suite "LogosDelivery API - Create node":
  asyncTest "Create node with minimal configuration":
    ## Given
    let nodeConf = defaultTestWakuNodeConf()

    # This is the actual minimal config but as the node auto-start, it is not suitable for tests

    ## When
    let ld = (
      await LogosDelivery.new(
        LogosDeliveryConf.init(nodeConf, MessagingConf()).expect("node conf")
      )
    ).valueOr:
      raiseAssert "LogosDelivery.new (minimal config) failed: " & error

    ## Then
    check:
      not ld.isNil()
      ld.waku.conf.networkConf.clusterId == 3
      ld.waku.conf.protocolsConf.relay == true

  asyncTest "a node reports the protocols it mounted as its capabilities":
    proc capabilitiesOf(
        mode: LogosDeliveryMode, mix: bool
    ): Future[set[KernelCapability]] {.async.} =
      var cli = defaultTestWakuNodeConf(mode)
      cli.mix = Opt.some(mix)
      let conf = KernelConf.init(cli).expect("kernel conf")
      return (await Waku.new(conf)).expect("Waku.new").capabilities()

    check:
      (await capabilitiesOf(LogosDeliveryMode.Core, mix = false)) ==
        {KernelCapability.Relay}
      (await capabilitiesOf(LogosDeliveryMode.Core, mix = true)) ==
        {KernelCapability.Relay, KernelCapability.Mix}
      (await capabilitiesOf(LogosDeliveryMode.Edge, mix = false)) == {}

  asyncTest "subscribe refuses a receive path the node does not use":
    const topic = ContentTopic("/waku/2/receive-path/proto")
    for (mode, refused) in [
      (LogosDeliveryMode.Core, ReceivePath.Filter),
      (LogosDeliveryMode.Edge, ReceivePath.Relay),
    ]:
      let conf = KernelConf.init(defaultTestWakuNodeConf(mode)).expect("kernel conf")
      let waku = (await Waku.new(conf)).expect("Waku.new")
      check:
        "cannot receive through" in waku.subscribe(topic, refused).errorOr("")
        waku.subscribedContentTopics().len == 0
        waku.subscribe(topic, waku.capabilities().receivePath()).isOk()

  asyncTest "Create node with full configuration":
    ## Given
    var nodeConf = defaultTestWakuNodeConf()
    nodeConf.clusterId = Opt.some(99'u16)
    nodeConf.numShardsInNetwork = 16
    nodeConf.maxMessageSize = "1024 KiB"
    nodeConf.entryNodes = @[
      "enr:-QESuEC1p_s3xJzAC_XlOuuNrhVUETmfhbm1wxRGis0f7DlqGSw2FM-p2Vn7gmfkTTnAe8Ys2cgGBN8ufJnvzKQFZqFMBgmlkgnY0iXNlY3AyNTZrMaEDS8-D878DrdbNwcuY-3p1qdDp5MOoCurhdsNPJTXZ3c5g3RjcIJ2X4N1ZHCCd2g",
      "/ip4/127.0.0.1/tcp/60000/p2p/16Uuu2HBmAcHvhLqQKwSSbX6BG5JLWUDRcaLVrehUVqpw7fz1hbYc",
    ]

    ## When
    let ld = (
      await LogosDelivery.new(
        LogosDeliveryConf.init(nodeConf, MessagingConf()).expect("node conf")
      )
    ).valueOr:
      raiseAssert "LogosDelivery.new (full config) failed: " & error

    ## Then
    check:
      not ld.isNil()
      ld.waku.conf.networkConf.clusterId == 99
      ld.waku.conf.networkConf.sharding.shards.len == 16
      ld.waku.conf.networkConf.maxMessageSizeBytes == 1024'u64 * 1024'u64
      ld.waku.conf.staticNodes().get().len == 1
      ld.waku.conf.protocolsConf.relay == true
      ld.waku.conf.protocolsConf.lightpushService() == true
      ld.waku.conf.nodeConf.discovery.peerExchange == true
      ld.waku.conf.rendezvousEnabled() == true

  asyncTest "Create node with mixed entry nodes (enrtree, multiaddr)":
    ## Given
    var nodeConf = defaultTestWakuNodeConf()
    nodeConf.clusterId = Opt.some(42'u16)
    nodeConf.entryNodes = @[
      "enrtree://AIRVQ5DDA4FFWLRBCHJWUWOO6X6S4ZTZ5B667LQ6AJU6PEYDLRD5O@sandbox.waku.nodes.status.im",
      "/ip4/127.0.0.1/tcp/60000/p2p/16Uuu2HBmAcHvhLqQKwSSbX6BG5JLWUDRcaLVrehUVqpw7fz1hbYc",
    ]

    ## When
    let ld = (
      await LogosDelivery.new(
        LogosDeliveryConf.init(nodeConf, MessagingConf()).expect("node conf")
      )
    ).valueOr:
      raiseAssert "LogosDelivery.new (mixed entry nodes) failed: " & error

    ## Then
    check:
      not ld.isNil()
      ld.waku.conf.networkConf.clusterId == 42
      # ENRTree should go to DNS discovery
      ld.waku.conf.dnsDiscoveryConf().get().isSome()
      ld.waku.conf.dnsDiscoveryConf().get().get().enrTreeUrl ==
        "enrtree://AIRVQ5DDA4FFWLRBCHJWUWOO6X6S4ZTZ5B667LQ6AJU6PEYDLRD5O@sandbox.waku.nodes.status.im"
      # Multiaddr should go to static nodes
      ld.waku.conf.staticNodes().get().len == 1
      ld.waku.conf.staticNodes().get()[0] ==
        "/ip4/127.0.0.1/tcp/60000/p2p/16Uuu2HBmAcHvhLqQKwSSbX6BG5JLWUDRcaLVrehUVqpw7fz1hbYc"

suite "KernelCapability - receive path":
  test "a relay node receives through relay":
    check {KernelCapability.Relay}.receivePath() == ReceivePath.Relay

  test "a node without relay receives through filter":
    check {KernelCapability.Mix}.receivePath() == ReceivePath.Filter
