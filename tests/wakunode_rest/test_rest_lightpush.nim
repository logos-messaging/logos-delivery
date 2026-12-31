import results
{.used.}

import
  std/[json, sequtils, strformat, strutils],
  stew/byteutils,
  testutils/unittests,
  presto,
  presto/client as presto_client,
  libp2p/crypto/crypto,
  libp2p/protocodec

import
  rest/message_cache,
  rest/server,
  rest/client,
  rest/kernel_api/lightpush/types,
  rest/kernel_api/lightpush/handlers as lightpush_rest_interface,
  rest/kernel_api/lightpush/client as lightpush_rest_client,
  rest/kernel_api/relay/handlers as relay_rest_interface,
  rest/kernel_api/relay/client as relay_rest_client
import
  logos_delivery/waku/[
    common/base64,
    waku_core,
    waku_node,
    node/peer_manager,
    waku_lightpush/common,
    waku_relay,
    common/rate_limit/setting,
  ],
  ../testlib/wakucore,
  ../testlib/wakunode,
  ../testlib/testasync,
  ../testlib/rest_requests,
  ../testlib/stub_rln,
  ../resources/payloads

proc testWakuNode(): WakuNode =
  let
    privkey = generateSecp256k1Key()
    bindIp = parseIpAddress("0.0.0.0")
    extIp = parseIpAddress("127.0.0.1")
    port = Port(0)

  return newTestWakuNode(privkey, bindIp, port, Opt.some(extIp), Opt.some(port))

type RestLightPushTest = object
  serviceNode: WakuNode
  pushNode: WakuNode
  consumerNode: WakuNode
  restServer: WakuRestServerRef
  restClient: RestClientRef

proc init(
    T: type RestLightPushTest,
    rateLimit: RateLimitSetting = (0, 0.millis),
    selfHostedLightPush: bool = false,
): Future[T] {.async.} =
  var testSetup = RestLightPushTest()
  testSetup.serviceNode = testWakuNode()
  testSetup.pushNode = testWakuNode()
  testSetup.consumerNode = testWakuNode()

  await allFutures(
    testSetup.serviceNode.start(),
    testSetup.pushNode.start(),
    testSetup.consumerNode.start(),
  )

  (await testSetup.consumerNode.mountRelay()).isOkOr:
    assert false, "Failed to mount relay: " & $error
  (await testSetup.serviceNode.mountRelay()).isOkOr:
    assert false, "Failed to mount relay: " & $error
  check (await testSetup.serviceNode.mountLightPush(rateLimit)).isOk()
  testSetup.pushNode.mountLightPushClient()
  if selfHostedLightPush:
    testSetup.serviceNode.mountLightPushClient()

  testSetup.serviceNode.peerManager.addServicePeer(
    testSetup.consumerNode.peerInfo.toRemotePeerInfo(), WakuRelayCodec
  )

  await testSetup.serviceNode.connectToNodes(
    @[testSetup.consumerNode.peerInfo.toRemotePeerInfo()]
  )

  testSetup.pushNode.peerManager.addServicePeer(
    testSetup.serviceNode.peerInfo.toRemotePeerInfo(), WakuLightPushCodec
  )

  var restPort = Port(0)
  let restAddress = parseIpAddress("127.0.0.1")
  testSetup.restServer = WakuRestServerRef.init(restAddress, restPort).tryGet()
  restPort = testSetup.restServer.httpServer.address.port
    # update with bound port for restClient use

  let restHandlerNode =
    if selfHostedLightPush: testSetup.serviceNode else: testSetup.pushNode
  installLightPushRequestHandler(testSetup.restServer.router, restHandlerNode)

  testSetup.restServer.start()

  testSetup.restClient = newRestHttpClient(initTAddress(restAddress, restPort))

  return testSetup

proc shutdown(self: RestLightPushTest) {.async.} =
  await self.restServer.stop()
  await self.restServer.closeWait()
  await allFutures(
    self.serviceNode.stop(), self.pushNode.stop(), self.consumerNode.stop()
  )

const maxRpcSize =
  DefaultMaxWakuMessageSize + uint64(DefaultSafetyBufferProtocolOverhead)

suite "Waku v2 Rest API - lightpush":
  asyncTest "Push message with proof":
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic,
        payload = toBytes("TEST-1"),
        proof = toBytes("proof-test"),
      )
      .toRelayWakuMessage()

    check message.proof.isSome()

    let requestBody =
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)

    let response =
      await restLightPushTest.restClient.sendPushRequest(body = requestBody)

    ## Validate that the push request failed because the node is not
    ## connected to other node but, doesn't fail because of not properly
    ## handling the proof message attribute within the REST request.
    check:
      response.status == 505
      response.data.statusDesc == Opt.some("No peers for topic, skipping publish")
      response.data.relayPeerCount == Opt.none(uint32)

  asyncTest "Push message request":
    # Given
    let restLightPushTest = await RestLightPushTest.init()

    let simpleHandler = proc(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    restLightPushTest.consumerNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error

    restLightPushTest.serviceNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error
    check:
      toSeq(restLightPushTest.serviceNode.wakuRelay.subscribedTopics).len == 1

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic, payload = toBytes("TEST-1")
      )
      .toRelayWakuMessage()

    let requestBody =
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    let response = await restLightPushTest.restClient.sendPushRequest(requestBody)

    echo "response", $response

    # Then
    check:
      response.status == 200
      response.data.relayPeerCount == Opt.some(1.uint32)

    await restLightPushTest.shutdown()

  asyncTest "A push that the RLN validator refuses once is sent again after the proof refresh":
    let restLightPushTest = await RestLightPushTest.init(selfHostedLightPush = true)
    defer:
      await restLightPushTest.shutdown()
    let node = restLightPushTest.serviceNode
    let rlnCalls = node.mountStubRln(validProof = @[1'u8, 2, 3])
    node.rejectFirstMessageAsRlnInvalid()

    # The stub RLN backend accepts this proof, so the node does not make one.
    var message =
      fakeWakuMessage(contentTopic = DefaultContentTopic, payload = toBytes("TEST-1"))
    message.proof = @[1'u8, 2, 3]
    let requestBody = PushRequest(
      pubsubTopic: Opt.some(DefaultPubsubTopic), message: message.toRelayWakuMessage()
    )
    let response = await restLightPushTest.restClient.sendPushRequest(requestBody)

    # The second push finds no relay peer, so it gets 505.
    # Without the second push, the answer is the 504 of the scheduled refresh.
    check:
      response.status == 505
      rlnCalls.refreshCalls == 1

  asyncTest "A node running the lightpush service pushes through itself":
    # Given a service node set up as the node factory does: lightpush service
    # and client both mounted, and no remote lightpush peer known
    let restLightPushTest = await RestLightPushTest.init(selfHostedLightPush = true)
    let serviceNode = restLightPushTest.serviceNode

    let simpleHandler = proc(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    restLightPushTest.consumerNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error
    serviceNode.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error

    # When pushing through the service node's own REST API
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic, payload = toBytes("TEST-SELF")
      )
      .toRelayWakuMessage()
    let requestBody =
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    let response = await restLightPushTest.restClient.sendPushRequest(requestBody)

    # Then it is relayed by the node itself, without dialling another peer
    check:
      response.status == 200
      response.data.relayPeerCount == Opt.some(1.uint32)

    await restLightPushTest.shutdown()

  asyncTest "Push message bad-request":
    # Given
    let restLightPushTest = await RestLightPushTest.init()
    let simpleHandler = proc(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    restLightPushTest.serviceNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error
    check:
      toSeq(restLightPushTest.serviceNode.wakuRelay.subscribedTopics).len == 1

    # When
    let badMessage1: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic, payload = toBytes("")
      )
      .toRelayWakuMessage()
    let badRequestBody1 =
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: badMessage1)

    let badMessage2: RelayWakuMessage =
      fakeWakuMessage(contentTopic = "", payload = toBytes("Sthg")).toRelayWakuMessage()
    let badRequestBody2 =
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: badMessage2)

    let badRequestBody3 =
      PushRequest(pubsubTopic: Opt.none(PubsubTopic), message: badMessage2)

    # var response: RestResponse[PushResponse]

    var response = await restLightPushTest.restClient.sendPushRequest(badRequestBody1)

    # Then
    check:
      response.status == 400
      response.data.statusDesc.isSome()
      response.data.statusDesc.get().startsWith("Invalid push request")

    # when
    response = await restLightPushTest.restClient.sendPushRequest(badRequestBody2)

    # Then
    check:
      response.status == 400
      response.data.statusDesc.isSome()
      response.data.statusDesc.get().startsWith("Invalid push request")

    # when
    response = await restLightPushTest.restClient.sendPushRequest(badRequestBody3)

    # Then
    check:
      response.data.statusDesc.isSome()
      response.data.statusDesc.get().startsWith("Invalid push request")

    await restLightPushTest.shutdown()

  asyncTest "Request rate limit push message":
    # Given
    let budgetCap = 3
    let tokenPeriod = 500.millis
    let restLightPushTest = await RestLightPushTest.init((budgetCap, tokenPeriod))
    let simpleHandler = proc(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    restLightPushTest.consumerNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error

    restLightPushTest.serviceNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error
    check:
      toSeq(restLightPushTest.serviceNode.wakuRelay.subscribedTopics).len == 1

    # When
    let pushProc = proc() {.async.} =
      let message: RelayWakuMessage = fakeWakuMessage(
          contentTopic = DefaultContentTopic, payload = toBytes("TEST-1")
        )
        .toRelayWakuMessage()

      let requestBody =
        PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
      let response = await restLightPushTest.restClient.sendPushRequest(requestBody)

      echo "response", $response

      # Then
      check:
        response.status == 200
        response.data.relayPeerCount == Opt.some(1.uint32)

    let pushRejectedProc = proc() {.async.} =
      let message: RelayWakuMessage = fakeWakuMessage(
          contentTopic = DefaultContentTopic, payload = toBytes("TEST-1")
        )
        .toRelayWakuMessage()

      let requestBody =
        PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
      let response = await restLightPushTest.restClient.sendPushRequest(requestBody)

      echo "response", $response

      # Then
      check:
        response.status == 429
        response.data.statusDesc.isSome() # Ensure error status description is present
        response.data.statusDesc.get().startsWith(
          "Request rejected due to too many requests"
        ) # Check specific error message

    await pushProc()
    await pushProc()
    await pushProc()
    await pushRejectedProc()

    await sleepAsync(tokenPeriod)

    for runCnt in 0 ..< 3:
      let startTime = Moment.now()
      for sendCnt in 0 ..< budgetCap:
        await pushProc()

      let endTime = Moment.now()
      let elapsed: Duration = (endTime - startTime)
      await sleepAsync(tokenPeriod - elapsed + 10.millis)

    await restLightPushTest.shutdown()

  asyncTest "A pushed message is read back on the relay peer of the service node - POST /lightpush/v3/message, GET /relay/v1/messages/{topic}":
    # Given the consumer node subscribed over REST and known to the service node
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    let restServerForConsumer =
      WakuRestServerRef.init(parseIpAddress("127.0.0.1"), Port(0)).tryGet()
    installRelayApiHandlers(
      restServerForConsumer.router, restLightPushTest.consumerNode, MessageCache.init()
    )
    restServerForConsumer.start()
    defer:
      await restServerForConsumer.stop()
      await restServerForConsumer.closeWait()

    let clientTwdConsumerNode = newRestHttpClient(restServerForConsumer.localAddress())

    let subscribeResponse =
      await clientTwdConsumerNode.relayPostSubscriptionsV1(@[DefaultPubsubTopic])
    check subscribeResponse.status == 200
    checkUntilTimeout:
      restLightPushTest.serviceNode.hasGossipsubPeer(
        DefaultPubsubTopic, restLightPushTest.consumerNode.peerInfo.peerId
      )

    # When a message with every optional field set is pushed
    let sent = RelayWakuMessage(
      payload: base64.encode(EMOJI),
      contentTopic: Opt.some(ContentTopic("/test/1/wäku-lightpush/proto")),
      version: Opt.some(Natural(10)),
      timestamp: Opt.some(now()),
      meta: Opt.some(base64.encode("test-meta")),
      ephemeral: Opt.some(true),
      proof: Opt.some(base64.encode("test-proof")),
    )
    let pushResponse = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: sent)
    )
    check:
      pushResponse.status == 200
      pushResponse.data.relayPeerCount == Opt.some(1.uint32)

    # Then the relay peer reads it back over REST with every field unchanged
    let received =
      await clientTwdConsumerNode.waitForRelayMessages(DefaultPubsubTopic, 1)
    check:
      received.mapIt(it.payload) == @[sent.payload]
      received.mapIt(it.contentTopic) == @[sent.contentTopic]
      received.mapIt(it.version) == @[sent.version]
      received.mapIt(it.timestamp) == @[sent.timestamp]
      received.mapIt(it.meta) == @[sent.meta]
      received.mapIt(it.ephemeral) == @[sent.ephemeral]
      received.mapIt(it.proof) == @[sent.proof]

  asyncTest "A message pushed twice is answered 400 the second time and handed to the service node's handlers once - POST /lightpush/v3/message":
    # Given the service node and its relay peer subscribed over REST
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    let restAddress = parseIpAddress("127.0.0.1")
    let
      serviceServer = WakuRestServerRef.init(restAddress, Port(0)).tryGet()
      consumerServer = WakuRestServerRef.init(restAddress, Port(0)).tryGet()
    installRelayApiHandlers(
      serviceServer.router, restLightPushTest.serviceNode, MessageCache.init()
    )
    installRelayApiHandlers(
      consumerServer.router, restLightPushTest.consumerNode, MessageCache.init()
    )
    serviceServer.start()
    consumerServer.start()
    defer:
      await allFutures(serviceServer.stop(), consumerServer.stop())
      await allFutures(serviceServer.closeWait(), consumerServer.closeWait())

    restLightPushTest.serviceNode.setLabelDefaultShard()
    restLightPushTest.consumerNode.setLabelDefaultShard()
    let
      serviceClient = newRestHttpClient(serviceServer.localAddress())
      consumerClient = newRestHttpClient(consumerServer.localAddress())
      netOut = [DefaultPubsubTopic, "net", "out"]
    for client in [serviceClient, consumerClient]:
      let response = await client.relayPostSubscriptionsV1(@[DefaultPubsubTopic])
      check response.status == 200
    checkUntilTimeout:
      restLightPushTest.serviceNode.hasGossipsubPeer(
        DefaultPubsubTopic, restLightPushTest.consumerNode.peerInfo.peerId
      )

    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic, payload = toBytes("TEST-TWICE")
      )
      .toRelayWakuMessage()
    let requestBody =
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    let sentBefore = relayNetworkBytes(netOut)

    # When the same message is pushed twice, with the service node's messages read in between
    let firstResponse = await restLightPushTest.restClient.sendPushRequest(requestBody)
    let onConsumer = await consumerClient.waitForRelayMessages(DefaultPubsubTopic, 1)
    let firstOnService = await serviceClient.waitForRelayMessages(DefaultPubsubTopic, 1)
    let sentAfterFirst = relayNetworkBytes(netOut)
    let secondResponse = await restLightPushTest.restClient.sendPushRequest(requestBody)

    # Then the second push is answered as a duplicate, and the service node neither returns the message again nor sends it to its relay peer
    let secondOnService = await serviceClient.relayGetMessagesV1(DefaultPubsubTopic)
    let secondOnConsumer = await consumerClient.relayGetMessagesV1(DefaultPubsubTopic)
    check:
      firstResponse.status == 200
      firstResponse.data.relayPeerCount == Opt.some(1.uint32)
      firstOnService.mapIt(it.payload) == @[message.payload]
      onConsumer.mapIt(it.payload) == @[message.payload]
      sentAfterFirst > sentBefore
      secondResponse.status == 400
      secondResponse.data.statusDesc == Opt.some("Dropping already-seen message")
      secondResponse.data.relayPeerCount == Opt.none(uint32)
      secondOnService.status == 200
      secondOnService.data.len == 0
      relayNetworkBytes(netOut) == sentAfterFirst
      secondOnConsumer.status == 200
      secondOnConsumer.data.len == 0

  asyncTest "Push a message with an invalid body - POST /lightpush/v3/message":
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    let
      path = "/lightpush/v3/message"
      jsonHeader: seq[HttpHeaderTuple] = @[("Content-Type", "application/json")]
      payload = string(base64.encode("TEST-PAYLOAD"))
      validMessage =
        "{\"payload\": \"" & payload & "\", \"contentTopic\": \"" & DefaultContentTopic &
        "\"}"

    # When the body does not decode into a push request
    let invalidBodies = [
      $ %*{
        "pubsubTopic": [DefaultPubsubTopic],
        "message": {"payload": payload, "contentTopic": DefaultContentTopic},
      },
      $ %*{"pubsubTopic": DefaultPubsubTopic},
      "{\"pubsubTopic\": \"" & DefaultPubsubTopic & "\", \"message\": " & validMessage &
        ", \"message\": " & validMessage & "}",
    ]

    # Then each is rejected as an invalid push request
    for body in invalidBodies:
      let response = await issueRequest(
        restLightPushTest.restServer.getAddress(path), MethodPost, jsonHeader, body
      )
      let data = parseJson(response.data)
      # The answer carries the decoder's reason and not a printed response object.
      check:
        response.status == 400
        data["statusDesc"].getStr().startsWith(
          "Invalid push request! Invalid content body, could not decode: Unable to deserialize data: body("
        )
        "errobj" notin data["statusDesc"].getStr()

    # And the answer says which field is missing
    let missingMessage = await issueRequest(
      restLightPushTest.restServer.getAddress(path),
      MethodPost,
      jsonHeader,
      invalidBodies[1],
    )
    check:
      missingMessage.status == 400
      parseJson(missingMessage.data)["statusDesc"].getStr().contains(
        "Field `message` is missing"
      )

    # When a field that must be base64 is not
    let notBase64Bodies = [
      $ %*{
        "pubsubTopic": DefaultPubsubTopic,
        "message": {"payload": "Hello World!", "contentTopic": DefaultContentTopic},
      },
      $ %*{
        "pubsubTopic": DefaultPubsubTopic,
        "message": {
          "payload": payload,
          "contentTopic": DefaultContentTopic,
          "meta": "Hello World!",
        },
      },
    ]

    # Then the request is rejected as an invalid message
    for body in notBase64Bodies:
      let response = await issueRequest(
        restLightPushTest.restServer.getAddress(path), MethodPost, jsonHeader, body
      )
      let data = parseJson(response.data)
      check:
        response.status == 400
        data["statusDesc"].getStr() == "Invalid message! Incorrect base64 string"

  asyncTest "A push whose meta is at the limit is relayed - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    let simpleHandler = proc(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    restLightPushTest.consumerNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error
    restLightPushTest.serviceNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error
    checkUntilTimeout:
      restLightPushTest.serviceNode.hasGossipsubPeer(
        DefaultPubsubTopic, restLightPushTest.consumerNode.peerInfo.peerId
      )

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic,
        payload = toBytes("TEST-1"),
        meta = newSeq[byte](MaxMetaAttrLength),
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    )

    # Then
    check:
      response.status == 200
      response.data.relayPeerCount == Opt.some(1.uint32)
      response.data.statusDesc == Opt.none(string)

  asyncTest "A push whose meta exceeds the limit is answered 400 with the service's reason - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic,
        payload = toBytes("TEST-1"),
        meta = newSeq[byte](MaxMetaAttrLength + 1),
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    )

    # Then
    # The client passes through the service's BAD_REQUEST, whose requestId is N/A.
    check:
      response.status == 400
      response.data.statusDesc ==
        Opt.some("decode_rpc_failure: (kind: InvalidLengthField, field: \"meta\")")
      response.data.relayPeerCount == Opt.none(uint32)

  asyncTest "A push whose meta exceeds the limit is answered 400 by a node running the lightpush service - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init(selfHostedLightPush = true)
    defer:
      await restLightPushTest.shutdown()

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic,
        payload = toBytes("TEST-1"),
        meta = newSeq[byte](MaxMetaAttrLength + 1),
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    )

    # Then
    check:
      response.status == 400
      response.data.statusDesc ==
        Opt.some("decode_rpc_failure: (kind: InvalidLengthField, field: \"meta\")")
      response.data.relayPeerCount == Opt.none(uint32)

  asyncTest "A push of a message encoded at the maximum size is relayed - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    let simpleHandler = proc(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    restLightPushTest.consumerNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error
    restLightPushTest.serviceNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error

    # When
    let message = fakeWakuMessageEncodedAt(int(DefaultMaxWakuMessageSize))
    check message.encode().len == int(DefaultMaxWakuMessageSize)

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(
        pubsubTopic: Opt.some(DefaultPubsubTopic), message: message.toRelayWakuMessage()
      )
    )

    # Then the service node relays it to its one relay peer
    check:
      response.status == 200
      response.data.relayPeerCount == Opt.some(1.uint32)

  asyncTest "A push of a message encoded at the maximum size is relayed by a node running the lightpush service - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init(selfHostedLightPush = true)
    defer:
      await restLightPushTest.shutdown()

    let simpleHandler = proc(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      await sleepAsync(0.milliseconds)

    restLightPushTest.consumerNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error
    restLightPushTest.serviceNode.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), simpleHandler
    ).isOkOr:
      assert false, "Failed to subscribe to relay: " & $error

    # When
    let message = fakeWakuMessageEncodedAt(int(DefaultMaxWakuMessageSize))
    check message.encode().len == int(DefaultMaxWakuMessageSize)

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(
        pubsubTopic: Opt.some(DefaultPubsubTopic), message: message.toRelayWakuMessage()
      )
    )

    # Then the service node relays it to its one relay peer
    check:
      response.status == 200
      response.data.relayPeerCount == Opt.some(1.uint32)

  asyncTest "Push a message over the size limit - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    # When
    # Over the relay limit but within the lightpush read cap, so relay rejects it
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic,
        payload = getByteSequence(DefaultMaxWakuMessageSize + 1),
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    )

    # Then
    check:
      response.status == 413
      response.data.statusDesc ==
        Opt.some(
          fmt"Message size exceeded maximum of: {DefaultMaxWakuMessageSize} bytes"
        )

  asyncTest "A push over the size limit is answered 413 by a node running the lightpush service - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init(selfHostedLightPush = true)
    defer:
      await restLightPushTest.shutdown()

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic,
        payload = getByteSequence(DefaultMaxWakuMessageSize + 1),
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    )

    # Then
    check:
      response.status == 413
      response.data.statusDesc ==
        Opt.some(
          fmt"Message size exceeded maximum of: {DefaultMaxWakuMessageSize} bytes"
        )

  asyncTest "A push over the lightpush read cap is answered 413 - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic, payload = getByteSequence(maxRpcSize + 1024)
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    )

    # Then
    check:
      response.status == 413
      response.data.statusDesc == Opt.some(fmt"request exceeds {maxRpcSize} bytes")

  asyncTest "A push over the lightpush read cap is answered 413 by a node running the lightpush service - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init(selfHostedLightPush = true)
    defer:
      await restLightPushTest.shutdown()

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic, payload = getByteSequence(maxRpcSize + 1024)
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    )

    # Then
    # A node pushing through itself has no read cap, so the relay size check answers.
    check:
      response.status == 413
      response.data.statusDesc ==
        Opt.some(
          fmt"Message size exceeded maximum of: {DefaultMaxWakuMessageSize} bytes"
        )

  asyncTest "A push without pubsubTopic under static sharding is answered 400 - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic, payload = toBytes("TEST-1")
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.none(PubsubTopic), message: message)
    )

    # Then
    check:
      response.status == 400
      response.data.statusDesc ==
        Opt.some("Pubsub topic must be specified when static sharding is enabled")

  asyncTest "A push without pubsubTopic under static sharding is answered 400 by a node running the lightpush service - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init(selfHostedLightPush = true)
    defer:
      await restLightPushTest.shutdown()

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = DefaultContentTopic, payload = toBytes("TEST-1")
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.none(PubsubTopic), message: message)
    )

    # Then
    check:
      response.status == 400
      response.data.statusDesc ==
        Opt.some("Pubsub topic must be specified when static sharding is enabled")

  asyncTest "A push without pubsubTopic and with an invalid content topic under autosharding is answered 400 by a node running the lightpush service - POST /lightpush/v3/message":
    # Given
    let restLightPushTest = await RestLightPushTest.init(selfHostedLightPush = true)
    defer:
      await restLightPushTest.shutdown()
    let serviceNode = restLightPushTest.serviceNode
    check serviceNode.mountAutoSharding(DefaultClusterId, 8).isOk()

    # When
    let message: RelayWakuMessage = fakeWakuMessage(
        contentTopic = "foo", payload = toBytes("TEST-1")
      )
      .toRelayWakuMessage()

    let response = await restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.none(PubsubTopic), message: message)
    )

    # Then
    check:
      response.status == 400
      response.data.statusDesc ==
        Opt.some(
          "Invalid content-topic:invalid format: content-topic 'foo' must start with slash"
        )

  asyncTest "POST /lightpush/v3/message returns HTTP 503 when the service peer does not reply":
    let restLightPushTest = await RestLightPushTest.init()
    defer:
      await restLightPushTest.shutdown()

    let releaseRequest = newAsyncEvent()
    var requestReceived = false
    defer:
      releaseRequest.fire()
    proc silentHandler(
        conn: Connection, proto: ProtoCodec
    ) {.async: (raises: [CancelledError]).} =
      try:
        discard await conn.readLp(int(maxRpcSize))
        requestReceived = true
        await releaseRequest.wait()
      except LPStreamError:
        discard

    restLightPushTest.serviceNode.wakuLightPush.handler = silentHandler

    let message = fakeWakuMessage(
        contentTopic = DefaultContentTopic, payload = toBytes("TEST-TIMEOUT")
      )
      .toRelayWakuMessage()

    let responseFut = restLightPushTest.restClient.sendPushRequest(
      PushRequest(pubsubTopic: Opt.some(DefaultPubsubTopic), message: message)
    )
    check await responseFut.withTimeout(
      FutTimeoutForPushRequestProcessing + chronos.seconds(5)
    )
    if not responseFut.completed():
      return
    let response = responseFut.read()
    check:
      requestReceived
      response.status == 503
      "Lightpush read timed out after: " in response.data.statusDesc.get("")
