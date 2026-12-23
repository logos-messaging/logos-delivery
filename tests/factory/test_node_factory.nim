{.used.}

import
  results,
  std/[net, sequtils, sets, strutils, tables],
  testutils/unittests,
  chronos,
  chronos/transports/[stream, datagram, common],
  metrics,
  metrics/chronos_httpserver,
  libp2p/[crypto/crypto, multiaddress, protocols/connectivity/relay/relay],
  eth/p2p/discoveryv5/enr

import tools/confutils/cli_args

import
  tests/testlib/[wakunode, wakucore, testasync, futures],
  tests/waku_archive/archive_utils,
  logos_delivery/waku/[
    waku_core,
    waku_node,
    waku_store/common,
    waku_store/client,
    waku_store/rpc_codec,
    net/net_config,
    waku_enr,
    discovery/waku_discv5,
    node/peer_manager,
    node/waku_metrics,
    node/health_monitor/health_status,
    node/health_monitor/node_health_monitor,
    common/waku_protocol,
    waku_metadata,
    waku_filter_v2,
    waku_filter_v2/subscriptions,
    common/system_resolver,
  ],
  logos_delivery/waku/node/subscription_manager,
  logos_delivery/waku/waku_peer_exchange/protocol,
  logos_delivery/waku/rln/rln_lez/transport,
  logos_delivery/waku/factory/networks_config
import
  logos_delivery/conf/kernel_conf,
  logos_delivery/waku/factory/[node_factory, internal_config]
import ../testlib/resolved_conf

proc servicePeerGauge(codec: string): float64 =
  try:
    return logos_delivery_service_peers.value([codec])
  except KeyError:
    return 0.0

const ActiveStateReply = """{"state":"active"}"""

var
  membershipRequests: int
  membershipRequestId: uint64

proc captureMembershipRequest(
    reqId: uint64, userData: pointer
) {.cdecl, gcsafe, raises: [].} =
  membershipRequests.inc()
  membershipRequestId = reqId

var lezPlugin = LogosDeliveryRlnPlugin(get_membership_state: captureMembershipRequest)

suite "Node Factory":
  asynctest "Set up a node based on default configurations":
    let conf = defaultTestKernelConf().resolveAll().get()

    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    check:
      not node.isNil()
      node.wakuArchive.isNil()
      node.wakuStore.isNil()
      node.wakuFilter.isNil()
      not node.wakuStoreClient.isNil()
      not node.wakuRendezvous.isNil()

  asynctest "A node given no DNS servers resolves names through the host":
    var conf = defaultTestKernelConf().resolveAll().get()
    conf.nodeConf.transport.dnsNameServers = @[]

    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    check node.switch.nameResolver of SystemResolver

  asynctest "A node given no DNS servers connects to a peer at a dns4 localhost address":
    var conf = defaultTestKernelConf().resolveAll().get()
    conf.nodeConf.transport.dnsNameServers = @[]

    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error
    let peer = (
      await setupNode(defaultTestKernelConf().resolveAll().get(), relay = Relay.new())
    ).valueOr:
      raiseAssert error

    await allFutures(node.start(), peer.start())
    defer:
      await allFutures(node.stop(), peer.stop())

    let peerDns4Addr =
      "/dns4/localhost/tcp/" & $peer.boundTcpPort() & "/p2p/" &
      $peer.switch.peerInfo.peerId
    await node.connectToNodes(@[peerDns4Addr])

    check node.switch.connManager.connCount(peer.switch.peerInfo.peerId) == 1

  asynctest "The store client reads a full page of the configured message size":
    var conf = defaultTestKernelConf().resolveAll().get()
    conf.networkConf.maxMessageSizeBytes = 1024 * 1024

    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    check node.wakuStoreClient.maxResponseSize == maxQueryResponseSize(1024 * 1024)

  asynctest "Set up a node with Store enabled":
    var kernelConf = defaultTestKernelConf()
    kernelConf.protocolsConf.store.enabled = true
    kernelConf.nodeConf.archive.messageDbUrl = "sqlite://store.sqlite3"
    let conf = kernelConf.resolveAll().value

    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    check:
      not node.isNil()
      not node.wakuStore.isNil()
      not node.wakuArchive.isNil()

  asynctest "The command line default rate limits reach the mounted protocols":
    # Given the configuration of a binary started without --rate-limit
    let conf = defaultKernelConf().get().resolveAll().valueOr:
        raiseAssert error

    # When the node is set up
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # Then each protocol is mounted with the limit the command line assigns
    let
      filterLimit = node.wakuFilter.peerRequestRateLimiter.setting
      lightPushLimit = node.wakuLightPush.requestRateLimiter.setting
      peerExchangeLimit = node.wakuPeerExchange.requestRateLimiter.setting

    check:
      filterLimit == Opt.some((volume: 100, period: 1.seconds))
      lightPushLimit == Opt.some((volume: 5, period: 1.seconds))
      peerExchangeLimit == Opt.some((volume: 5, period: 1.seconds))

  asynctest "A command line lightpush rate limit keeps the filter and peer exchange defaults":
    # Given the configuration of a binary started with --rate-limit=lightpush:100/1s
    var cliConf = defaultKernelConf().get()
    cliConf.rateLimits = @["lightpush:100/1s"]
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # Then only lightpush changes, filter and peer exchange keep their defaults
    let
      filterLimit = node.wakuFilter.peerRequestRateLimiter.setting
      lightPushLimit = node.wakuLightPush.requestRateLimiter.setting
      peerExchangeLimit = node.wakuPeerExchange.requestRateLimiter.setting

    check:
      filterLimit == Opt.some((volume: 100, period: 1.seconds))
      lightPushLimit == Opt.some((volume: 100, period: 1.seconds))
      peerExchangeLimit == Opt.some((volume: 5, period: 1.seconds))

  asynctest "A command line rate limit without a protocol applies to every protocol":
    # Given the configuration of a binary started with --rate-limit=100/1s
    var cliConf = defaultKernelConf().get()
    cliConf.rateLimits = @["100/1s"]
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # Then every protocol takes the global limit
    let
      filterLimit = node.wakuFilter.peerRequestRateLimiter.setting
      lightPushLimit = node.wakuLightPush.requestRateLimiter.setting
      peerExchangeLimit = node.wakuPeerExchange.requestRateLimiter.setting

    check:
      filterLimit == Opt.some((volume: 100, period: 1.seconds))
      lightPushLimit == Opt.some((volume: 100, period: 1.seconds))
      peerExchangeLimit == Opt.some((volume: 100, period: 1.seconds))

  asynctest "A command line store rate limit keeps the service defaults":
    # Given the configuration of a binary started with --rate-limit=store:10/1s
    var cliConf = defaultKernelConf().get()
    cliConf.rateLimits = @["store:10/1s"]
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # Then filter, lightpush and peer exchange keep their defaults
    let
      filterLimit = node.wakuFilter.peerRequestRateLimiter.setting
      lightPushLimit = node.wakuLightPush.requestRateLimiter.setting
      peerExchangeLimit = node.wakuPeerExchange.requestRateLimiter.setting

    check:
      filterLimit == Opt.some((volume: 100, period: 1.seconds))
      lightPushLimit == Opt.some((volume: 5, period: 1.seconds))
      peerExchangeLimit == Opt.some((volume: 5, period: 1.seconds))

  asynctest "The command line default rate limits let the filter service accept 31 subscribes in a row":
    # Given a node set up from the configuration of a binary started without --rate-limit
    var cliConf = defaultKernelConf().get()
    cliConf.tcpPort = Port(0)
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # And a filter client
    let client =
      newTestWakuNode(generateSecp256k1Key(), clusterId = conf.networkConf.clusterId)
    client.mountMetadata(conf.networkConf.clusterId, @[]).isOkOr:
      raiseAssert error
    await allFutures(node.start(), client.start())
    defer:
      await allFutures(node.stop(), client.stop())
    await client.mountFilterClient()
    let serverRemotePeerInfo = node.switch.peerInfo.toRemotePeerInfo()

    # When the client sends 31 subscribes in a row
    var subscribeResults: seq[FilterSubscribeResult]
    for _ in 0 ..< 31:
      subscribeResults.add(
        await client.filterSubscribe(
          Opt.some(DefaultPubsubTopic), DefaultContentTopic, serverRemotePeerInfo
        )
      )

    # Then the filter service accepts all of them
    check subscribeResults.allIt(it.isOk())

  asynctest "A command line lightpush rate limit keeps the filter service accepting 31 subscribes in a row":
    # Given a node set up from the configuration of a binary started with --rate-limit=lightpush:100/1s
    var cliConf = defaultKernelConf().get()
    cliConf.tcpPort = Port(0)
    cliConf.rateLimits = @["lightpush:100/1s"]
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # And a filter client
    let client =
      newTestWakuNode(generateSecp256k1Key(), clusterId = conf.networkConf.clusterId)
    client.mountMetadata(conf.networkConf.clusterId, @[]).isOkOr:
      raiseAssert error
    await allFutures(node.start(), client.start())
    defer:
      await allFutures(node.stop(), client.stop())
    await client.mountFilterClient()
    let serverRemotePeerInfo = node.switch.peerInfo.toRemotePeerInfo()

    # When the client sends 31 subscribes in a row
    var subscribeResults: seq[FilterSubscribeResult]
    for _ in 0 ..< 31:
      subscribeResults.add(
        await client.filterSubscribe(
          Opt.some(DefaultPubsubTopic), DefaultContentTopic, serverRemotePeerInfo
        )
      )

    # Then the filter service accepts all of them
    check subscribeResults.allIt(it.isOk())

  asynctest "The relay-service-ratio command line option sets the relay and service peer limits of the peer manager":
    # Given the configuration of a binary started with
    # --max-connections=100 --relay-service-ratio=75:25
    var cliConf = defaultKernelConf().get()
    cliConf.maxConnections = 100
    cliConf.relayServiceRatio = "75:25"
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # Then the peer manager splits the connections 75:25
    check:
      node.peerManager.maxRelayPeers == 75
      node.peerManager.maxServicePeers == 25

  asynctest "A relay-service-ratio that leaves fewer than 8 relay peers makes the node setup return an error":
    # Given the configuration of a binary started with
    # --max-connections=50 --relay-service-ratio=10:90, which leaves 5 relay peers
    var cliConf = defaultKernelConf().get()
    cliConf.maxConnections = 50
    cliConf.relayServiceRatio = "10:90"
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up
    let res = await setupNode(conf, relay = Relay.new())

    # Then the setup returns an error that names the relay peers
    check:
      res.isErr()
      res.error.contains("relay peers")

  asynctest "The storenode command line option fills the store service slot":
    # Given the configuration of a binary started with --storenode
    let
      storePeerId = PeerId.init(generateSecp256k1Key()).tryGet()
      storeAddress = "/ip4/127.0.0.1/tcp/60000"
    var cliConf = defaultKernelConf().get()
    cliConf.storenode = storeAddress & "/p2p/" & $storePeerId
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # Then that peer holds the store service slot
    check:
      node.peerManager.serviceSlots[WakuStoreCodec].peerId == storePeerId
      servicePeerGauge(WakuStoreCodec) == 1

  asynctest "The storenode command line option fills the store sync service slots":
    # Given the configuration of a binary started with --store, --store-sync and --storenode
    let
      storePeerId = PeerId.init(generateSecp256k1Key()).tryGet()
      storeAddress = "/ip4/127.0.0.1/tcp/60000"
    var cliConf = defaultKernelConf().get()
    cliConf.store = Opt.some(true)
    cliConf.storeMessageDbUrl = "sqlite://store.sqlite3"
    cliConf.storeSync = true
    cliConf.shards = @[0'u16]
    cliConf.storenode = storeAddress & "/p2p/" & $storePeerId
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # Then that peer holds the reconciliation and transfer service slots
    check:
      node.peerManager.serviceSlots[WakuReconciliationCodec].peerId == storePeerId
      node.peerManager.serviceSlots[WakuTransferCodec].peerId == storePeerId

  asynctest "The filternode command line option fills the filter service slot":
    # Given the configuration of a binary started with --filternode
    let
      filterPeerId = PeerId.init(generateSecp256k1Key()).tryGet()
      filterAddress = "/ip4/127.0.0.1/tcp/60000"
    var cliConf = defaultKernelConf().get()
    cliConf.filternode = filterAddress & "/p2p/" & $filterPeerId
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # Then that peer holds the filter service slot
    check:
      node.peerManager.serviceSlots[WakuFilterSubscribeCodec].peerId == filterPeerId
      servicePeerGauge(WakuFilterSubscribeCodec) == 1

  asynctest "The lightpushnode command line option fills the lightpush service slot":
    # Given the configuration of a binary started with --lightpushnode
    let
      lightPushPeerId = PeerId.init(generateSecp256k1Key()).tryGet()
      lightPushAddress = "/ip4/127.0.0.1/tcp/60000"
    var cliConf = defaultKernelConf().get()
    cliConf.lightpushnode = lightPushAddress & "/p2p/" & $lightPushPeerId
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # Then that peer holds the lightpush service slot
    check:
      node.peerManager.serviceSlots[WakuLightPushCodec].peerId == lightPushPeerId
      servicePeerGauge(WakuLightPushCodec) == 1

  asynctest "The peer-exchange-node command line option fills the peer exchange service slot and fetches its peers at start":
    # Given a peer exchange responder that discovered a peer via Discv5
    let
      responder = newTestWakuNode(generateSecp256k1Key())
      discoveredNode = newTestWakuNode(generateSecp256k1Key())
    # The node disconnects a peer that does not report its cluster id through the metadata protocol.
    check:
      responder.mountMetadata(DefaultClusterId, @[]).isOk()
      discoveredNode.mountMetadata(DefaultClusterId, @[]).isOk()
    await allFutures(responder.start(), discoveredNode.start())
    defer:
      await allFutures(responder.stop(), discoveredNode.stop())
    await responder.mountPeerExchange()
    let discoveredPeer = discoveredNode.peerInfo.toRemotePeerInfo()
    responder.wakuPeerExchange.addToCache(@[discoveredNode.enr])

    # And the configuration of a binary started with --peer-exchange-node naming the responder
    var cliConf = defaultKernelConf().get()
    cliConf.tcpPort = Port(0)
    cliConf.peerExchangeNode =
      "/ip4/127.0.0.1/tcp/" & $responder.boundTcpPort() & "/p2p/" &
      $responder.peerInfo.peerId
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error

    # When the node is set up and started
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error
    let startResult = await startNode(node, conf)
    defer:
      await node.stop()

    # Then the responder holds the peer exchange service slot, and the peer it discovered is in the peer store
    check:
      startResult.isOk()
      node.peerManager.serviceSlots[WakuPeerExchangeCodec].peerId ==
        responder.peerInfo.peerId
      node.peerManager.switch.peerStore.peers.anyIt(
        it.peerId == discoveredPeer.peerId and it.origin == PeerExchange
      )

  asynctest "Static nodes wait for the host to answer the RLN membership check":
    # TODO: logos-delivery#4610
    # Given a static peer
    let staticPeer = newTestWakuNode(generateSecp256k1Key())
    check staticPeer.mountMetadata(DefaultClusterId, @[]).isOk()
    await staticPeer.start()
    defer:
      await staticPeer.stop()

    # And a host that installed an RLN plugin over the C ABI
    membershipRequests = 0
    check logosdelivery_rln_set_plugin(addr lezPlugin, nil) == 0
    defer:
      discard logosdelivery_rln_set_plugin(nil, nil)

    # And a configuration with --entry-node naming the static peer
    var cliConf = defaultKernelConf().get()
    cliConf.tcpPort = Port(0)
    cliConf.entryNodes = @[
      "/ip4/127.0.0.1/tcp/" & $staticPeer.boundTcpPort() & "/p2p/" &
        $staticPeer.peerInfo.peerId
    ]
    let conf = cliConf.resolveAll().valueOr:
      raiseAssert error
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    # When the node starts
    let started = startNode(node, conf)

    # And the host holds its answer to the membership check
    checkUntilTimeout:
      membershipRequests == 1

    # Then the node has not dialed the static peer, and its start has not returned
    check:
      not node.switch.isConnected(staticPeer.peerInfo.peerId)
      not started.finished()

    # When the host answers
    check logosdelivery_rln_response(membershipRequestId, ActiveStateReply) == 0

    # Then the node dials the static peer, and its start returns
    checkUntilTimeout:
      node.switch.isConnected(staticPeer.peerInfo.peerId)
    check (await started).isOk()
    await node.stop()

  asynctest "A content topic's autoshard is advertised in the ENR and metadata":
    # Given a node subscribed to shard 0 and a content topic that maps to shard 3
    var kernelConf = defaultTestKernelConf()
    kernelConf.networkConf.sharding = ShardingConf.autoSharding(numShards = 8)
    kernelConf.nodeConf.subscriptions.contentTopics = @["/toychat/2/huilong/proto"]
    let conf = kernelConf.resolveAll().valueOr:
      raiseAssert error

    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error
    let client =
      newTestWakuNode(generateSecp256k1Key(), clusterId = conf.networkConf.clusterId)
    client.mountMetadata(conf.networkConf.clusterId, @[]).isOkOr:
      raiseAssert error
    await allFutures(node.start(), client.start())
    defer:
      await allFutures(node.stop(), client.stop())

    # When a peer asks for its metadata
    let conn = (
      await client.peerManager.dialPeer(
        node.switch.peerInfo.toRemotePeerInfo(), WakuMetadataCodec
      )
    ).valueOr:
      raiseAssert "could not dial metadata"
    let metadata = (await client.wakuMetadata.request(conn)).valueOr:
      raiseAssert error

    # Then both the ENR and the metadata advertise the content topic's shard
    let enrShards = node.enr.toTyped().get().relaySharding().get()
    check:
      enrShards.shardIds == @[0'u16, 3'u16]
      metadata.shards == @[0'u32, 3'u32]

  asynctest "Extra listen shards reach the node and its content-topic subscriptions":
    var kernelConf = defaultTestKernelConf()
    kernelConf.networkConf.sharding = ShardingConf.autoSharding(@[32'u16])
    kernelConf.nodeConf.subscriptions.shards = @[32'u16]
    kernelConf.networkConf.extraListenShards = @[64'u16]
    let conf = kernelConf.resolveAll().valueOr:
      raiseAssert error

    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error
    let listenShard = $RelayShard(clusterId: conf.networkConf.clusterId, shardId: 64)

    check node.subscriptionManager.extraListenShards == @[PubsubTopic(listenShard)]

    node.subscriptionManager.subscribe(ContentTopic("/toychat/2/huilong/proto")).isOkOr:
      raiseAssert error
    check:
      PubsubTopic($RelayShard(clusterId: conf.networkConf.clusterId, shardId: 32)) in
        node.subscriptionManager.shards
      PubsubTopic(listenShard) in node.subscriptionManager.shards

  asynctest "Configured store nodes only makes them the exclusive store peers":
    let storeNode =
      "/dns4/store-01.example.com/tcp/30303/p2p/16Uiu2HAmAUdrQ3uwzuE4Gy4D56hX6uLKEeerJAnhKEHZ3DxF1EfT"
    var kernelConf = defaultTestKernelConf()
    kernelConf.networkConf.storeNodes = @[storeNode]
    kernelConf.protocolsConf.store.configuredStoreNodesOnly = true
    let conf = kernelConf.resolveAll().valueOr:
      raiseAssert error

    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error

    check:
      node.peerManager.selectPeers(WakuStoreCodec).mapIt($it.peerId) ==
        @["16Uiu2HAmAUdrQ3uwzuE4Gy4D56hX6uLKEeerJAnhKEHZ3DxF1EfT"]

  asynctest "Configured store nodes only without store nodes selects no store peer":
    var kernelConf = defaultTestKernelConf()
    kernelConf.protocolsConf.store.configuredStoreNodesOnly = true
    let conf = kernelConf.resolveAll().valueOr:
      raiseAssert error

    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error
    let discovered = PeerId.init(generateSecp256k1Key()).tryGet()
    node.peerManager.switch.peerStore[ProtoBook][discovered] = @[WakuStoreCodec]

    check node.peerManager.selectPeer(WakuStoreCodec).isNone()

  asynctest "Configured store nodes only makes the edge store client ready with a background dial that the stop cancels":
    ## An edge node reports `Disconnected` while its store client is not ready.
    ## With this option, only a connected configured store node makes it ready.
    # Given a store node for the preset list and a store node for storenode
    var storeNodes: seq[WakuNode]
    for _ in 0 ..< 2:
      let storeNode =
        newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
      # The node disconnects a peer that does not report its cluster id through the metadata protocol.
      check storeNode.mountMetadata(DefaultClusterId, @[]).isOk()
      storeNode.mountArchive(newSqliteArchiveDriver()).expect("failed to mount archive")
      await storeNode.mountStore()
      storeNodes.add(storeNode)
    await allFutures(storeNodes.mapIt(it.start()))
    defer:
      await allFutures(storeNodes.mapIt(it.stop()))

    # And a listener for the preset list that accepts TCP but leaves the libp2p handshake pending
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

    proc storeAddress(port: Port, peerId: PeerId): string =
      "/ip4/127.0.0.1/tcp/" & $port & "/p2p/" & $peerId

    # And an edge configuration that names them
    let listenerPeerId = PeerId.init(generateSecp256k1Key()).tryGet()
    var kernelConf = defaultTestKernelConf()
    kernelConf.protocolsConf.relay = false
    kernelConf.networkConf.storeNodes = @[
      storeAddress(storeNodes[0].boundTcpPort(), storeNodes[0].peerInfo.peerId),
      storeAddress(listener.localAddress().port, listenerPeerId),
    ]
    kernelConf.protocolsConf.store.storeNode =
      storeAddress(storeNodes[1].boundTcpPort(), storeNodes[1].peerInfo.peerId)
    kernelConf.protocolsConf.store.configuredStoreNodesOnly = true
    let conf = kernelConf.resolveAll().valueOr:
      raiseAssert error
    let node = (await setupNode(conf, relay = Relay.new())).valueOr:
      raiseAssert error
    let monitor = NodeHealthMonitor.new(node)

    # When the node starts
    let startResult = await startNode(node, conf)

    # Then the start returns before the dial to the listener ends, and the listener gets that dial
    check:
      startResult.isOk()
      node.peerManager.switch.peerStore[NumberFailedConnBook][listenerPeerId] == 0
    check await accepted.wait().withTimeout(FUTURE_TIMEOUT_MEDIUM)

    # And both store nodes connect and make the store client ready, with no store query
    checkUntilTimeout:
      node.peerManager.getSelectablePeersCount(WakuStoreCodec) == 2
    check monitor.getSyncProtocolHealthInfo(StoreClientProtocol).health ==
      HealthStatus.READY

    # When the node stops while its dial to the listener is pending
    let dial = node.storeNodesConnectFut
    check not dial.isNil() and not dial.finished()
    check await node.stop().withTimeout(FUTURE_TIMEOUT_MEDIUM)

    # Then the stop cancels the dials
    check not dial.isNil() and dial.cancelled()

  test "Extra listen shards need auto-sharding":
    var kernelConf = defaultTestKernelConf()
    kernelConf.networkConf.sharding = ShardingConf(kind: StaticSharding)
    kernelConf.networkConf.extraListenShards = @[64'u16]

    check kernelConf.resolveAll().isErr()

  test "ENR configuration trims multiaddrs until record fits":
    var conf = defaultTestKernelConf().resolveAll().get()
    let bindIp = conf.nodeConf.transport.endpointConf().get().p2pListenAddress
    let bindPort = Port(30303)

    let oversizedMultiaddrs = (0 .. 11).mapIt(
      MultiAddress
        .init(
          "/dns4/very-long-logical-hostname-" & $it &
            ".example.logos.dev.status.im/tcp/30303/wss"
        )
        .get()
    )

    let netConfig = NetConfig.init(
      clusterId = conf.networkConf.clusterId,
      bindIp = bindIp,
      bindPort = bindPort,
      extMultiAddrs = oversizedMultiaddrs,
      extMultiAddrsOnly = true,
      wakuFlags = Opt.some(conf.wakuFlags()),
    ).valueOr:
      raiseAssert error

    let record = enrConfiguration(conf, netConfig).valueOr:
      raiseAssert error

    let typedRecord = record.toTyped()
    require typedRecord.isOk()

    let multiaddrsOpt = typedRecord.value.multiaddrs
    require multiaddrsOpt.isSome()

    let retainedMultiaddrs = multiaddrsOpt.get()
    check:
      retainedMultiaddrs.len < oversizedMultiaddrs.len
      retainedMultiaddrs.len > 0
      retainedMultiaddrs == oversizedMultiaddrs[0 ..< retainedMultiaddrs.len]

asynctest "Set up a node with Filter enabled":
  var kernelConf = defaultTestKernelConf()
  kernelConf.protocolsConf.filter.enabled = true
  let conf = kernelConf.resolveAll().value

  let node = (await setupNode(conf, relay = Relay.new())).valueOr:
    raiseAssert error

  check:
    not node.isNil()
    not node.wakuFilter.isNil()
  echo "TEST END"

asynctest "The filter service admits more peers than the library default":
  var conf = defaultTestKernelConf().resolveAll().get()
  conf.protocolsConf.filter.enabled = true

  let node = (await setupNode(conf, relay = Relay.new())).valueOr:
    raiseAssert error
  defer:
    await node.stop()

  let criteria: FilterCriteria =
    [(PubsubTopic("/waku/2/rs/0/0"), ContentTopic("/t/1/c/proto"))].toHashSet()
  for _ in 0 .. MaxFilterPeers:
    let peer = PeerId.init(generateSecp256k1Key()).tryGet()
    let addRes = await node.wakuFilter.subscriptions.addSubscription(peer, criteria)
    check addRes.isOk()

asynctest "Start a node based on default test configuration":
  let conf = defaultTestKernelConf().resolveAll().get()

  let node = (await setupNode(conf, relay = Relay.new())).valueOr:
    raiseAssert error

  assert not node.isNil(), "Node can't be nil"

  let startRes = catch:
    (await startNode(node, conf))

  assert not startRes.isErr(), "Exception starting node"
  assert startRes.get().isOk(), "Error starting node " & startRes.get().error

  check:
    node.started == true

  # Default conf has p2pTcpPort=0, so the OS must have assigned a real port.
  var hasNonZeroTcp = false
  for a in node.switch.peerInfo.listenAddrs:
    let s = $a
    if ("/tcp/" in s) and not ("/tcp/0" in s):
      hasNonZeroTcp = true
  check hasNonZeroTcp

  ## Cleanup
  await node.stop()

suite "Auto-port retry":
  asynctest "metrics binds on free TCP port, fails on taken":
    let taken = createStreamServer(initTAddress("127.0.0.1", Port(0)))
    defer:
      taken.stop()
      await taken.closeWait()
    let takenPort = taken.localAddress().port

    let freePort = block:
      let probe = createStreamServer(initTAddress("127.0.0.1", Port(0)))
      let p = probe.localAddress().port
      probe.stop()
      await probe.closeWait()
      p

    proc buildMetricsConf(port: Port): MetricsServerConf =
      MetricsServerConf(httpAddress: parseIpAddress("127.0.0.1"), httpPort: port)

    let failRes = await startMetricsServerAndLogging(buildMetricsConf(takenPort))
    check failRes.isErr()

    let okRes = await startMetricsServerAndLogging(buildMetricsConf(freePort))
    check okRes.isOk()
    if okRes.isOk():
      await okRes.get().server.close()

  asynctest "discv5 binds on free UDP port, fails on taken":
    proc dummyCb(
        transp: DatagramTransport, raddr: TransportAddress
    ): Future[void] {.async: (raises: []).} =
      discard

    let nodeKey = generateSecp256k1Key()
    let node = newTestWakuNode(nodeKey)
    await node.start()
    defer:
      await node.stop()

    let takenUdp =
      newDatagramTransport(dummyCb, local = initTAddress("0.0.0.0", Port(0)))
    defer:
      await takenUdp.closeWait()
    let takenPort = takenUdp.localAddress().port

    let freePort = block:
      let probe =
        newDatagramTransport(dummyCb, local = initTAddress("0.0.0.0", Port(0)))
      let p = probe.localAddress().port
      await probe.closeWait()
      p

    proc buildDiscv5Conf(port: Port): Discv5Conf =
      Discv5Conf(bootstrapNodes: @[], enrAutoUpdate: true, udpPort: port)

    let failRes = await setupAndStartDiscv5(
      node.enr,
      node.peerManager,
      buildDiscv5Conf(takenPort),
      @[],
      node.rng,
      nodeKey,
      parseIpAddress("0.0.0.0"),
    )
    check failRes.isErr()

    let okRes = await setupAndStartDiscv5(
      node.enr,
      node.peerManager,
      buildDiscv5Conf(freePort),
      @[],
      node.rng,
      nodeKey,
      parseIpAddress("0.0.0.0"),
    )
    check okRes.isOk()
    if okRes.isOk():
      await okRes.get().stop()

  asynctest "discv5 on an auto port advertises that port in its record":
    let nodeKey = generateSecp256k1Key()
    let node = newTestWakuNode(nodeKey)
    await node.start()
    defer:
      await node.stop()

    var enrBuilder = EnrBuilder.init(nodeKey)
    enrBuilder.withIpAddressAndPorts(
      ipAddr = Opt.some(parseIpAddress("127.0.0.1")),
      tcpPort = Opt.some(Port(60000)),
      udpPort = Opt.none(Port),
    )
    let seed = enrBuilder.build().tryGet()

    let discv5Conf =
      Discv5Conf(bootstrapNodes: @[], enrAutoUpdate: true, udpPort: Port(0))

    let wd = (
      await setupAndStartDiscv5(
        seed,
        node.peerManager,
        discv5Conf,
        @[],
        node.rng,
        nodeKey,
        parseIpAddress("0.0.0.0"),
      )
    ).tryGet()
    defer:
      await wd.stop()

    let typed = wd.protocol.localNode.record.toTyped().tryGet()
    check:
      wd.udpPort != Port(0)
      typed.udp.get(0).int == wd.udpPort.int
      wd.protocol.localNode.address.isSome()
