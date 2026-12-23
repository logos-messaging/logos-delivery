{.used.}

import
  results,
  std/[sequtils, strutils, net],
  testutils/unittests,
  chronos,
  libp2p/crypto/crypto,
  libp2p/crypto/secp,
  libp2p/multiaddress,
  libp2p/switch,
  libp2p/muxers/muxer,
  libp2p/stream/connection,
  libp2p/protocols/pubsub/rpc/messages,
  libp2p/protocols/pubsub/pubsub,
  libp2p/protocols/pubsub/gossipsub,
  libp2p/nameresolving/mockresolver,
  eth/p2p/discoveryv5/enr,
  eth/net/utils
import
  logos_delivery/waku/[waku_core, waku_node, node/peer_manager],
  logos_delivery/waku/waku_filter_v2/[client, rpc, rpc_codec],
  logos_delivery/waku/factory/internal_config,
  ./testlib/[testasync, wakucore, wakunode]
import ./testlib/resolved_conf

suite "WakuNode":
  asyncTest "mountRelay refuses suffixed relay codecs":
    let node = newTestWakuNode(generateSecp256k1Key())
    await node.start()
    (await node.mountRelay()).isOkOr:
      raiseAssert "Failed to mount relay: " & error

    let peerSwitch = newTestSwitch()
    await peerSwitch.start()
    await peerSwitch.connect(node.peerInfo.peerId, node.peerInfo.addrs)

    for suffix in ["-beta2", "-actualnonsense"]:
      expect DialFailedError:
        discard await peerSwitch.dial(node.peerInfo.peerId, WakuRelayCodec & suffix)

    let relayStream = await peerSwitch.dial(node.peerInfo.peerId, WakuRelayCodec)
    checkUntilTimeout:
      peerSwitch.peerInfo.peerId in node.wakuRelay.peers
    await relayStream.close()

    await allFutures(peerSwitch.stop(), node.stop())

  asyncTest "mountFilterClient accepts only exact WakuFilterPushCodec":
    let node = newTestWakuNode(generateSecp256k1Key())
    await node.start()
    await node.mountFilterClient()

    let received = newAsyncEvent()
    node.wakuFilterClient.registerPushHandler(
      proc(pubsubTopic: PubsubTopic, message: WakuMessage) {.async, gcsafe, closure.} =
        received.fire()
    )

    let peerSwitch = newTestSwitch()
    await peerSwitch.start()
    await peerSwitch.connect(node.peerInfo.peerId, node.peerInfo.addrs)

    for codec in [WakuFilterSubscribeCodec, WakuFilterPushCodec & "-actualnonsense"]:
      expect DialFailedError:
        discard await peerSwitch.dial(node.peerInfo.peerId, codec)

    let pushStream = await peerSwitch.dial(node.peerInfo.peerId, WakuFilterPushCodec)
    let pushMsg =
      MessagePush(pubsubTopic: DefaultPubsubTopic, wakuMessage: fakeWakuMessage())
    await pushStream.writeLp(pushMsg.encode())
    let delivered = await received.wait().withTimeout(chronos.seconds(5))
    check delivered
    await pushStream.close()

    await allFutures(peerSwitch.stop(), node.stop())

  asyncTest "mountFilterClient before mountFilter routes subscribe to server":
    let node = newTestWakuNode(generateSecp256k1Key())
    await node.start()
    await node.mountFilterClient()
    await node.mountFilter()

    let peerSwitch = newTestSwitch()
    await peerSwitch.start()
    await peerSwitch.connect(node.peerInfo.peerId, node.peerInfo.addrs)

    expect DialFailedError:
      discard await peerSwitch.dial(
        node.peerInfo.peerId, WakuFilterSubscribeCodec & "-actualnonsense"
      )

    let subStream =
      await peerSwitch.dial(node.peerInfo.peerId, WakuFilterSubscribeCodec)
    await subStream.writeLp(FilterSubscribeRequest.ping("ping-1").encode())
    let rawResp = await subStream.readLp(64 * 1024)
    let respRes = FilterSubscribeResponse.decode(rawResp)
    require respRes.isOk()
    check respRes.get().requestId == "ping-1"
    await subStream.close()

    await allFutures(peerSwitch.stop(), node.stop())

  asyncTest "resolve and connect to dns multiaddrs":
    let resolver = MockResolver.new()

    resolver.ipResponses[("localhost", false)] = @["127.0.0.1"]

    let
      nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(nodeKey1, nameResolver = resolver)
      nodeKey2 = generateSecp256k1Key()
      node2 = newTestWakuNode(nodeKey2)

    (await node1.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    (await node2.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    await allFutures([node1.start(), node2.start()])

    # Construct DNS multiaddr for node2
    let
      node2PeerId = $(node2.switch.peerInfo.peerId)
      node2Dns4Addr =
        "/dns4/localhost/tcp/" & $node2.boundTcpPort() & "/p2p/" & node2PeerId

    await node1.connectToNodes(@[node2Dns4Addr])

    check:
      node1.switch.connManager.connCount(node2.switch.peerInfo.peerId) == 1

    await allFutures([node1.stop(), node2.stop()])

  asyncTest "Maximum connections can be configured with 20 nodes":
    let
      maxConnections = 20
      nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(
        nodeKey1, parseIpAddress("127.0.0.1"), Port(0), maxConnections = maxConnections
      )

    # Initialize and start node1
    await node1.start()
    (await node1.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    # Create an array to hold the other nodes
    var otherNodes: seq[WakuNode] = @[]

    # Create and start 20 other nodes
    for _ in 0 ..< maxConnections + 1:
      let
        nodeKey = generateSecp256k1Key()
        node = newTestWakuNode(nodeKey, parseIpAddress("127.0.0.1"), Port(0))
      await node.start()
      (await node.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      otherNodes.add(node)

    # Connect all other nodes to node1
    for node in otherNodes:
      discard
        await node1.peerManager.connectPeer(node.switch.peerInfo.toRemotePeerInfo())

    # Check that the number of connections matches the maxConnections
    check:
      node1.switch.isConnected(otherNodes[0].switch.peerInfo.peerId)
      node1.switch.isConnected(otherNodes[8].switch.peerInfo.peerId)
      node1.switch.isConnected(otherNodes[14].switch.peerInfo.peerId)
      node1.switch.isConnected(otherNodes[20].switch.peerInfo.peerId) == false

    # Stop all nodes
    var stopFutures = @[node1.stop()]
    for node in otherNodes:
      stopFutures.add(node.stop())
    await allFutures(stopFutures)

  asyncTest "Messages fails with wrong key path":
    let nodeKey1 = generateSecp256k1Key()

    expect ResultDefect:
      # gibberish
      discard newTestWakuNode(
        nodeKey1,
        wsBindPort = Port(8000),
        wssEnabled = true,
        secureKey = "../../waku/node/key_dummy.txt",
      )

  asyncTest "Peer info updates with correct announced addresses":
    let
      nodeKey = generateSecp256k1Key()
      bindIp = parseIpAddress("0.0.0.0")
      bindPort = Port(0)
      extIp = Opt.some(getPrimaryIPAddr())
      extPort = Opt.some(Port(61008))
      # tcp-only: asserts exact single listen addr; quic variant below
      node =
        newTestWakuNode(nodeKey, bindIp, bindPort, extIp, extPort, quicEnabled = false)

    let
      bindEndpoint = MultiAddress.init(bindIp, tcpProtocol, bindPort)
      announcedEndpoint = MultiAddress.init(extIp.get(), tcpProtocol, extPort.get())

    check:
      # Check that underlying peer info contains only bindIp before starting
      node.switch.peerInfo.listenAddrs.len == 1
      node.switch.peerInfo.listenAddrs.contains(bindEndpoint)
      # Underlying peer info has not updated addrs before starting
      node.switch.peerInfo.addrs.len == 0

      node.announcedAddresses.len == 1
      node.announcedAddresses.contains(announcedEndpoint)

    await node.start()

    check:
      node.started
      # The port-0 listen addr is replaced by the port the OS assigned
      node.switch.peerInfo.listenAddrs.len == 1
      $node.switch.peerInfo.listenAddrs[0] != $bindEndpoint
      ($node.switch.peerInfo.listenAddrs[0]).startsWith("/ip4/0.0.0.0/tcp/")
      # Check that underlying peer info is updated with announced address
      node.switch.peerInfo.addrs.len == 1
      node.switch.peerInfo.addrs.contains(announcedEndpoint)

    await node.stop()

  asyncTest "Peer info updates with correct announced addresses (QUIC)":
    # dual-stack node announces both tcp and quic-v1
    let
      nodeKey = generateSecp256k1Key()
      bindIp = parseIpAddress("0.0.0.0")
      bindPort = Port(0)
      extIp = Opt.some(getPrimaryIPAddr())
      extPort = Opt.some(Port(61008))
      node =
        newTestWakuNode(nodeKey, bindIp, bindPort, extIp, extPort, quicEnabled = true)

    let tcpAnnounced = MultiAddress.init(extIp.get(), tcpProtocol, extPort.get())

    check:
      node.announcedAddresses.len >= 2
      node.announcedAddresses.contains(tcpAnnounced)
      node.announcedAddresses.anyIt("/quic-v1" in $it)

    await node.start()

    check:
      node.started
      node.switch.peerInfo.addrs.len >= 2
      node.switch.peerInfo.addrs.contains(tcpAnnounced)
      node.switch.peerInfo.addrs.anyIt("/quic-v1" in $it)

    await node.stop()

  asyncTest "Dual-stack nodes connect over QUIC":
    let
      nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(nodeKey1, quicEnabled = true)
      nodeKey2 = generateSecp256k1Key()
      node2 = newTestWakuNode(nodeKey2, quicEnabled = true)

    await allFutures(node1.start(), node2.start())

    await node1.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])

    let conns = node1.switch.connManager.getConnections().getOrDefault(
        node2.switch.peerInfo.peerId
      )
    check conns.len >= 1
    let obAddr = conns[0].connection.observedAddr.valueOr:
      raiseAssert "connection has no observed address"
    check:
      "/udp/" in $obAddr
      "/tcp/" notin $obAddr

    await allFutures(node1.stop(), node2.stop())

  asyncTest "A QUIC-v1 node address given as a string is parsed and dialed":
    ## This is the path of a configured entry node or static node. The address
    ## string goes through parsePeerInfo before the dial.
    let
      node1 = newTestWakuNode(generateSecp256k1Key(), quicEnabled = true)
      node2 = newTestWakuNode(generateSecp256k1Key(), quicEnabled = true)

    await allFutures(node1.start(), node2.start())

    let quicAddrs = node2.switch.peerInfo.addrs.filterIt("/quic-v1" in $it)
    require quicAddrs.len >= 1
    let quicNode = $quicAddrs[0] & "/p2p/" & $node2.switch.peerInfo.peerId

    # The peer manager does this parse first. If the parse is not correct, the
    # peer manager writes "Couldn't parse node info" to the log and does not
    # dial the node.
    let parsed = parsePeerInfo(quicNode)
    if parsed.isErr():
      checkpoint("parsePeerInfo: " & parsed.error)
    check parsed.isOk()

    await node1.connectToNodes(@[quicNode], source = "static")

    let conns = node1.switch.connManager.getConnections().getOrDefault(
        node2.switch.peerInfo.peerId
      )
    check conns.len >= 1
    if conns.len >= 1:
      let obAddr = conns[0].connection.observedAddr.valueOr:
        raiseAssert "connection has no observed address"
      check "/udp/" in $obAddr

    await allFutures(node1.stop(), node2.stop())

  asyncTest "Node can use dns4 in announced addresses":
    let
      nodeKey = generateSecp256k1Key()
      bindIp = parseIpAddress("0.0.0.0")
      bindPort = Port(61010)
      extIp = Opt.some(getPrimaryIPAddr())
      extPort = Opt.some(Port(61012))
      domainName = "example.com"
      expectedDns4Addr =
        MultiAddress.init("/dns4/" & domainName & "/tcp/" & $(extPort.get())).get()
      node = newTestWakuNode(
        nodeKey, bindIp, bindPort, extIp, extPort, dns4DomainName = Opt.some(domainName)
      )

    check:
      # dual-stack also adds a dns4 quic addr, don't assert exact count
      node.announcedAddresses.len >= 1
      node.announcedAddresses.contains(expectedDns4Addr)

  asyncTest "Node uses dns4 resolved ip in announced addresses if no extIp is provided":
    let
      nodeKey = generateSecp256k1Key()
      bindIp = parseIpAddress("0.0.0.0")
      bindPort = Port(0)

      domainName = "status.im"

    let resolvedIp = (
      await dnsResolve(
        domainName, defaultTestKernelConf().nodeConf.transport.dnsNameServers
      )
    ).valueOr:
      raiseAssert "DNS resolution failed: " & error
    # A dns4 name must give an IPv4 answer whatever the host's address ordering.
    check parseIpAddress(resolvedIp).family == IpAddressFamily.IPv4
    let node = newTestWakuNode(
      nodeKey,
      bindIp,
      bindPort,
      extIp = Opt.some(parseIpAddress(resolvedIp)),
      dns4DomainName = Opt.some(domainName),
    )

    var ipStr = ""
    var enrIp = node.enr.tryGet("ip", array[4, byte])

    if enrIp.isSome():
      ipStr &= $ipv4(enrIp.get())

    # Check that the IP filled is the one received by the DNS lookup
    # As IPs may change, we check that it's not empty, not the 0 IP and not localhost
    check:
      ipStr.len() > 0
      not ipStr.contains("0.0.0.0")
      not ipStr.contains("127.0.0.1")

  asyncTest "dns4 resolution through name servers fails for inexistent and invalid domains":
    let
      inexistentDomain = "thisdomain.invalid"
      invalidDomain = ""
      expectedError = "Could not resolve IP from DNS: empty response"
      # Explicit servers keep this case on the `DnsResolver` path now that the
      # default is the host's resolver.
      nameServers = @[parseIpAddress("1.1.1.1"), parseIpAddress("1.0.0.1")]

    let inexistentRes = await dnsResolve(inexistentDomain, nameServers)
    let invalidRes = await dnsResolve(invalidDomain, nameServers)

    check:
      inexistentRes.isErr()
      inexistentRes.error == expectedError
      invalidRes.isErr()
      invalidRes.error == expectedError

  asyncTest "dns4 resolution through the host resolver answers like a name server":
    let noNameServers: seq[IpAddress] = @[]

    let resolvedIp = (await dnsResolve("localhost", noNameServers)).valueOr:
      raiseAssert "DNS resolution failed: " & error
    let inexistentRes = await dnsResolve("thisdomain.invalid", noNameServers)
    let invalidRes = await dnsResolve("", noNameServers)

    check:
      resolvedIp in ["127.0.0.1", "::1"]
      inexistentRes.isErr()
      inexistentRes.error == "Could not resolve IP from DNS: empty response"
      invalidRes.isErr()
      invalidRes.error == "Could not resolve IP from DNS: empty response"

  asyncTest "Agent string is set and advertised correctly":
    let
      # custom agent string
      expectedAgentString1 = "node1-agent-string"

      # bump when updating nim-libp2p (2.0.0 default AgentVersion is "nim-libp2p")
      expectedAgentString2 = "nim-libp2p"
    let
      # node with custom agent string
      nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(nodeKey1, agentString = Opt.some(expectedAgentString1))

      # node with default agent string from libp2p
      nodeKey2 = generateSecp256k1Key()
      node2 = newTestWakuNode(nodeKey2)

    await node1.start()
    (await node1.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    await node2.start()
    (await node2.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    await node1.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])
    await node2.connectToNodes(@[node1.switch.peerInfo.toRemotePeerInfo()])

    let node1Agent =
      node2.switch.peerStore[AgentBook][node1.switch.peerInfo.toRemotePeerInfo().peerId]
    let node2Agent =
      node1.switch.peerStore[AgentBook][node2.switch.peerInfo.toRemotePeerInfo().peerId]

    check:
      node1Agent == expectedAgentString1
      node2Agent == expectedAgentString2

    await allFutures(node1.stop(), node2.stop())

  asyncTest "Custom multiaddresses are set and advertised correctly":
    let
      # custom multiaddress
      expectedMultiaddress1 = MultiAddress.init("/ip4/200.200.200.200/tcp/1234").get()

    # Note: this could have been done with a single node, but it is useful to
    # have two nodes to check that the multiaddress is advertised correctly
    let
      # node with custom multiaddress
      nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(nodeKey1, extMultiAddrs = @[expectedMultiaddress1])

      # node with default multiaddress
      nodeKey2 = generateSecp256k1Key()
      node2 = newTestWakuNode(nodeKey2)

    await node1.start()
    (await node1.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    await node2.start()
    (await node2.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    await node1.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])
    await node2.connectToNodes(@[node1.switch.peerInfo.toRemotePeerInfo()])

    let node1MultiAddrs = node2.switch.peerStore[AddressBook][
      node1.switch.peerInfo.toRemotePeerInfo().peerId
    ]

    check:
      node1MultiAddrs.contains(expectedMultiaddress1)

    await allFutures(node1.stop(), node2.stop())

  asyncTest "isReady only raises CancelledError and is true without RLN":
    let node = newTestWakuNode(generateSecp256k1Key())

    let readyFut = node.isReady()
    static:
      doAssert typeof(readyFut) is Future[bool].Raising([CancelledError])

    check:
      await readyFut
