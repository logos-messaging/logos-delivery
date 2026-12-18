{.used.}

import
  std/[strformat, sequtils],
  testutils/unittests,
  chronos,
  metrics,
  libp2p/protocols/pubsub/[pubsub, gossipsub],
  libp2p/protocols/protocol,
  libp2p/crypto/rng,
  libp2p/[stream/connection, switch, peerid],
  ./crypto_utils,
  std/json

import
  logos_delivery/waku/[
    node/peer_manager,
    waku_relay/protocol,
    waku_relay/content_topic_proofs_metrics,
    waku_relay,
    waku_core,
    waku_core/message/codec,
  ],
  ../testlib/[wakucore, wakunode, testasync, futures, sequtils],
  ./utils,
  ../resources/payloads

proc invalidMessages(stage: string): float64 =
  ## The count of `logos_delivery_relay_invalid_messages` for `stage`, 0 before
  ## its first increment.
  try:
    logos_delivery_relay_invalid_messages.value([stage])
  except KeyError:
    0.0

proc tooLargeMessages(stage: string): float64 =
  ## The count of `logos_delivery_relay_too_large_messages` for `stage`, 0
  ## before its first increment.
  try:
    logos_delivery_relay_too_large_messages.value([stage])
  except KeyError:
    0.0

proc rlnRelayMessages(shard: string, hasProof: bool): float64 =
  ## The count of `logos_delivery_rln_relay_messages` for a shard label and a
  ## proof presence, 0 before its first increment.
  try:
    logos_delivery_rln_relay_messages.value([shard, $hasProof])
  except KeyError:
    0.0

proc rlnContentTopics(shard: string, migrated: Migrated): float64 =
  ## The count of `logos_delivery_rln_content_topics` for a shard label and a
  ## `Migrated` value, 0 before its first increment.
  try:
    logos_delivery_rln_content_topics.value([shard, $migrated])
  except KeyError:
    0.0

suite "Waku Relay":
  var messageSeq {.threadvar.}: seq[(PubsubTopic, WakuMessage)]
  var handlerFuture {.threadvar.}: Future[(PubsubTopic, WakuMessage)]
  var simpleFutureHandler {.threadvar.}: WakuRelayHandler

  var switch {.threadvar.}: Switch
  var peerManager {.threadvar.}: PeerManager
  var node {.threadvar.}: WakuRelay

  var remotePeerInfo {.threadvar.}: RemotePeerInfo
  var peerId {.threadvar.}: PeerId

  var contentTopic {.threadvar.}: ContentTopic
  var pubsubTopic {.threadvar.}: PubsubTopic
  var pubsubTopicSeq {.threadvar.}: seq[PubsubTopic]
  var testMessage {.threadvar.}: string
  var wakuMessage {.threadvar.}: WakuMessage

  asyncSetup:
    messageSeq = @[]
    handlerFuture = newPushHandlerFuture()
    simpleFutureHandler = proc(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, closure, gcsafe.} =
      messageSeq.add((topic, msg))
      handlerFuture.complete((topic, msg))

    switch = newTestSwitch()
    peerManager = PeerManager.new(switch)
    node = await newTestWakuRelay(switch)

    testMessage = "test-message"
    contentTopic = DefaultContentTopic
    pubsubTopic = DefaultPubsubTopic
    pubsubTopicSeq = @[pubsubTopic]
    wakuMessage = fakeWakuMessage(testMessage, pubsubTopic)

    await allFutures(switch.start())

    remotePeerInfo = switch.peerInfo.toRemotePeerInfo()
    peerId = remotePeerInfo.peerId

  asyncTeardown:
    await allFutures(switch.stop())

  suite "Subscribe":
    asyncTest "Publish without Subscription":
      # When publishing a message without being subscribed
      discard await node.publish(pubsubTopic, wakuMessage)

      # Then the message is not published
      check:
        not await handlerFuture.withTimeout(FUTURE_TIMEOUT)

    asyncTest "Pubsub Topic Subscription (Network Size: 2, only one subscribed)":
      # Given a second node connected to the first one
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      var otherHandlerFuture = newPushHandlerFuture()
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture.complete((topic, message))

      # When subscribing the second node to the Pubsub Topic
      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)

      # Then the second node is subscribed, but not the first one
      check:
        not node.isSubscribed(pubsubTopic)
        node.subscribedTopics != pubsubTopicSeq
        otherNode.isSubscribed(pubsubTopic)
        otherNode.subscribedTopics == pubsubTopicSeq

      checkUntilTimeout:
        node.hasGossipsubPeer(pubsubTopic, otherRemotePeerInfo.peerId)

      # When publishing a message in the unsubscribed node
      let fromNodeWakuMessage = fakeWakuMessage("fromNode")
      discard await node.publish(pubsubTopic, fromNodeWakuMessage)

      # Then the message is published only in the subscribed node
      check:
        not await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)

      let (otherTopic2, otherMessage2) = otherHandlerFuture.read()
      check:
        otherTopic2 == pubsubTopic
        otherMessage2 == fromNodeWakuMessage

      # Finally stop the other node
      await allFutures(otherSwitch.stop(), otherNode.stop())

    asyncTest "Pubsub Topic Subscription (Network Size: 2, both subscribed to same pubsub topic)":
      # Given a second node connected to the first one
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      var otherHandlerFuture = newPushHandlerFuture()
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture.complete((topic, message))

      # When subscribing both nodes to the same Pubsub Topic
      node.subscribe(pubsubTopic, simpleFutureHandler)
      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)

      # Then both nodes are subscribed
      check:
        node.isSubscribed(pubsubTopic)
        node.subscribedTopics == pubsubTopicSeq
        otherNode.isSubscribed(pubsubTopic)
        otherNode.subscribedTopics == pubsubTopicSeq

      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherRemotePeerInfo.peerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)

      # When publishing a message in node
      let fromNodeWakuMessage = fakeWakuMessage("fromNode")
      discard await node.publish(pubsubTopic, fromNodeWakuMessage)

      # Then the other node receives it
      check await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
      let (otherTopic1, otherMessage1) = otherHandlerFuture.read()
      check:
        otherTopic1 == pubsubTopic
        otherMessage1 == fromNodeWakuMessage

      # When publishing a message in the other node
      handlerFuture = newPushHandlerFuture()
      let fromOtherWakuMessage = fakeWakuMessage("fromOther")
      discard await otherNode.publish(pubsubTopic, fromOtherWakuMessage)

      # Then node receives it
      check await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      let (topic2, message2) = handlerFuture.read()
      check:
        topic2 == pubsubTopic
        message2 == fromOtherWakuMessage

      # Finally stop the other node
      await allFutures(otherSwitch.stop(), otherNode.stop())

    asyncTest "Refreshing subscription":
      # Given a subscribed node and a second node connected to it
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      node.subscribe(pubsubTopic, simpleFutureHandler)
      check:
        node.isSubscribed(pubsubTopic)
        node.subscribedTopics == pubsubTopicSeq
      checkUntilTimeout:
        otherNode.hasGossipsubPeer(pubsubTopic, peerId)

      let otherWakuMessage = fakeWakuMessage("fromOther")
      discard await otherNode.publish(pubsubTopic, otherWakuMessage)
      check:
        await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        messageSeq == @[(pubsubTopic, otherWakuMessage)]

      # Given the subscription is refreshed
      var otherHandlerFuture = newPushHandlerFuture()
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture.complete((topic, message))

      node.subscribe(pubsubTopic, otherSimpleFutureHandler)
      check:
        node.isSubscribed(pubsubTopic)
        node.subscribedTopics == pubsubTopicSeq
        messageSeq == @[(pubsubTopic, otherWakuMessage)]

      # When publishing a message with the refreshed subscription
      handlerFuture = newPushHandlerFuture()
      discard await otherNode.publish(pubsubTopic, wakuMessage)

      # Then the message is received
      check (await handlerFuture.withTimeout(FUTURE_TIMEOUT))
      let (topic, msg) = handlerFuture.read()
      check:
        topic == pubsubTopic
        msg == wakuMessage
        messageSeq == @[(pubsubTopic, otherWakuMessage), (pubsubTopic, wakuMessage)]

      # Finally stop the other node
      await allFutures(otherSwitch.stop(), otherNode.stop())

    asyncTest "With additional validator":
      # Given a simple validator
      var validatorFuture = newBoolFuture()
      let len4Validator = proc(
          pubsubTopic: string, message: WakuMessage
      ): Future[ValidationResult] {.async.} =
        if message.payload.len() == 8:
          validatorFuture.complete(true)
          return ValidationResult.Accept
        else:
          validatorFuture.complete(false)
          return ValidationResult.Reject

      # And a second node connected to the first one
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      var otherHandlerFuture = newPushHandlerFuture()
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture.complete((topic, message))

      otherNode.addValidator(len4Validator)
      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)
      checkUntilTimeout:
        node.hasGossipsubPeer(pubsubTopic, otherRemotePeerInfo.peerId)
      check:
        otherNode.isSubscribed(pubsubTopic)

      # Given a subscribed node with a validator
      node.addValidator(len4Validator)
      node.subscribe(pubsubTopic, simpleFutureHandler)
      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherRemotePeerInfo.peerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)
      check:
        node.isSubscribed(pubsubTopic)
        node.subscribedTopics == pubsubTopicSeq
        otherNode.isSubscribed(pubsubTopic)
        otherNode.subscribedTopics == pubsubTopicSeq

      # When publishing a message that doesn't match the validator
      discard await node.publish(pubsubTopic, wakuMessage)

      # Then the validator is ran in the other node, and fails
      # Not run in the self node
      check:
        await validatorFuture.withTimeout(FUTURE_TIMEOUT)
        validatorFuture.read() == false

      # And the other node does not receive it, because it doesn't pass the
      # validator check.
      check not await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)

      # When publishing a message that matches the validator
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      validatorFuture = newBoolFuture()
      let wakuMessage2 = fakeWakuMessage("12345678", pubsubTopic)
      discard await node.publish(pubsubTopic, wakuMessage2)

      # Then the validator is ran in the other node, and succeeds
      # Not run in the self node
      check:
        await validatorFuture.withTimeout(FUTURE_TIMEOUT)
        validatorFuture.read() == true

      # And the other node receives it
      check await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
      let (otherTopic2, otherMsg2) = otherHandlerFuture.read()
      check:
        otherTopic2 == pubsubTopic
        otherMsg2 == wakuMessage2

      # Finally stop the other node
      await allFutures(otherSwitch.stop(), otherNode.stop())

    asyncTest "Max Topic Size":
      # NOT FOUND
      discard

    asyncTest "Max subscriptions":
      # NOT FOUND
      discard

    asyncTest "Message encryption/decryption":
      # Given a second node connected to the first one, both subscribed to the same Pubsub Topic
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      var otherHandlerFuture = newPushHandlerFuture()
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture.complete((topic, message))

      node.subscribe(pubsubTopic, simpleFutureHandler)
      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)
      check:
        node.isSubscribed(pubsubTopic)
        node.subscribedTopics == pubsubTopicSeq
        otherNode.isSubscribed(pubsubTopic)
        otherNode.subscribedTopics == pubsubTopicSeq

      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherRemotePeerInfo.peerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)

      # Given some crypto info
      var key = "My fancy key"
      var data = "Hello, Crypto!"
      var iv = "0123456789ABCDEF"

      # When publishing an encrypted message
      let encodedText = cfbEncode(key, iv, data)
      let encodedWakuMessage = fakeWakuMessage(encodedText, pubsubTopic)
      discard await node.publish(pubsubTopic, encodedWakuMessage)

      # Then the other node receives it
      check await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
      let (otherTopic1, otherMsg1) = otherHandlerFuture.read()
      check:
        otherTopic1 == pubsubTopic
        otherMsg1 == encodedWakuMessage

      # When decoding the message
      let otherDecodedText = cfbDecode(key, iv, otherMsg1.payload)

      # Then the message is decrypted
      check otherDecodedText.toString() == data

      # Finally stop the other node
      await allFutures(otherSwitch.stop(), otherNode.stop())

    asyncTest "How multiple interconnected nodes work":
      # Given two other pubsub topics
      let
        pubsubTopicB = "/waku/2/rs/0/1"
        pubsubTopicC = "/waku/2/rs/0/2"

      # Given two other nodes connected to the first one
      let
        otherSwitch = newTestSwitch()
        otherPeerManager = PeerManager.new(otherSwitch)
        otherNode = await newTestWakuRelay(otherSwitch)
        anotherSwitch = newTestSwitch()
        anotherPeerManager = PeerManager.new(anotherSwitch)
        anotherNode = await newTestWakuRelay(anotherSwitch)

      await allFutures(
        otherSwitch.start(),
        otherNode.start(),
        anotherSwitch.start(),
        anotherNode.start(),
      )

      let
        otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
        otherPeerId = otherRemotePeerInfo.peerId
        anotherRemotePeerInfo = anotherSwitch.peerInfo.toRemotePeerInfo()
        anotherPeerId = anotherRemotePeerInfo.peerId

      check:
        await peerManager.connectPeer(otherRemotePeerInfo)
        await peerManager.connectPeer(anotherRemotePeerInfo)

      # Given the first node is subscribed to two pubsub topics
      var handlerFuture2 = newPushHandlerFuture()
      proc simpleFutureHandler2(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        handlerFuture2.complete((topic, message))

      node.subscribe(pubsubTopic, simpleFutureHandler)
      node.subscribe(pubsubTopicB, simpleFutureHandler2)

      # Given the other nodes are subscribed to two pubsub topics
      var otherHandlerFuture1 = newPushHandlerFuture()
      proc otherSimpleFutureHandler1(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture1.complete((topic, message))

      var otherHandlerFuture2 = newPushHandlerFuture()
      proc otherSimpleFutureHandler2(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture2.complete((topic, message))

      var anotherHandlerFuture1 = newPushHandlerFuture()
      proc anotherSimpleFutureHandler1(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        anotherHandlerFuture1.complete((topic, message))

      var anotherHandlerFuture2 = newPushHandlerFuture()
      proc anotherSimpleFutureHandler2(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        anotherHandlerFuture2.complete((topic, message))

      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler1)
      otherNode.subscribe(pubsubTopicC, otherSimpleFutureHandler2)
      anotherNode.subscribe(pubsubTopicB, anotherSimpleFutureHandler1)
      anotherNode.subscribe(pubsubTopicC, anotherSimpleFutureHandler2)
      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherPeerId)
        node.hasMeshPeer(pubsubTopicB, anotherPeerId)
        node.hasGossipsubPeer(pubsubTopicC, otherPeerId)
        node.hasGossipsubPeer(pubsubTopicC, anotherPeerId)

      # When publishing a message in node for each of the pubsub topics
      let
        fromNodeWakuMessage1 = fakeWakuMessage("fromNode1")
        fromNodeWakuMessage2 = fakeWakuMessage("fromNode2")
        fromNodeWakuMessage3 = fakeWakuMessage("fromNode3")

      discard await node.publish(pubsubTopic, fromNodeWakuMessage1)
      discard await node.publish(pubsubTopicB, fromNodeWakuMessage2)
      discard await node.publish(pubsubTopicC, fromNodeWakuMessage3)

      # Then the other nodes receive the messages (because they are published in the center node)
      # Center meaning that all other nodes are connected to this one
      check:
        await otherHandlerFuture1.withTimeout(FUTURE_TIMEOUT)
        await otherHandlerFuture2.withTimeout(FUTURE_TIMEOUT)
        await anotherHandlerFuture1.withTimeout(FUTURE_TIMEOUT)
        await anotherHandlerFuture2.withTimeout(FUTURE_TIMEOUT)

      let
        (otherTopic1, otherMsg1) = otherHandlerFuture1.read()
        (otherTopic2, otherMsg2) = otherHandlerFuture2.read()
        (anotherTopic1, anotherMsg1) = anotherHandlerFuture1.read()
        (anotherTopic2, anotherMsg2) = anotherHandlerFuture2.read()

      check:
        otherTopic1 == pubsubTopic
        otherMsg1 == fromNodeWakuMessage1
        otherTopic2 == pubsubTopicC
        otherMsg2 == fromNodeWakuMessage3
        anotherTopic1 == pubsubTopicB
        anotherMsg1 == fromNodeWakuMessage2
        anotherTopic2 == pubsubTopicC
        anotherMsg2 == fromNodeWakuMessage3

      # Given anotherNode is completely disconnected from the first one
      await anotherPeerManager.switch.disconnect(peerId)
      await peerManager.switch.disconnect(anotherPeerId)
      check:
        not anotherPeerManager.switch.isConnected(peerId)
        not peerManager.switch.isConnected(anotherPeerId)

      # When publishing a message in node for each of the pubsub topics
      handlerFuture = newPushHandlerFuture()
      handlerFuture2 = newPushHandlerFuture()
      otherHandlerFuture1 = newPushHandlerFuture()
      otherHandlerFuture2 = newPushHandlerFuture()
      anotherHandlerFuture1 = newPushHandlerFuture()
      anotherHandlerFuture2 = newPushHandlerFuture()

      let
        fromNodeWakuMessage4 = fakeWakuMessage("fromNode4")
        fromNodeWakuMessage5 = fakeWakuMessage("fromNode5")
        fromNodeWakuMessage6 = fakeWakuMessage("fromNode6")

      discard await node.publish(pubsubTopic, fromNodeWakuMessage4)
      discard await node.publish(pubsubTopicB, fromNodeWakuMessage5)
      discard await node.publish(pubsubTopicC, fromNodeWakuMessage6)

      # Then the message is published in node and otherNode, 
      # but not in anotherNode because it is not connected anymore
      check:
        await otherHandlerFuture1.withTimeout(FUTURE_TIMEOUT)
        await otherHandlerFuture2.withTimeout(FUTURE_TIMEOUT)
      check (
        await allFinished(
          [
            anotherHandlerFuture1.withTimeout(FUTURE_TIMEOUT),
            anotherHandlerFuture2.withTimeout(FUTURE_TIMEOUT),
          ]
        )
      ).allIt(not it.read())

      let
        (otherTopic3, otherMsg3) = otherHandlerFuture1.read()
        (otherTopic4, otherMsg4) = otherHandlerFuture2.read()

      check:
        otherTopic3 == pubsubTopic
        otherMsg3 == fromNodeWakuMessage4
        otherTopic4 == pubsubTopicC
        otherMsg4 == fromNodeWakuMessage6

      # When publishing a message in anotherNode for each of the pubsub topics
      handlerFuture = newPushHandlerFuture()
      handlerFuture2 = newPushHandlerFuture()
      otherHandlerFuture1 = newPushHandlerFuture()
      otherHandlerFuture2 = newPushHandlerFuture()
      anotherHandlerFuture1 = newPushHandlerFuture()
      anotherHandlerFuture2 = newPushHandlerFuture()

      let
        fromAnotherNodeWakuMessage1 = fakeWakuMessage("fromAnotherNode1")
        fromAnotherNodeWakuMessage2 = fakeWakuMessage("fromAnotherNode2")
        fromAnotherNodeWakuMessage3 = fakeWakuMessage("fromAnotherNode3")

      discard await anotherNode.publish(pubsubTopic, fromAnotherNodeWakuMessage1)
      discard await anotherNode.publish(pubsubTopicB, fromAnotherNodeWakuMessage2)
      discard await anotherNode.publish(pubsubTopicC, fromAnotherNodeWakuMessage3)

      # Then the messages are only published in anotherNode because it's disconnected from
      # the rest of the network
      check (
        await allFinished(
          [
            handlerFuture.withTimeout(FUTURE_TIMEOUT),
            handlerFuture2.withTimeout(FUTURE_TIMEOUT),
            otherHandlerFuture1.withTimeout(FUTURE_TIMEOUT),
            otherHandlerFuture2.withTimeout(FUTURE_TIMEOUT),
          ]
        )
      ).allIt(not it.read())

      # When publishing a message in otherNode for each of the pubsub topics
      handlerFuture = newPushHandlerFuture()
      handlerFuture2 = newPushHandlerFuture()
      otherHandlerFuture1 = newPushHandlerFuture()
      otherHandlerFuture2 = newPushHandlerFuture()
      anotherHandlerFuture1 = newPushHandlerFuture()
      anotherHandlerFuture2 = newPushHandlerFuture()

      let
        fromOtherNodeWakuMessage1 = fakeWakuMessage("fromOtherNode1")
        fromOtherNodeWakuMessage2 = fakeWakuMessage("fromOtherNode2")
        fromOtherNodeWakuMessage3 = fakeWakuMessage("fromOtherNode3")

      discard await otherNode.publish(pubsubTopic, fromOtherNodeWakuMessage1)
      discard await otherNode.publish(pubsubTopicB, fromOtherNodeWakuMessage2)
      discard await otherNode.publish(pubsubTopicC, fromOtherNodeWakuMessage3)

      # Then the messages are only published in otherNode and node, but not in anotherNode
      # because it's disconnected from the rest of the network
      check:
        await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        await handlerFuture2.withTimeout(FUTURE_TIMEOUT)
      check (
        await allFinished(
          [
            anotherHandlerFuture1.withTimeout(FUTURE_TIMEOUT),
            anotherHandlerFuture2.withTimeout(FUTURE_TIMEOUT),
          ]
        )
      ).allIt(not it.read())

      let
        (topic5, msg5) = handlerFuture.read()
        (topic6, msg6) = handlerFuture2.read()

      check:
        topic5 == pubsubTopic
        msg5 == fromOtherNodeWakuMessage1
        topic6 == pubsubTopicB
        msg6 == fromOtherNodeWakuMessage2

      # Given anotherNode is reconnected, but to otherNode
      check await anotherPeerManager.connectPeer(otherRemotePeerInfo)
      check:
        anotherPeerManager.switch.isConnected(otherPeerId)
        otherPeerManager.switch.isConnected(anotherPeerId)

      # Wait for the mesh to re-form before publishing (else it races the 1s FUTURE_TIMEOUT).
      checkUntilTimeout:
        otherNode.hasMeshPeer(pubsubTopicC, anotherPeerId)
        anotherNode.hasMeshPeer(pubsubTopicC, otherPeerId)

      # When publishing a message in anotherNode for each of the pubsub topics
      handlerFuture = newPushHandlerFuture()
      handlerFuture2 = newPushHandlerFuture()
      otherHandlerFuture1 = newPushHandlerFuture()
      otherHandlerFuture2 = newPushHandlerFuture()
      anotherHandlerFuture1 = newPushHandlerFuture()
      anotherHandlerFuture2 = newPushHandlerFuture()

      let
        fromAnotherNodeWakuMessage4 = fakeWakuMessage("fromAnotherNode4")
        fromAnotherNodeWakuMessage5 = fakeWakuMessage("fromAnotherNode5")
        fromAnotherNodeWakuMessage6 = fakeWakuMessage("fromAnotherNode6")

      discard await anotherNode.publish(pubsubTopic, fromAnotherNodeWakuMessage4)
      discard await anotherNode.publish(pubsubTopicB, fromAnotherNodeWakuMessage5)
      discard await anotherNode.publish(pubsubTopicC, fromAnotherNodeWakuMessage6)

      # Then the messages are published in all nodes except in node's B topic, because
      # even if they're connected like so AnotherNode <-> OtherNode <-> Node,
      # otherNode doesn't broadcast B topic messages because it's not subscribed to it
      check:
        await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        not await handlerFuture2.withTimeout(FUTURE_TIMEOUT)
        await otherHandlerFuture1.withTimeout(FUTURE_TIMEOUT)
        await otherHandlerFuture2.withTimeout(FUTURE_TIMEOUT)

      let
        (topic7, msg7) = handlerFuture.read()
        (otherTopic7, otherMsg7) = otherHandlerFuture1.read()
        (otherTopic8, otherMsg8) = otherHandlerFuture2.read()

      check:
        topic7 == pubsubTopic
        msg7 == fromAnotherNodeWakuMessage4
        otherTopic7 == pubsubTopic
        otherMsg7 == fromAnotherNodeWakuMessage4
        otherTopic8 == pubsubTopicC
        otherMsg8 == fromAnotherNodeWakuMessage6

      # Finally stop the other nodes
      await allFutures(
        otherSwitch.stop(), otherNode.stop(), anotherSwitch.stop(), anotherNode.stop()
      )

  suite "Unsubscribe":
    asyncTest "Without Subscription":
      # Given an external topic handler
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)
      await allFutures(otherSwitch.start(), otherNode.start())
      otherNode.subscribe(pubsubTopic, simpleFutureHandler)

      # Given a node without a subscription
      check:
        node.subscribedTopics == []

      node.unsubscribe(pubsubTopic)

      # Then the node is still not subscribed
      check:
        node.subscribedTopics == []

      # Finally stop the other node
      await allFutures(otherSwitch.stop(), otherNode.stop())

    asyncTest "Single Node with Single Pubsub Topic":
      # Given a node subscribed to a pubsub topic
      node.subscribe(pubsubTopic, simpleFutureHandler)
      check node.subscribedTopics == pubsubTopicSeq

      # When unsubscribing from the pubsub topic
      node.unsubscribe(pubsubTopic)

      # Then the node is not subscribed anymore
      check node.subscribedTopics == []

    asyncTest "Single Node with Multiple Pubsub Topics":
      # Given other pubsub topic 
      let pubsubTopicB = "/waku/2/rs/0/1"

      # Given a node subscribed to multiple pubsub topics
      node.subscribe(pubsubTopic, simpleFutureHandler)
      node.subscribe(pubsubTopicB, simpleFutureHandler)

      assert pubsubTopic in node.subscribedTopics,
        fmt"Node is not subscribed to {pubsubTopic}"
      assert pubsubTopicB in node.subscribedTopics,
        fmt"Node is not subscribed to {pubsubTopicB}"

      # When unsubscribing from one of the pubsub topics
      node.unsubscribe(pubsubTopic)

      # Then the node is still subscribed to the other pubsub topic
      check node.subscribedTopics == @[pubsubTopicB]

      # When unsubscribing from the other pubsub topic
      node.unsubscribe(pubsubTopicB)

      # Then the node is not subscribed anymore
      check node.subscribedTopics == []

  suite "Unsubscribe All":
    asyncTest "Without subscriptions":
      # Given a node without subscriptions
      check node.subscribedTopics == []

      # When unsubscribing from all pubsub topics
      node.unsubscribeAll(pubsubTopic)

      # Then the node is still not subscribed
      check node.subscribedTopics == []

    asyncTest "Single Node with Single Pubsub Topic":
      # Given a node subscribed to a pubsub topic
      node.subscribe(pubsubTopic, simpleFutureHandler)
      check node.subscribedTopics == pubsubTopicSeq

      # When unsubscribing from all pubsub topics
      node.unsubscribeAll(pubsubTopic)

      # Then the node is not subscribed anymore
      check node.subscribedTopics == []

    asyncTest "Single Node with Multiple Pubsub Topics":
      # Given other pubsub topic
      let pubsubTopicB = "/waku/2/rs/0/1"

      # Given a node subscribed to multiple pubsub topics
      node.subscribe(pubsubTopic, simpleFutureHandler)
      node.subscribe(pubsubTopic, simpleFutureHandler)
      node.subscribe(pubsubTopicB, simpleFutureHandler)

      assert pubsubTopic in node.subscribedTopics,
        fmt"Node is not subscribed to {pubsubTopic}"
      assert pubsubTopicB in node.subscribedTopics,
        fmt"Node is not subscribed to {pubsubTopicB}"

      # When unsubscribing all handlers from pubsubTopic
      node.unsubscribeAll(pubsubTopic)

      # Then the node doesn't have pubsubTopic handlers
      check node.subscribedTopics == @[pubsubTopicB]

      # When unsubscribing all handlers from pubsubTopicB
      node.unsubscribeAll(pubsubTopicB)

      # Then the node is not subscribed to anything
      check node.subscribedTopics == []

  suite "Send & Retrieve Messages":
    asyncTest "Valid Payload Types":
      # Given a second node connected to the first one
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      # Given both are subscribed to the same pubsub topic
      var otherHandlerFuture = newPushHandlerFuture()
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture.complete((topic, message))

      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)
      node.subscribe(pubsubTopic, simpleFutureHandler)
      check:
        node.subscribedTopics == pubsubTopicSeq
        otherNode.subscribedTopics == pubsubTopicSeq

      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherRemotePeerInfo.peerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)

      # Given some payloads
      let
        JSON_DICTIONARY = getSampleJsonDictionary()
        JSON_LIST = getSampleJsonList()

      # Given some valid messages
      let
        msg1 = fakeWakuMessage(contentTopic = contentTopic, payload = ALPHABETIC)
        msg2 = fakeWakuMessage(contentTopic = contentTopic, payload = ALPHANUMERIC)
        msg3 =
          fakeWakuMessage(contentTopic = contentTopic, payload = ALPHANUMERIC_SPECIAL)
        msg4 = fakeWakuMessage(contentTopic = contentTopic, payload = EMOJI)
        msg5 = fakeWakuMessage(contentTopic = contentTopic, payload = CODE)
        msg6 = fakeWakuMessage(contentTopic = contentTopic, payload = QUERY)
        msg7 =
          fakeWakuMessage(contentTopic = contentTopic, payload = ($JSON_DICTIONARY))
        msg8 = fakeWakuMessage(contentTopic = contentTopic, payload = ($JSON_LIST))
        msg9 = fakeWakuMessage(contentTopic = contentTopic, payload = TEXT_SMALL)
        msg10 = fakeWakuMessage(contentTopic = contentTopic, payload = TEXT_LARGE)

      # When sending the alphabetic message
      discard await node.publish(pubsubTopic, msg1)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg1) == otherHandlerFuture.read()

      # When sending the alphanumeric message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg2)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg2) == otherHandlerFuture.read()

      # When sending the alphanumeric special message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg3)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg3) == otherHandlerFuture.read()

      # When sending the emoji message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg4)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg4) == otherHandlerFuture.read()

      # When sending the code message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg5)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg5) == otherHandlerFuture.read()

      # When sending the query message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg6)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg6) == otherHandlerFuture.read()

      # When sending the JSON dictionary message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg7)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg7) == otherHandlerFuture.read()

      # When sending the JSON list message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg8)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg8) == otherHandlerFuture.read()

      # When sending the small text message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg9)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg9) == otherHandlerFuture.read()

      # When sending the large text message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg10)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg10) == otherHandlerFuture.read()

      # Finally stop the other node
      await allFutures(otherSwitch.stop(), otherNode.stop())

    asyncTest "Valid Payload Sizes":
      # Given a second node connected to the first one
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      # Given both are subscribed to the same pubsub topic
      var otherHandlerFuture = newPushHandlerFuture()
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture.complete((topic, message))

      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)
      node.subscribe(pubsubTopic, simpleFutureHandler)
      check:
        node.subscribedTopics == pubsubTopicSeq
        otherNode.subscribedTopics == pubsubTopicSeq

      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherRemotePeerInfo.peerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)

      # Given some valid payloads
      let
        msg1 =
          fakeWakuMessage(contentTopic = contentTopic, payload = getByteSequence(1024))
          # 1KiB
        msg2 = fakeWakuMessage(
          contentTopic = contentTopic, payload = getByteSequence(10 * 1024)
        ) # 10KiB 
        msg3 = fakeWakuMessage(
          contentTopic = contentTopic, payload = getByteSequence(100 * 1024)
        ) # 100KiB
        msg4 = fakeWakuMessageEncodedAt(
          int(DefaultMaxWakuMessageSize), contentTopic = contentTopic
        ) # Max Size (Inclusive Limit)
        msg5 = fakeWakuMessageEncodedAt(
          int(DefaultMaxWakuMessageSize) + 1, contentTopic = contentTopic
        ) # Max Size (Exclusive Limit)
        msg6 = fakeWakuMessage(
          contentTopic = contentTopic,
          payload = getByteSequence(DefaultMaxWakuMessageSize),
        ) # MaxWakuMessageSize -> Out of Max Size

      # The limit applies to the encoded message
      check:
        uint64(msg4.encode().len) == DefaultMaxWakuMessageSize
        uint64(msg5.encode().len) == DefaultMaxWakuMessageSize + 1

      # When sending the 1KiB message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg1)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg1) == otherHandlerFuture.read()

      # When sending the 10KiB message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg2)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg2) == otherHandlerFuture.read()

      # When sending the 100KiB message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg3)

      # Then the other node receives the message
      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg3) == otherHandlerFuture.read()

      # When sending the message encoded at 'DefaultMaxWakuMessageSize'
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      let msg4Res = await node.publish(pubsubTopic, msg4)

      # Then the other node receives the message
      check:
        msg4Res.isOk()
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, msg4) == otherHandlerFuture.read()

      # When sending the message encoded at 'DefaultMaxWakuMessageSize + 1'
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      let msg5Res = await node.publish(pubsubTopic, msg5)

      # Then publish rejects the message before the local delivery, so no node receives it
      check:
        msg5Res.isErr() and msg5Res.error == PublishOutcome.MessageTooLarge
        not await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        not await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)

      # When sending the 'DefaultMaxWakuMessageSize' message
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      let msg6Res = await node.publish(pubsubTopic, msg6)

      # Then publish rejects the message before the local delivery, so no node receives it
      check:
        msg6Res.isErr() and msg6Res.error == PublishOutcome.MessageTooLarge
        not await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        not await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)

      # Finally stop the other node
      await allFutures(otherSwitch.stop(), otherNode.stop())

    asyncTest "Multiple messages at once":
      # Given a second node connected to the first one
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      # Given both are subscribed to the same pubsub topic
      # Create a different handler than the default to include messages in a seq
      var thisHandlerFuture = newPushHandlerFuture()
      var thisMessageSeq: seq[(PubsubTopic, WakuMessage)] = @[]
      proc thisSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        thisMessageSeq.add((topic, message))
        thisHandlerFuture.complete((topic, message))

      var otherHandlerFuture = newPushHandlerFuture()
      var otherMessageSeq: seq[(PubsubTopic, WakuMessage)] = @[]
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherMessageSeq.add((topic, message))
        otherHandlerFuture.complete((topic, message))

      node.subscribe(pubsubTopic, thisSimpleFutureHandler)
      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)
      check:
        node.subscribedTopics == pubsubTopicSeq
        otherNode.subscribedTopics == pubsubTopicSeq
      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherRemotePeerInfo.peerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)

      # When sending multiple messages from node
      let
        msg1 = fakeWakuMessage("msg1", pubsubTopic)
        msg2 = fakeWakuMessage("msg2", pubsubTopic)
        msg3 = fakeWakuMessage("msg3", pubsubTopic)
        msg4 = fakeWakuMessage("msg4", pubsubTopic)

      discard await node.publish(pubsubTopic, msg1)
      check await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg2)
      check await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg3)
      check await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
      otherHandlerFuture = newPushHandlerFuture()
      discard await node.publish(pubsubTopic, msg4)

      check:
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)
        otherMessageSeq ==
          @[
            (pubsubTopic, msg1),
            (pubsubTopic, msg2),
            (pubsubTopic, msg3),
            (pubsubTopic, msg4),
          ]

      # Finally stop the other node
      await allFutures(otherSwitch.stop(), otherNode.stop())

    asyncTest "Publishing the same message twice delivers it to the peer once":
      # Given a second node connected to the first one
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      defer:
        await allFutures(otherSwitch.stop(), otherNode.stop())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      # Given both are subscribed to the same pubsub topic
      var otherHandlerFuture = newPushHandlerFuture()
      var otherMessageSeq: seq[(PubsubTopic, WakuMessage)] = @[]
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherMessageSeq.add((topic, message))
        otherHandlerFuture.complete((topic, message))

      node.subscribe(pubsubTopic, simpleFutureHandler)
      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)
      check:
        node.subscribedTopics == pubsubTopicSeq
        otherNode.subscribedTopics == pubsubTopicSeq
      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherRemotePeerInfo.peerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)

      # When the same message is published twice
      let msg = fakeWakuMessage("msg", pubsubTopic)
      let firstPublish = await node.publish(pubsubTopic, msg)
      check:
        firstPublish.isOk()
        await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)

      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      let secondPublish = await node.publish(pubsubTopic, msg)

      # Then the second publish fails with DuplicateMessage and the peer does
      # not receive a second copy
      check:
        secondPublish.isErr() and secondPublish.error == PublishOutcome.DuplicateMessage
        not (await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT))
        otherMessageSeq == @[(pubsubTopic, msg)]

  suite "Security and Privacy":
    asyncTest "Relay can't receive messages after subscribing and stopping without unsubscribing":
      # Given a second node connected to the first one
      let
        otherSwitch = newTestSwitch()
        otherPeerManager = PeerManager.new(otherSwitch)
        otherNode = await newTestWakuRelay(otherSwitch)

      await allFutures(otherSwitch.start(), otherNode.start())
      let
        otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
        otherPeerId = otherRemotePeerInfo.peerId

      check await peerManager.connectPeer(otherRemotePeerInfo)

      # Given both are subscribed to the same pubsub topic
      var otherHandlerFuture = newPushHandlerFuture()
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture.complete((topic, message))

      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)
      node.subscribe(pubsubTopic, simpleFutureHandler)
      check:
        node.subscribedTopics == pubsubTopicSeq
        otherNode.subscribedTopics == pubsubTopicSeq

      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherPeerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)

      # Given other node is stopped without unsubscribing
      await allFutures(otherSwitch.stop(), otherNode.stop())

      # When sending a message from node
      let msg1 = fakeWakuMessage(testMessage, pubsubTopic)
      discard await node.publish(pubsubTopic, msg1)

      # Then the message is not received in any node
      check not await otherHandlerFuture.withTimeout(FUTURE_TIMEOUT)

      # When sending a message from other node
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      let msg2 = fakeWakuMessage(testMessage, pubsubTopic)
      discard await otherNode.publish(pubsubTopic, msg2)

      # Then node does not receive it
      check not await handlerFuture.withTimeout(FUTURE_TIMEOUT)

  suite "Own messages":
    asyncTest "A published message reaches the own message handler once, not the subscribe handlers":
      # Given a subscribed node with an own message handler and no relay peer
      var ownMessageSeq: seq[(PubsubTopic, WakuMessage)]
      node.ownMessageHandler = proc(
          topic: PubsubTopic, message: WakuMessage
      ): Future[void] {.async, closure, gcsafe.} =
        ownMessageSeq.add((topic, message))
      node.subscribe(pubsubTopic, simpleFutureHandler)

      # When publishing a message
      let firstPublish = await node.publish(pubsubTopic, wakuMessage)

      # Then the own message handler gets it and the subscribe handler does not
      check:
        firstPublish.isErr() and firstPublish.error == PublishOutcome.NoPeersToPublish
        ownMessageSeq == @[(pubsubTopic, wakuMessage)]
        messageSeq.len == 0

      # When the publish is retried
      let retry = await node.publish(pubsubTopic, wakuMessage)

      # Then the own message handler does not get it again
      check:
        retry.isErr() and retry.error == PublishOutcome.NoPeersToPublish
        ownMessageSeq == @[(pubsubTopic, wakuMessage)]
        messageSeq.len == 0

    asyncTest "A message published for a peer reaches the subscribe handlers once, not the own message handler":
      # Given a subscribed node with an own message handler and no relay peer
      var ownMessageSeq: seq[(PubsubTopic, WakuMessage)]
      node.ownMessageHandler = proc(
          topic: PubsubTopic, message: WakuMessage
      ): Future[void] {.async, closure, gcsafe.} =
        ownMessageSeq.add((topic, message))
      node.subscribe(pubsubTopic, simpleFutureHandler)

      # When publishing a message for a peer, as a lightpush server does
      let firstPublish = await node.publishForPeer(pubsubTopic, wakuMessage)

      # Then the subscribe handler gets it, as a message from the network
      check:
        firstPublish.isErr() and firstPublish.error == PublishOutcome.NoPeersToPublish
        messageSeq == @[(pubsubTopic, wakuMessage)]
        ownMessageSeq.len == 0

      # When the publish is retried
      let retry = await node.publishForPeer(pubsubTopic, wakuMessage)

      # Then the subscribe handler does not get it again
      check:
        retry.isErr() and retry.error == PublishOutcome.NoPeersToPublish
        messageSeq == @[(pubsubTopic, wakuMessage)]
        ownMessageSeq.len == 0

    asyncTest "A message published to a topic the node is not subscribed to skips the own message handler":
      # Given a node with an own message handler, not subscribed to the topic
      var ownMessageSeq: seq[(PubsubTopic, WakuMessage)]
      node.ownMessageHandler = proc(
          topic: PubsubTopic, message: WakuMessage
      ): Future[void] {.async, closure, gcsafe.} =
        ownMessageSeq.add((topic, message))

      # When publishing a message
      discard await node.publish(pubsubTopic, wakuMessage)

      # Then the own message handler does not get it
      check ownMessageSeq.len == 0

  suite "Messages that peers refuse":
    asyncTest "validateMessage refuses a message that peers refuse at decode":
      let refusedBefore = invalidMessages("validate")

      # Given messages that the decoder refuses
      let
        msgWithEmptyContentTopic = fakeWakuMessage(testMessage, contentTopic = "")
        msgWithNonUtf8ContentTopic =
          fakeWakuMessage(testMessage, contentTopic = "/t\xff")
        msgWithLongMeta =
          fakeWakuMessage(testMessage, meta = newSeq[byte](MaxMetaAttrLength + 1))

      # Then only the valid message passes
      check:
        (await node.validateMessage(pubsubTopic, wakuMessage)).isOk()
        (await node.validateMessage(pubsubTopic, msgWithEmptyContentTopic)).isErr()
        (await node.validateMessage(pubsubTopic, msgWithNonUtf8ContentTopic)).isErr()
        (await node.validateMessage(pubsubTopic, msgWithLongMeta)).isErr()
        invalidMessages("validate") == refusedBefore + 3

    asyncTest "publish refuses a message that peers refuse at decode":
      let refusedBefore = invalidMessages("publish")
      # When publishing a message without a content topic
      let res =
        await node.publish(pubsubTopic, fakeWakuMessage(testMessage, contentTopic = ""))

      # Then the publish fails
      check:
        res.isErr() and res.error == PublishOutcome.InvalidMessage
        invalidMessages("publish") == refusedBefore + 1

  suite "Max message size":
    asyncTest "gossipsub gets the max message size plus the RPC overhead":
      # Given a relay with a custom max message size
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch, maxMessageSize = 1024)
      await allFutures(otherSwitch.start(), otherNode.start())
      defer:
        await allFutures(otherSwitch.stop(), otherNode.stop())

      # Then the relay keeps the limit, and gossipsub gets the limit plus the overhead
      check:
        otherNode.maxEncodedMessageSize == 1024
        otherNode.maxMessageSize == 1024 + DefaultSafetyBufferProtocolOverhead
        node.maxEncodedMessageSize == int(DefaultMaxWakuMessageSize)
        node.maxMessageSize ==
          int(DefaultMaxWakuMessageSize) + DefaultSafetyBufferProtocolOverhead

    asyncTest "validateMessage accepts a message encoded at the limit and refuses one byte more":
      let refusedBefore = tooLargeMessages("validate")
      let
        atLimit = fakeWakuMessageEncodedAt(int(DefaultMaxWakuMessageSize))
        overLimit = fakeWakuMessageEncodedAt(int(DefaultMaxWakuMessageSize) + 1)

      check:
        (await node.validateMessage(pubsubTopic, atLimit)).isOk()
        (await node.validateMessage(pubsubTopic, overLimit)).error ==
          fmt"Message size exceeded maximum of {DefaultMaxWakuMessageSize} bytes"
        tooLargeMessages("validate") == refusedBefore + 1

    asyncTest "publish refuses a message encoded above the max message size":
      let refusedBefore = tooLargeMessages("publish")
      node.subscribe(pubsubTopic, simpleFutureHandler)

      # When publishing a message encoded one byte above the limit
      let res = await node.publish(
        pubsubTopic, fakeWakuMessageEncodedAt(int(DefaultMaxWakuMessageSize) + 1)
      )

      # Then the publish fails and the node's own handler does not run
      check:
        res.isErr() and res.error == PublishOutcome.MessageTooLarge
        not await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        tooLargeMessages("publish") == refusedBefore + 1

    asyncTest "a received message encoded above the max message size is rejected":
      let refusedBefore = tooLargeMessages("receive")
      # Given a peer with a larger max message size connected to the node
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(
          otherSwitch, maxMessageSize = int(DefaultMaxWakuMessageSize) + 1024
        )
      await allFutures(otherSwitch.start(), otherNode.start())
      defer:
        await allFutures(otherSwitch.stop(), otherNode.stop())
      let otherRemotePeerInfo = otherSwitch.peerInfo.toRemotePeerInfo()
      check await peerManager.connectPeer(otherRemotePeerInfo)

      var otherHandlerFuture = newPushHandlerFuture()
      proc otherSimpleFutureHandler(
          topic: PubsubTopic, message: WakuMessage
      ) {.async, gcsafe.} =
        otherHandlerFuture.complete((topic, message))

      node.subscribe(pubsubTopic, simpleFutureHandler)
      otherNode.subscribe(pubsubTopic, otherSimpleFutureHandler)
      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherRemotePeerInfo.peerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)

      # When the peer publishes a message encoded one byte above the node's limit
      let overLimit = fakeWakuMessageEncodedAt(int(DefaultMaxWakuMessageSize) + 1)
      let overRes = await otherNode.publish(pubsubTopic, overLimit)

      # Then the peer accepts it and the node rejects it
      check:
        overRes.isOk()
        not await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        tooLargeMessages("receive") == refusedBefore + 1

      # When the peer publishes a message encoded at the node's limit
      handlerFuture = newPushHandlerFuture()
      otherHandlerFuture = newPushHandlerFuture()
      let atLimit = fakeWakuMessageEncodedAt(int(DefaultMaxWakuMessageSize))
      let atRes = await otherNode.publish(pubsubTopic, atLimit)

      # Then the node receives it
      check:
        atRes.isOk()
        await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        (pubsubTopic, atLimit) == handlerFuture.read()
        tooLargeMessages("receive") == refusedBefore + 1

  suite "Messages with and without an RLN proof":
    proc subscribeWithMeshPeer(): Future[(Switch, WakuRelay)] {.async.} =
      ## Subscribes the node and a new connected peer to the pubsub topic.
      let
        otherSwitch = newTestSwitch()
        otherNode = await newTestWakuRelay(otherSwitch)
      await allFutures(otherSwitch.start(), otherNode.start())
      let otherPeerId = otherSwitch.peerInfo.peerId
      check await peerManager.connectPeer(otherSwitch.peerInfo.toRemotePeerInfo())

      node.subscribe(pubsubTopic, simpleFutureHandler)
      otherNode.subscribe(pubsubTopic, noopRawHandler())
      checkUntilTimeout:
        node.hasMeshPeer(pubsubTopic, otherPeerId)
        otherNode.hasMeshPeer(pubsubTopic, peerId)
      return (otherSwitch, otherNode)

    asyncTest "a received message is counted once, by the presence of a proof":
      # Given a node that knows its shard, and a peer in its mesh that knows none
      node.metricTopics = TopicLabels.init(DefaultClusterId, [DefaultShardId])
      let shard = $DefaultShardId
      let (otherSwitch, otherNode) = await subscribeWithMeshPeer()
      defer:
        await allFutures(otherSwitch.stop(), otherNode.stop())
      let
        withoutProofBefore = rlnRelayMessages(shard, false)
        withProofBefore = rlnRelayMessages(shard, true)
        peerWithoutProofBefore = rlnRelayMessages(OtherLabel, false)
        peerWithProofBefore = rlnRelayMessages(OtherLabel, true)

      # When the peer publishes a message without a proof
      discard await otherNode.publish(pubsubTopic, fakeWakuMessage("no-proof"))

      # Then the node counts it as a message without a proof
      check:
        await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        rlnRelayMessages(shard, false) == withoutProofBefore + 1
        rlnRelayMessages(shard, true) == withProofBefore

      # When the peer publishes a message with bytes in the proof field
      handlerFuture = newPushHandlerFuture()
      discard await otherNode.publish(
        pubsubTopic, fakeWakuMessage("proof", proof = @[byte 1])
      )

      # Then the node counts it as a message with a proof
      check:
        await handlerFuture.withTimeout(FUTURE_TIMEOUT)
        rlnRelayMessages(shard, false) == withoutProofBefore + 1
        rlnRelayMessages(shard, true) == withProofBefore + 1

      # And the peer, which counts under `other`, did not count its own messages
      check:
        rlnRelayMessages(OtherLabel, false) == peerWithoutProofBefore
        rlnRelayMessages(OtherLabel, true) == peerWithProofBefore

    asyncTest "a message that a validator rejects is counted":
      # Given a node with a validator that rejects every message
      node.metricTopics = TopicLabels.init(DefaultClusterId, [DefaultShardId])
      let shard = $DefaultShardId
      var validatorFuture = newBoolFuture()
      let rejectAll = proc(
          pubsubTopic: string, message: WakuMessage
      ): Future[ValidationResult] {.async.} =
        validatorFuture.complete(true)
        return ValidationResult.Reject
      node.addValidator(rejectAll)

      let (otherSwitch, otherNode) = await subscribeWithMeshPeer()
      defer:
        await allFutures(otherSwitch.stop(), otherNode.stop())
      let countBefore = rlnRelayMessages(shard, false)

      # When the peer publishes a message
      discard await otherNode.publish(pubsubTopic, wakuMessage)

      # Then the node counts it, and does not deliver it
      check:
        await validatorFuture.withTimeout(FUTURE_TIMEOUT)
        rlnRelayMessages(shard, false) == countBefore + 1
        not await handlerFuture.withTimeout(FUTURE_TIMEOUT)

    asyncTest "a received message counts its content topic once per export":
      # Given a node that knows its shard, and a peer in its mesh
      node.metricTopics = TopicLabels.init(DefaultClusterId, [DefaultShardId])
      let shard = $DefaultShardId
      let (otherSwitch, otherNode) = await subscribeWithMeshPeer()
      defer:
        await allFutures(otherSwitch.stop(), otherNode.stop())
      let
        noneBefore = rlnContentTopics(shard, Migrated.None)
        fullBefore = rlnContentTopics(shard, Migrated.Full)

      # When the peer publishes a message without a proof
      discard await otherNode.publish(pubsubTopic, wakuMessage)
      check await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      # And the node exports its content topics
      node.exportContentTopics()

      # Then the node counts one content topic with no proof
      check:
        rlnContentTopics(shard, Migrated.None) == noneBefore + 1
        rlnContentTopics(shard, Migrated.Full) == fullBefore

      # And the next export has nothing left to count
      node.exportContentTopics()
      check rlnContentTopics(shard, Migrated.None) == noneBefore + 1

    asyncTest "the content topic export loop runs while the relay runs":
      # Given a relay that the switch has started
      check:
        not node.contentTopicsExportLoopHandle.isNil()
        not node.contentTopicsExportLoopHandle.finished()

      # When the relay stops
      await node.stop()

      # Then the loop has stopped
      check node.contentTopicsExportLoopHandle.finished()

suite "Waku Relay - relay peer limit":
  proc recordingRelayStub(opened: ref int): LPProtocol =
    ## Records the relay streams it receives and never opens one itself.
    let proto = LPProtocol(codecs: @[WakuRelayCodec])
    proto.handler = proc(
        stream: Stream, proto: string
    ) {.async: (raises: [CancelledError]).} =
      opened[].inc()
      await stream.join()
    proto

  proc startRelay(switch: Switch, atLimit: bool): Future[WakuRelay] {.async.} =
    let relay = WakuRelay.new(switch, maxRelayPeers = Opt.some(1)).tryGet()
    if atLimit:
      doAssert relay.reserveIncoming(PeerId.random(newRng()).tryGet())
    switch.mount(relay)
    await switch.start()
    return relay

  asyncTest "a node at its relay peer limit opens no relay stream to a peer that it dials":
    let (fullSwitch, roomSwitch) = (newTestSwitch(), newTestSwitch())
    discard await startRelay(fullSwitch, atLimit = true)
    discard await startRelay(roomSwitch, atLimit = false)

    let (byFullOpened, byRoomOpened) = (new int, new int)
    let (byFull, byRoom) = (newTestSwitch(), newTestSwitch())
    byFull.mount(recordingRelayStub(byFullOpened))
    byRoom.mount(recordingRelayStub(byRoomOpened))
    await allFutures(byFull.start(), byRoom.start())

    await fullSwitch.connect(byFull.peerInfo.peerId, byFull.peerInfo.addrs)
    await roomSwitch.connect(byRoom.peerInfo.peerId, byRoom.peerInfo.addrs)

    checkUntilTimeout:
      byRoomOpened[] == 1
    await sleepAsync(300.milliseconds)
    check:
      byFullOpened[] == 0
      fullSwitch.isConnected(byFull.peerInfo.peerId)

    await allFutures(fullSwitch.stop(), roomSwitch.stop(), byFull.stop(), byRoom.stop())

  asyncTest "a node opens no relay stream to a peer that dials it and opens none itself":
    let nodeSwitch = newTestSwitch()
    discard await startRelay(nodeSwitch, atLimit = false)

    let opened = new int
    let dialler = newTestSwitch()
    dialler.mount(recordingRelayStub(opened))
    await dialler.start()

    await dialler.connect(nodeSwitch.peerInfo.peerId, nodeSwitch.peerInfo.addrs)
    await sleepAsync(300.milliseconds)

    # The node admits a peer that dialled it before it opens its own stream
    check:
      opened[] == 0
      nodeSwitch.isConnected(dialler.peerInfo.peerId)

    await allFutures(nodeSwitch.stop(), dialler.stop())

  asyncTest "a second relay stream from one peer is refused and leaves the other slots free":
    # Given a relay node with a relay peer limit of 2 and a peer connected to it
    let nodeSwitch = newTestSwitch()
    let relay = WakuRelay.new(nodeSwitch, maxRelayPeers = Opt.some(2)).tryGet()
    nodeSwitch.mount(relay)
    await nodeSwitch.start()

    let peerSwitch = newTestSwitch()
    peerSwitch.mount(recordingRelayStub(new int))
    await peerSwitch.start()
    await peerSwitch.connect(nodeSwitch.peerInfo.peerId, nodeSwitch.peerInfo.addrs)

    proc opensRelayStream(): Future[bool] {.async.} =
      ## Dials relay on the node and reads once from the stream. libp2p can
      ## return a dialled stream before the node answers, and the first read
      ## then takes the node's answer.
      let stream =
        try:
          await peerSwitch.dial(nodeSwitch.peerInfo.peerId, WakuRelayCodec)
        except DialFailedError:
          return false
      var buf: array[1, byte]
      let read = stream.readOnce(addr buf[0], buf.len)
      discard await read.withTimeout(FUTURE_TIMEOUT)
      return not read.failed()

    # When the peer opens two relay streams
    let firstAdmitted = await opensRelayStream()
    let secondAdmitted = await opensRelayStream()

    # Then the node admits only the first one and keeps a slot for another peer
    check:
      firstAdmitted
      not secondAdmitted
      relay.canAcceptIncoming(PeerId.random(newRng()).tryGet())

    await allFutures(nodeSwitch.stop(), peerSwitch.stop())

suite "Waku Relay codecs":
  const MeshsubCodecs =
    [GossipSubCodec_13, GossipSubCodec_12, GossipSubCodec_11, GossipSubCodec_10]

  asyncTest "relay mounts only WakuRelayCodec and refuses meshsub codecs":
    let nodeSwitch = newTestSwitch()
    let relay = WakuRelay.new(nodeSwitch).tryGet()
    check relay.codecs == @[WakuRelayCodec]

    nodeSwitch.mount(relay, protocolMatcher(WakuRelayCodec))
    await nodeSwitch.start()

    let peerSwitch = newTestSwitch()
    await peerSwitch.start()
    await peerSwitch.connect(nodeSwitch.peerInfo.peerId, nodeSwitch.peerInfo.addrs)

    for codec in MeshsubCodecs:
      expect DialFailedError:
        discard await peerSwitch.dial(nodeSwitch.peerInfo.peerId, codec)

    let relayStream = await peerSwitch.dial(nodeSwitch.peerInfo.peerId, WakuRelayCodec)
    checkUntilTimeout:
      peerSwitch.peerInfo.peerId in relay.peers
    await relayStream.close()

    await allFutures(nodeSwitch.stop(), peerSwitch.stop())

  asyncTest "relay does not dial a peer that mounts only meshsub codecs":
    let nodeSwitch = newTestSwitch()
    let relay = WakuRelay.new(nodeSwitch).tryGet()
    nodeSwitch.mount(relay)
    await nodeSwitch.start()

    let meshSwitch = newTestSwitch()
    let gossipSub = GossipSub.init(meshSwitch, rng = meshSwitch.rng)
    meshSwitch.mount(gossipSub)
    await meshSwitch.start()

    let meshId = meshSwitch.peerInfo.peerId
    await nodeSwitch.connect(meshId, meshSwitch.peerInfo.addrs)
    check:
      GossipSubCodec_13 in nodeSwitch.peerStore[ProtoBook][meshId]
      meshId notin relay.peers
    expect DialFailedError:
      discard await nodeSwitch.dial(meshId, relay.codecs)

    await allFutures(nodeSwitch.stop(), meshSwitch.stop())

  asyncTest "the codec setter on GossipSub prepends and keeps meshsub codecs dialable":
    let nodeSwitch = newTestSwitch()
    let gossipSub = GossipSub.init(nodeSwitch, rng = nodeSwitch.rng)
    let inherited = gossipSub.codecs
    # WakuRelay set `w.codec = WakuRelayCodec` from b96a0931 to 17bbbfb1.
    # `codec=` inserts at index 0 and keeps the inherited GossipSub codecs.
    gossipSub.codec = WakuRelayCodec
    require gossipSub.codecs == @[WakuRelayCodec] & inherited
    for codec in MeshsubCodecs:
      check codec in gossipSub.codecs

    nodeSwitch.mount(gossipSub)
    await nodeSwitch.start()

    for codec in MeshsubCodecs:
      let peerSwitch = newTestSwitch()
      await peerSwitch.start()
      await peerSwitch.connect(nodeSwitch.peerInfo.peerId, nodeSwitch.peerInfo.addrs)
      let meshStream = await peerSwitch.dial(nodeSwitch.peerInfo.peerId, codec)
      checkUntilTimeout:
        peerSwitch.peerInfo.peerId in gossipSub.peers
      await meshStream.close()
      await peerSwitch.stop()

    await nodeSwitch.stop()

suite "Waku Relay - ip colocation limit":
  test "gossipsub P6 threshold follows the ip colocation limit":
    let relay = WakuRelay.new(newTestSwitch(), ipColocationLimit = 50).tryGet()
    check:
      relay.parameters.ipColocationFactorThreshold == 50.0
      relay.parameters.ipColocationFactorWeight < 0.0

  test "an ip colocation limit of 0 disables the gossipsub P6 penalty":
    let relay = WakuRelay.new(newTestSwitch(), ipColocationLimit = 0).tryGet()
    check relay.parameters.ipColocationFactorWeight == 0.0

  test "the default ip colocation limit keeps the gossipsub P6 threshold at 5":
    let relay = WakuRelay.new(newTestSwitch()).tryGet()
    check relay.parameters.ipColocationFactorThreshold == 5.0
