{.used.}

import
  results,
  std/[strformat, importutils],
  stew/byteutils,
  testutils/unittests,
  chronicles,
  chronos,
  libp2p/switch,
  libp2p/protocols/pubsub/pubsub,
  brokers/broker_context

import
  logos_delivery/waku/rln/types as rln_api_types,
  logos_delivery/waku/[
    waku_core,
    waku_node,
    waku_relay,
    rln,
    rln/rln_plugin,
    rln/markers,
    rln/rln_evm/protocol_types,
    rln/rln_evm/constants,
  ],
  ../testlib/[wakucore, wakunode, testasync, testutils],
  ./utils_onchain,
  ./rln/waku_rln_relay_utils

proc waitForNullifierLog(rln: RlnEvm, expectedLen: int): Future[bool] {.async.} =
  ## Helper function
  for i in 0 .. 100: # Try for up to 50 seconds (100 * 500ms)
    if rln.nullifierLog.len() == expectedLen:
      return true
    await sleepAsync(500.millis)
  return false

procSuite "WakuNode - RLN relay":
  # NOTE: we set the rlnRelayUserMessageLimit to 1 to make the tests easier to reason about
  var manager {.threadVar.}: RlnEvmGroupManager

  setup:
    waitFor runSharedAnvil()
    manager = waitFor setupRlnEvm(deployContracts = false)

  asyncTest "testing rln-relay with valid proof":
    var node1, node2, node3: WakuNode # publisher node
    var rln1, rln2, rln3: RlnEvm
    let contentTopic = ContentTopic("/waku/2/default-content/proto")
    # set up three nodes
    lockNewGlobalBrokerContext:
      let nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(nodeKey1)
      (await node1.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"

      # mount rlnrelay in off-chain mode
      let wakuRlnConfig1 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(1))

      rln1 = await node1.mountOnchainRln(wakuRlnConfig1)
      await node1.start()

      # Registration is mandatory before sending messages with rln-relay
      let manager1 = cast[RlnEvmGroupManager](rln1.groupManager)
      let idCredentials1 = generateCredentials()

      (await manager1.register(idCredentials1, UserMessageLimit(20))).isOkOr:
        assert false, "error returned when calling register: " & error

      let rootUpdated1 = await manager1.updateRoots()
      info "Updated root for node1", rootUpdated1

    lockNewGlobalBrokerContext:
      # Relay node
      let nodeKey2 = generateSecp256k1Key()
      node2 = newTestWakuNode(nodeKey2)

      (await node2.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      # mount rlnrelay in off-chain mode
      let wakuRlnConfig2 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(2))

      rln2 = await node2.mountOnchainRln(wakuRlnConfig2)
      await node2.start()

      let manager2 = cast[RlnEvmGroupManager](rln2.groupManager)
      let rootUpdated2 = await manager2.updateRoots()
      info "Updated root for node2", rootUpdated2

    lockNewGlobalBrokerContext:
      # Subscriber
      let nodeKey3 = generateSecp256k1Key()
      node3 = newTestWakuNode(nodeKey3)

      (await node3.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"

      let wakuRlnConfig3 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(3))

      rln3 = await node3.mountOnchainRln(wakuRlnConfig3)
      await node3.start()

      let manager3 = cast[RlnEvmGroupManager](rln3.groupManager)
      let rootUpdated3 = await manager3.updateRoots()
      info "Updated root for node3", rootUpdated3

    # connect them together
    await node1.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])
    await node3.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])

    var completionFut = newFuture[bool]()
    proc relayHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      info "The received topic:", topic
      if topic == DefaultPubsubTopic:
        completionFut.complete(true)

    proc simpleHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    node1.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic in node1: " & $error
    node2.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic in node2: " & $error

    ## Subscribe to the relay topic to add the custom relay handler defined above
    node3.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), relayHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic: " & $error
    checkUntilTimeout:
      node1.hasMeshPeer(DefaultPubsubTopic, node2.switch.peerInfo.peerId)
      node2.hasMeshPeer(DefaultPubsubTopic, node3.switch.peerInfo.peerId)

    # prepare the message payload
    let payload = "Hello".toBytes()

    # prepare the epoch
    var message =
      WakuMessage(payload: @payload, contentTopic: contentTopic, timestamp: now())
    message = (
      await rln1.unsafeAppendRLNProof(message, rln1.getCurrentEpoch(), MessageId(0))
    ).valueOr:
      raiseAssert $error

    info " Nodes participating in the test",
      node1 = shortLog(node1.switch.peerInfo.peerId),
      node2 = shortLog(node2.switch.peerInfo.peerId),
      node3 = shortLog(node3.switch.peerInfo.peerId)

    ## node1 publishes a message with a rate limit proof, the message is then relayed to node2 which in turn
    ## verifies the rate limit proof of the message and relays the message to node3
    ## verification at node2 occurs inside a topic validator which is installed as part of the waku-rln-relay mount proc
    discard await node1.publish(Opt.some(DefaultPubsubTopic), message)
    assert (await completionFut.withTimeout(15.seconds)), "completionFut timed out"

    await node1.stop()
    await node2.stop()
    await node3.stop()

  asyncTest "testing rln-relay is applied in all rln shards/content topics":
    # create 3 nodes
    var node1, node2, node3: WakuNode
    var rln1, rln2, rln3: RlnEvm
    lockNewGlobalBrokerContext:
      let nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(nodeKey1)
      (await node1.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      let wakuRlnConfig1 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(1))
      rln1 = await node1.mountOnchainRln(wakuRlnConfig1)
      await node1.start()
      let manager1 = cast[RlnEvmGroupManager](rln1.groupManager)
      let idCredentials1 = generateCredentials()

      (await manager1.register(idCredentials1, UserMessageLimit(20))).isOkOr:
        assert false, "error returned when calling register: " & error

      let rootUpdated1 = await manager1.updateRoots()
      info "Updated root for node", node = 1, rootUpdated = rootUpdated1
    lockNewGlobalBrokerContext:
      let nodeKey2 = generateSecp256k1Key()
      node2 = newTestWakuNode(nodeKey2)
      (await node2.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      let wakuRlnConfig2 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(2))
      rln2 = await node2.mountOnchainRln(wakuRlnConfig2)
      await node2.start()
      let manager2 = cast[RlnEvmGroupManager](rln2.groupManager)
      let idCredentials2 = generateCredentials()

      (await manager2.register(idCredentials2, UserMessageLimit(20))).isOkOr:
        assert false, "error returned when calling register: " & error

      let rootUpdated2 = await manager2.updateRoots()
      info "Updated root for node", node = 2, rootUpdated = rootUpdated2
    lockNewGlobalBrokerContext:
      let nodeKey3 = generateSecp256k1Key()
      node3 = newTestWakuNode(nodeKey3)
      (await node3.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      let wakuRlnConfig3 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(3))
      rln3 = await node3.mountOnchainRln(wakuRlnConfig3)
      await node3.start()
      let manager3 = cast[RlnEvmGroupManager](rln3.groupManager)
      let idCredentials3 = generateCredentials()

      (await manager3.register(idCredentials3, UserMessageLimit(20))).isOkOr:
        assert false, "error returned when calling register: " & error

      let rootUpdated3 = await manager3.updateRoots()
      info "Updated root for node", node = 3, rootUpdated = rootUpdated3

    let shards =
      @[RelayShard(clusterId: 0, shardId: 0), RelayShard(clusterId: 0, shardId: 1)]
    let contentTopics = @[
      ContentTopic("/waku/2/content-topic-a/proto"),
      ContentTopic("/waku/2/content-topic-b/proto"),
    ]

    # connect them together
    await node1.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])
    await node3.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])

    var rxMessagesTopic1 = 0
    var rxMessagesTopic2 = 0
    proc relayHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      info "relayHandler. The received topic:", topic
      if topic == $shards[0]:
        rxMessagesTopic1 = rxMessagesTopic1 + 1
      elif topic == $shards[1]:
        rxMessagesTopic2 = rxMessagesTopic2 + 1

    proc simpleHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    node1.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic in node1: " & $error
    node2.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic in node2: " & $error

    # mount the relay handlers
    node3.subscribe((kind: PubsubSub, topic: $shards[0]), relayHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic: " & $error
    node3.subscribe((kind: PubsubSub, topic: $shards[1]), relayHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic: " & $error
    checkUntilTimeout:
      node1.hasMeshPeer($shards[0], node2.switch.peerInfo.peerId)
      node2.hasMeshPeer($shards[0], node3.switch.peerInfo.peerId)
      node2.hasGossipsubPeer($shards[1], node3.switch.peerInfo.peerId)

    # generate some messages with rln proofs first. generating
    # the proof takes some time, so this is done before publishing
    # to avoid blocking the test
    var messages1: seq[WakuMessage] = @[]
    var messages2: seq[WakuMessage] = @[]

    for i in 0 ..< 3:
      var message = WakuMessage(
        payload: ("Payload_" & $i).toBytes(),
        timestamp: now(),
        contentTopic: contentTopics[0],
      )

      message = (
        await rln1.unsafeAppendRLNProof(
          message, rln1.getCurrentEpoch(), MessageId(i.uint8)
        )
      ).valueOr:
        raiseAssert $error
      messages1.add(message)

    for i in 0 ..< 3:
      var message = WakuMessage(
        payload: ("Payload_" & $i).toBytes(),
        timestamp: now(),
        contentTopic: contentTopics[1],
      )

      message = (
        await rln2.unsafeAppendRLNProof(
          message, rln2.getCurrentEpoch(), MessageId(i.uint8)
        )
      ).valueOr:
        raiseAssert $error
      messages2.add(message)

    # publish 3 messages from node[0] (last 2 are spam, window is 10 secs)
    # publish 3 messages from node[1] (last 2 are spam, window is 10 secs)
    for msg in messages1:
      discard await node1.publish(Opt.some($shards[0]), msg)
    for msg in messages2:
      discard await node2.publish(Opt.some($shards[1]), msg)

    # wait for gossip to propagate
    checkUntilTimeout:
      rxMessagesTopic1 == 3
      rxMessagesTopic2 == 3

    # check that node[2] got messages from both topics
    # and that rln was applied (just 1 msg is rx, rest are spam)
    check:
      rxMessagesTopic1 == 3
      rxMessagesTopic2 == 3

    await node1.stop()
    await node2.stop()
    await node3.stop()

  asyncTest "testing rln-relay with invalid proof":
    var node1, node2, node3: WakuNode
    var rln1, rln2, rln3: RlnEvm
    let contentTopic = ContentTopic("/waku/2/default-content/proto")
    lockNewGlobalBrokerContext:
      # publisher node
      let nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(nodeKey1)
      (await node1.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"

      # mount rlnrelay in off-chain mode
      let wakuRlnConfig1 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(1))

      rln1 = await node1.mountOnchainRln(wakuRlnConfig1)
      await node1.start()

      let manager1 = cast[RlnEvmGroupManager](rln1.groupManager)
      let idCredentials1 = generateCredentials()

      (await manager1.register(idCredentials1, UserMessageLimit(20))).isOkOr:
        assert false, "error returned when calling register: " & error

      let rootUpdated1 = await manager1.updateRoots()
      info "Updated root for node1", rootUpdated1
    lockNewGlobalBrokerContext:
      # Relay node
      let nodeKey2 = generateSecp256k1Key()
      node2 = newTestWakuNode(nodeKey2)
      (await node2.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      # mount rlnrelay in off-chain mode
      let wakuRlnConfig2 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(2))

      rln2 = await node2.mountOnchainRln(wakuRlnConfig2)
      await node2.start()

      let manager2 = cast[RlnEvmGroupManager](rln2.groupManager)
      let rootUpdated2 = await manager2.updateRoots()
      info "Updated root for node2", rootUpdated2
    lockNewGlobalBrokerContext:
      # Subscriber
      let nodeKey3 = generateSecp256k1Key()
      node3 = newTestWakuNode(nodeKey3)
      (await node3.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"

      let wakuRlnConfig3 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(3))

      rln3 = await node3.mountOnchainRln(wakuRlnConfig3)
      await node3.start()

      let manager3 = cast[RlnEvmGroupManager](rln3.groupManager)
      let rootUpdated3 = await manager3.updateRoots()
      info "Updated root for node3", rootUpdated3

    # connect them together
    await node1.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])
    await node3.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])

    # define a custom relay handler
    var completionFut = newFuture[bool]()
    proc relayHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      info "The received topic:", topic
      if topic == DefaultPubsubTopic:
        completionFut.complete(true)

    proc simpleHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    node1.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic in node1: " & $error
    node2.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic in node2: " & $error

    # mount the relay handler
    node3.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), relayHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic: " & $error
    checkUntilTimeout:
      node1.hasMeshPeer(DefaultPubsubTopic, node2.switch.peerInfo.peerId)
      node2.hasMeshPeer(DefaultPubsubTopic, node3.switch.peerInfo.peerId)

    # prepare the message payload
    let payload = "valid".toBytes()
    # prepare the epoch
    let epoch = rln1.getCurrentEpoch()

    var message =
      WakuMessage(payload: @payload, contentTopic: DefaultPubsubTopic, timestamp: now())

    message = (await rln1.unsafeAppendRLNProof(message, epoch, MessageId(0))).valueOr:
      raiseAssert "Failed to append rln proof: " & $error

    # message.payload = "Invalid".toBytes()
    message.proof[0] = message.proof[0] xor 0x01

    discard await node1.publish(Opt.some(DefaultPubsubTopic), message)

    check:
      # the relayHandler of node3 never gets called
      (await completionFut.withTimeout(10.seconds)) == false

    await node1.stop()
    await node2.stop()
    await node3.stop()

  asyncTest "testing rln-relay double-signaling detection":
    var node1, node2, node3: WakuNode
    var rln1, rln2, rln3: RlnEvm
    let contentTopic = ContentTopic("/waku/2/default-content/proto")
    lockNewGlobalBrokerContext:
      # publisher node
      let nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(nodeKey1)
      (await node1.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"

      # mount rlnrelay in off-chain mode
      let wakuRlnConfig1 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(1))

      rln1 = await node1.mountOnchainRln(wakuRlnConfig1)
      await node1.start()

      # Registration is mandatory before sending messages with rln-relay
      let manager1 = cast[RlnEvmGroupManager](rln1.groupManager)
      let idCredentials1 = generateCredentials()

      (await manager1.register(idCredentials1, UserMessageLimit(20))).isOkOr:
        assert false, "error returned when calling register: " & error

      let rootUpdated1 = await manager1.updateRoots()
      info "Updated root for node1", rootUpdated1
    lockNewGlobalBrokerContext:
      # Relay node
      let nodeKey2 = generateSecp256k1Key()
      node2 = newTestWakuNode(nodeKey2)
      (await node2.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"

      # mount rlnrelay in off-chain mode
      let wakuRlnConfig2 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(2))

      rln2 = await node2.mountOnchainRln(wakuRlnConfig2)
      await node2.start()

      # Registration is mandatory before sending messages with rln-relay
      let manager2 = cast[RlnEvmGroupManager](rln2.groupManager)
      let rootUpdated2 = await manager2.updateRoots()
      info "Updated root for node2", rootUpdated2
    lockNewGlobalBrokerContext:
      # Subscriber
      let nodeKey3 = generateSecp256k1Key()
      node3 = newTestWakuNode(nodeKey3)
      (await node3.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"

      # mount rlnrelay in off-chain mode
      let wakuRlnConfig3 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(3))

      rln3 = await node3.mountOnchainRln(wakuRlnConfig3)
      await node3.start()

      # Registration is mandatory before sending messages with rln-relay
      let manager3 = cast[RlnEvmGroupManager](rln3.groupManager)
      let rootUpdated3 = await manager3.updateRoots()
      info "Updated root for node3", rootUpdated3

    # connect the nodes together node1 <-> node2 <-> node3
    await node1.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])
    await node3.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])

    # get the current epoch time
    let epoch_1 = rln1.getCurrentEpoch()

    #  create some messages with rate limit proofs
    var
      wm1 = WakuMessage(
        payload: "message 1".toBytes(),
        timestamp: now(),
        contentTopic: DefaultPubsubTopic,
      )
      # another message in the same epoch as wm1, it will break the messaging rate limit
      wm2 = WakuMessage(
        payload: "message 2".toBytes(),
        timestamp: now(),
        contentTopic: DefaultPubsubTopic,
      )
      #  wm3 points to the next epoch

    checkUntilTimeout:
      rln1.getCurrentEpoch() != epoch_1
    let epoch_2 = rln1.getCurrentEpoch()

    var
      wm3 = WakuMessage(
        payload: "message 3".toBytes(),
        timestamp: now(),
        contentTopic: DefaultPubsubTopic,
      )
      wm4 = WakuMessage(
        payload: "message 4".toBytes(),
        timestamp: now(),
        contentTopic: DefaultPubsubTopic,
      )

    wm1 = (await rln1.unsafeAppendRLNProof(wm1, epoch_1, MessageId(0))).valueOr:
      raiseAssert $error
    wm2 = (await rln1.unsafeAppendRLNProof(wm2, epoch_1, MessageId(0))).valueOr:
      raiseAssert $error

    wm3 = (await rln1.unsafeAppendRLNProof(wm3, epoch_2, MessageId(2))).valueOr:
      raiseAssert $error

    #  relay handler for node3
    var completionFut1 = newFuture[bool]()
    var completionFut2 = newFuture[bool]()
    var completionFut3 = newFuture[bool]()
    var completionFut4 = newFuture[bool]()
    proc relayHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      info "The received topic:", topic
      if topic == DefaultPubsubTopic:
        if msg == wm1:
          completionFut1.complete(true)
        if msg == wm2:
          completionFut2.complete(true)
        if msg.payload == wm3.payload:
          completionFut3.complete(true)
        if msg.payload == wm4.payload:
          completionFut4.complete(true)

    proc simpleHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    node1.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic in node1: " & $error
    node2.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic in node2: " & $error

    # mount the relay handler for node3
    node3.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), relayHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic: " & $error
    checkUntilTimeout:
      node1.hasMeshPeer(DefaultPubsubTopic, node2.switch.peerInfo.peerId)
      node2.hasMeshPeer(DefaultPubsubTopic, node3.switch.peerInfo.peerId)

    ## node1 publishes and relays 4 messages to node2
    ## verification at node2 occurs inside a topic validator which is installed as part of the waku-rln-relay mount proc
    ## node2 relays either of wm1 or wm2 to node3, depending on which message arrives at node2 first
    ## node2 should detect either of wm1 or wm2 as spam and not relay it
    ## node2 should relay wm3 to node3
    ## node2 should not relay wm4 because it has no valid rln proof
    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm1)
    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm2)
    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm3)
    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm4)

    let
      res1 = completionFut1.withTimeout(10.seconds)
      res2 = completionFut2.withTimeout(10.seconds)
      res3 = completionFut3.withTimeout(10.seconds)
      res4 = completionFut4.withTimeout(10.seconds)

    check:
      ((await res1) and (await res2)) == false
        # either of the wm1 and wm2 is found as spam hence not relayed
      (await res3) == true
      (await res4) == false

    await node1.stop()
    await node2.stop()
    await node3.stop()

  xasyncTest "clearNullifierLog: should clear epochs > MaxEpochGap":
    ## This is skipped because is flaky and made CI randomly fail but is useful to run manually
    # Given two nodes
    var node1, node2: WakuNode
    var rln1, rln2: RlnEvm
    let
      contentTopic = ContentTopic("/waku/2/default-content/proto")
      shardSeq = @[DefaultRelayShard]
      epochSizeSec: uint64 = 5 # This means rlnMaxEpochGap = 4
    lockNewGlobalBrokerContext:
      let nodeKey1 = generateSecp256k1Key()
      node1 = newTestWakuNode(nodeKey1)
      (await node1.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      let wakuRlnConfig1 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(1))
      rln1 = await node1.mountOnchainRln(wakuRlnConfig1)
      await node1.start()

      # Registration is mandatory before sending messages with rln-relay
      let manager1 = cast[RlnEvmGroupManager](rln1.groupManager)
      let idCredentials1 = generateCredentials()

      (waitFor manager1.register(idCredentials1, UserMessageLimit(20))).isOkOr:
        assert false, "error returned when calling register: " & error

      let rootUpdated1 = waitFor manager1.updateRoots()
      info "Updated root for node1", rootUpdated1
    lockNewGlobalBrokerContext:
      let nodeKey2 = generateSecp256k1Key()
      node2 = newTestWakuNode(nodeKey2)
      (await node2.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      let wakuRlnConfig2 =
        getWakuRlnConfig(manager = manager, index = MembershipIndex(2))
      rln2 = await node2.mountOnchainRln(wakuRlnConfig2)
      await node2.start()

      # Registration is mandatory before sending messages with rln-relay
      let manager2 = cast[RlnEvmGroupManager](rln2.groupManager)
      let rootUpdated2 = waitFor manager2.updateRoots()
      info "Updated root for node2", rootUpdated2

    # Given the two nodes are started and connected
    await node1.connectToNodes(@[node2.switch.peerInfo.toRemotePeerInfo()])

    # Given some messages
    var
      wm1 =
        WakuMessage(payload: "message 1".toBytes(), contentTopic: DefaultPubsubTopic)
      wm2 =
        WakuMessage(payload: "message 2".toBytes(), contentTopic: DefaultPubsubTopic)
      wm3 =
        WakuMessage(payload: "message 3".toBytes(), contentTopic: DefaultPubsubTopic)
      wm4 =
        WakuMessage(payload: "message 4".toBytes(), contentTopic: DefaultPubsubTopic)
      wm5 =
        WakuMessage(payload: "message 5".toBytes(), contentTopic: DefaultPubsubTopic)
      wm6 =
        WakuMessage(payload: "message 6".toBytes(), contentTopic: DefaultPubsubTopic)

    # And node2 mounts a relay handler that completes the respective future when a message is received
    var
      completionFut1 = newFuture[bool]()
      completionFut2 = newFuture[bool]()
      completionFut3 = newFuture[bool]()
      completionFut4 = newFuture[bool]()
      completionFut5 = newFuture[bool]()
      completionFut6 = newFuture[bool]()
    proc relayHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      info "The received topic:", topic
      if topic == DefaultPubsubTopic:
        if msg == wm1:
          completionFut1.complete(true)
        if msg == wm2:
          completionFut2.complete(true)
        if msg == wm3:
          completionFut3.complete(true)
        if msg == wm4:
          completionFut4.complete(true)
        if msg == wm5:
          completionFut5.complete(true)
        if msg == wm6:
          completionFut6.complete(true)

    node2.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), relayHandler).isOkOr:
      assert false, "Failed to subscribe to pubsub topic: " & $error

    # Given all messages have an rln proof and are published by the node 1
    let publishSleepDuration: Duration = 5000.millis
    let epoch_1 = rln1.calcEpoch(epochTime().float64)
    let epoch_2 = rln1.calcEpoch(epochTime().float64 + rln1.rlnEpochSizeSec.float64 * 1)
    let epoch_3 = rln1.calcEpoch(epochTime().float64 + rln1.rlnEpochSizeSec.float64 * 2)
    let epoch_4 = rln1.calcEpoch(epochTime().float64 + rln1.rlnEpochSizeSec.float64 * 3)
    let epoch_5 = rln1.calcEpoch(epochTime().float64 + rln1.rlnEpochSizeSec.float64 * 4)

    # Epoch 1
    wm1 = (await rln1.unsafeAppendRLNProof(wm1, epoch_1, MessageId(0))).valueOr:
      raiseAssert $error

    # Message wm2 is published in the same epoch as wm1, so it'll be considered spam
    wm2 = (await rln1.unsafeAppendRLNProof(wm2, epoch_1, MessageId(0))).valueOr:
      raiseAssert $error

    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm1)
    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm2)
    await sleepAsync(publishSleepDuration)
    check:
      await rln1.waitForNullifierLog(0)
      await rln2.waitForNullifierLog(1)

    # Epoch 2

    wm3 = (await rln1.unsafeAppendRLNProof(wm3, epoch_2, MessageId(0))).valueOr:
      raiseAssert $error

    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm3)

    await sleepAsync(publishSleepDuration)

    check:
      await rln1.waitForNullifierLog(0)
      await rln2.waitForNullifierLog(2)

    # Epoch 3
    wm4 = (await rln1.unsafeAppendRLNProof(wm4, epoch_3, MessageId(0))).valueOr:
      raiseAssert $error

    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm4)
    await sleepAsync(publishSleepDuration)
    check:
      await rln1.waitForNullifierLog(0)
      await rln2.waitForNullifierLog(3)

    # Epoch 4
    wm5 = (await rln1.unsafeAppendRLNProof(wm5, epoch_4, MessageId(0))).valueOr:
      raiseAssert $error

    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm5)
    await sleepAsync(publishSleepDuration)
    check:
      await rln1.waitForNullifierLog(0)
      await rln2.waitForNullifierLog(4)

    # Epoch 5
    wm6 = (await rln1.unsafeAppendRLNProof(wm6, epoch_5, MessageId(0))).valueOr:
      raiseAssert $error

    discard await node1.publish(Opt.some(DefaultPubsubTopic), wm6)
    await sleepAsync(publishSleepDuration)
    check:
      await rln1.waitForNullifierLog(0)
      await rln2.waitForNullifierLog(4)

    # Then the node 2 should have cleared the nullifier log for epochs > MaxEpochGap
    # Therefore, with 4 max epochs, the first 4 messages will be published (except wm2, which shares epoch with wm1)
    check:
      (await completionFut1.waitForResult()).value() == true
      (await completionFut2.waitForResult()).isErr()
      (await completionFut3.waitForResult()).value() == true
      (await completionFut4.waitForResult()).value() == true
      (await completionFut5.waitForResult()).value() == true
      (await completionFut6.waitForResult()).value() == true

    # Cleanup
    waitFor allFutures(node1.stop(), node2.stop())

  asyncTest "proof generator retries with force-refresh when initial proof has stale root":
    ## Exercises the root-refresh retry in the on-chain backend's `generateProof`:
    ## when the cached Merkle proof path produces a proof with a root that
    ## validateRoot rejects, the generator must force-refresh the path and
    ## return a proof whose root is in the valid-roots window.
    lockNewGlobalBrokerContext:
      let nodeKey = generateSecp256k1Key()
      let node = newTestWakuNode(nodeKey)
      (await node.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"

      let wakuRlnConfig = getWakuRlnConfig(
        manager = manager,
        index = MembershipIndex(1),
        epochSizeSec = 600,
        userMessageLimit = 20,
      )
      let rln = await node.mountOnchainRln(wakuRlnConfig)
      await node.start()

      let rlnManager = cast[RlnEvmGroupManager](rln.groupManager)
      let idCredentials = generateCredentials()
      (await rlnManager.register(idCredentials, UserMessageLimit(20))).isOkOr:
        assert false, "Failed to register: " & error

      let rootUpdated = await rlnManager.updateRoots()
      info "Updated root", rootUpdated

      let proofRes = await rlnManager.fetchMerkleProofElements()
      assert proofRes.isOk(), "failed to fetch merkle proof: " & proofRes.error
      let goodCache = proofRes.get()
      rlnManager.merkleProofCache = goodCache

      # Corrupt the cache so the first generateRLNProof inside the generator
      # produces a proof with a Merkle root that is not in the valid-roots window.
      # The generator must detect this via validateRoot, force-refresh, and retry.
      rlnManager.merkleProofCache = newSeq[byte](goodCache.len)

      let msg = fakeWakuMessage()
      let proofResult = await node.rlnPlugin.get().generateProof(msg)

      check proofResult.isOk()
      # The force-refresh inside the generator restored the correct path
      check rlnManager.merkleProofCache == goodCache
      # The returned proof carries a Merkle root that is in the valid-roots window
      let rlnProof = RateLimitProof.init(proofResult.get()).get()
      let rootValid = await rln.groupManager.validateRoot(rlnProof.merkleRoot)
      check rootValid

      await node.stop()

proc relayVerdict(
    node: WakuNode, msg: WakuMessage
): Future[pubsub.ValidationResult] {.async.} =
  ## Runs the node's relay validators in order, as gossipsub does on receipt,
  ## to observe the verdict that scores the forwarding peer.
  privateAccess(WakuRelay)
  for (handler, _, _) in node.wakuRelay.wakuValidators:
    let verdict = await handler(DefaultPubsubTopic, msg)
    if verdict != pubsub.ValidationResult.Accept:
      return verdict
  return pubsub.ValidationResult.Accept

proc rlnConfigAt(
    manager: RlnEvmGroupManager, index: MembershipIndex, ethClientUrl: string
): WakuRlnConfig =
  var conf = getWakuRlnConfig(manager = manager, index = index)
  conf.ethClientUrls = @[ethClientUrl]
  return conf

proc messageOnNewRoot(
    manager: RlnEvmGroupManager, ethClientUrl: string
): Future[(RlnEvm, WakuMessage)] {.async.} =
  ## Registers a fresh member on `ethClientUrl`'s chain, which moves the root,
  ## and returns a message proven against that new root.
  var sender: RlnEvm
  lockNewGlobalBrokerContext:
    sender = (
      await RlnEvm.new(
        rlnConfigAt(manager, MembershipIndex(2), ethClientUrl),
        Opt.some(globalBrokerContext()),
      )
    ).valueOr:
      raiseAssert $error
  let senderManager = cast[RlnEvmGroupManager](sender.groupManager)
  (await senderManager.register(generateCredentials(), UserMessageLimit(20))).isOkOr:
    raiseAssert "Failed to register: " & error

  let msg = WakuMessage(
    payload: "proof on new root".toBytes(),
    contentTopic: DefaultContentTopic,
    timestamp: now(),
  )
  let epoch = sender.calcEpoch(msg.timestamp.float64 / 1e9)
  let proven = (await sender.unsafeAppendRLNProof(msg, epoch, MessageId(0))).valueOr:
    raiseAssert "Failed to append rln proof: " & $error
  return (sender, proven)

suite "WakuNode - RLN relay unknown root":
  ## A valid proof on a root the receiver cannot see yet must be ignored, not
  ## rejected: the forwarding peer did nothing wrong.
  var manager {.threadVar.}: RlnEvmGroupManager

  setup:
    waitFor runSharedAnvil()
    manager = waitFor setupRlnEvm(deployContracts = false)

  asyncTest "root newer than the last refresh is ignored within the throttle window":
    var receiver: WakuNode
    var receiverRln: RlnEvm
    lockNewGlobalBrokerContext:
      receiver = newTestWakuNode(generateSecp256k1Key())
      (await receiver.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      receiverRln = await receiver.mountOnchainRln(
        rlnConfigAt(manager, MembershipIndex(1), EthClient)
      )
    let receiverManager = cast[RlnEvmGroupManager](receiverRln.groupManager)

    # An unknown root triggers a refresh, which opens the throttle window.
    check not (await receiverManager.validateRoot(default(MerkleNode)))

    let (sender, msg) = await messageOnNewRoot(manager, EthClient)

    # Registration and proof generation take a while; keep the window open.
    receiverManager.lastRootsRefreshMoment = Moment.now()
    check (await receiver.relayVerdict(msg)) == pubsub.ValidationResult.Ignore

    await sleepAsync(RootsRefreshMinInterval + 200.millis)
    check (await receiver.relayVerdict(msg)) == pubsub.ValidationResult.Accept

    await sender.stop()
    await receiverRln.stop()

  asyncTest "root unknown to a lagging eth RPC is ignored":
    const LaggingPort = 8541
    const LaggingEthClient = fmt"http://127.0.0.1:{LaggingPort}"
    # The fork never sees blocks mined on the main chain after it started.
    let laggingAnvilProc = runAnvil(port = LaggingPort, forkUrl = Opt.some(EthClient))

    var receiver: WakuNode
    var receiverRln: RlnEvm
    lockNewGlobalBrokerContext:
      receiver = newTestWakuNode(generateSecp256k1Key())
      (await receiver.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
      receiverRln = await receiver.mountOnchainRln(
        rlnConfigAt(manager, MembershipIndex(1), LaggingEthClient)
      )
    let receiverManager = cast[RlnEvmGroupManager](receiverRln.groupManager)

    let (sender, msg) = await messageOnNewRoot(manager, EthClient)

    # Let validation refresh the roots, so only the lagging RPC hides the root.
    receiverManager.lastRootsRefreshMoment = default(Moment)
    check (await receiver.relayVerdict(msg)) == pubsub.ValidationResult.Ignore
    check receiverManager.lastRootsRefreshMoment != default(Moment)

    await sender.stop()
    await receiverRln.stop()
    stopAnvil(laggingAnvilProc)

proc pluginWithVerdict(verdict: ProofVerdict): RlnPlugin =
  proc validate(
      message: WakuMessage
  ): Future[Result[rln_api_types.ValidationResult, RlnError]] {.async.} =
    return ok(rln_api_types.ValidationResult(verdict: verdict))

  return RlnPlugin(name: "stub", validateProof: validate)

suite "WakuNode - RLN plugin mount":
  test "toPubsubResult relays only a valid proof":
    check:
      ProofVerdict.Valid.toPubsubResult() == pubsub.ValidationResult.Accept
      ProofVerdict.Invalid.toPubsubResult() == pubsub.ValidationResult.Reject
      ProofVerdict.Duplicate.toPubsubResult() == pubsub.ValidationResult.Reject
      ProofVerdict.RateLimitViolation.toPubsubResult() == pubsub.ValidationResult.Reject

  asyncTest "disableValidation leaves the node with no verdict":
    var node: WakuNode
    lockNewGlobalBrokerContext:
      node = newTestWakuNode(generateSecp256k1Key())
      (await node.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
    node.mountRln(
      pluginWithVerdict(ProofVerdict.Invalid), RlnCommonConf(disableValidation: true)
    )
    let msg =
      WakuMessage(payload: @[1'u8], contentTopic: DefaultContentTopic, timestamp: now())

    let res = await validateProof(node.rlnPlugin, msg)
    check:
      res.isOk()
      res.get().isNone()
      (await node.relayVerdict(msg)) == pubsub.ValidationResult.Accept

  asyncTest "a relay RLN rejection carries the RateLimitProof kind":
    var node: WakuNode
    lockNewGlobalBrokerContext:
      node = newTestWakuNode(generateSecp256k1Key())
      (await node.mountRelay()).isOkOr:
        assert false, "Failed to mount relay"
    node.mountRln(pluginWithVerdict(ProofVerdict.Invalid), RlnCommonConf())
    let msg =
      WakuMessage(payload: @[1'u8], contentTopic: DefaultContentTopic, timestamp: now())

    let res = await node.wakuRelay.validateMessage(DefaultPubsubTopic, msg)
    check:
      res.isErr()
      res.error.kind == RelayValidatorKind.RateLimitProof
      res.error.desc == RlnValidatorErrorMsg
