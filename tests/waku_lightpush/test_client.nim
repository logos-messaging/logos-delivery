{.used.}

import
  results, std/[strscans, strutils], testutils/unittests, chronos, libp2p/crypto/crypto

import
  logos_delivery/waku/[
    node/peer_manager,
    waku_core,
    waku_lightpush,
    waku_lightpush/client,
    waku_lightpush/protocol_metrics,
    rln/markers,
  ],
  ../testlib/[assertions, wakucore, testasync, futures],
  ./lightpush_utils,
  ../resources/[pubsub_topics, content_topics, payloads]

type
  FailedWriteConnectionRef = ref object of Connection
  StalledWriteConnectionRef = ref object of Connection
    writeCancelled: bool

method write(
    conn: FailedWriteConnectionRef, data: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  raise newException(LPStreamError, "test write failure")

method write(
    conn: StalledWriteConnectionRef, data: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  try:
    await sleepAsync(chronos.seconds(30))
  except CancelledError as exc:
    conn.writeCancelled = true
    raise exc

suite "Waku Lightpush Client":
  var
    handlerFuture {.threadvar.}: Future[(PubsubTopic, WakuMessage)]
    handler {.threadvar.}: PushRequestHandler

    serverSwitch {.threadvar.}: Switch
    clientSwitch {.threadvar.}: Switch
    server {.threadvar.}: WakuLightPush
    client {.threadvar.}: WakuLightPushClient

    serverRemotePeerInfo {.threadvar.}: RemotePeerInfo
    clientPeerId {.threadvar.}: PeerId
    pubsubTopic {.threadvar.}: PubsubTopic
    contentTopic {.threadvar.}: ContentTopic
    message {.threadvar.}: WakuMessage

  asyncSetup:
    handlerFuture = newPushHandlerFuture()
    handler = proc(
        peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
    ): Future[WakuLightPushResult] {.async.} =
      let msgLen = message.encode().len
      if msgLen > int(DefaultMaxWakuMessageSize) + 64 * 1024:
        return lighpushErrorResult(
          LightPushErrorCode.PAYLOAD_TOO_LARGE, "length greater than maxMessageSize",
          PublishLocalErrorCode.RelayMessageTooLarge,
        )
      handlerFuture.complete((pubsubTopic, message))
      # return that we published the message to 1 peer.
      return ok(1)

    serverSwitch = newTestSwitch()
    clientSwitch = newTestSwitch()
    server = await newTestWakuLightpushNode(serverSwitch, handler)
    client = newTestWakuLightpushClient(clientSwitch)

    await allFutures(serverSwitch.start(), clientSwitch.start())

    serverRemotePeerInfo = serverSwitch.peerInfo.toRemotePeerInfo()
    clientPeerId = clientSwitch.peerInfo.peerId
    pubsubTopic = DefaultPubsubTopic
    contentTopic = DefaultContentTopic
    message = fakeWakuMessage()

  asyncTeardown:
    await allFutures(clientSwitch.stop(), serverSwitch.stop())

  suite "Verification of PushRequest Payload":
    asyncTest "Valid Payload Types":
      # Given the following payloads
      let
        message2 = fakeWakuMessage(payloads.ALPHABETIC, content_topics.CURRENT)
        message3 = fakeWakuMessage(payloads.ALPHANUMERIC, content_topics.TESTNET)
        message4 = fakeWakuMessage(payloads.ALPHANUMERIC_SPECIAL, content_topics.PLAIN)
        message5 = fakeWakuMessage(payloads.EMOJI, content_topics.CURRENT)
        message6 = fakeWakuMessage(payloads.CODE, content_topics.TESTNET)
        message7 = fakeWakuMessage(payloads.QUERY, content_topics.PLAIN)
        message8 = fakeWakuMessage(payloads.TEXT_SMALL, content_topics.CURRENT)
        message9 = fakeWakuMessage(payloads.TEXT_LARGE, content_topics.TESTNET)

      # When publishing a valid payload
      let publishResponse =
        await client.publish(Opt.some(pubsubTopic), message, serverRemotePeerInfo)

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      check (pubsubTopic, message) == handlerFuture.read()

      # When publishing a valid payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse2 = await client.publish(
        Opt.some(pubsub_topics.CURRENT), message2, serverRemotePeerInfo
      )

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse2
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      check (pubsub_topics.CURRENT, message2) == handlerFuture.read()

      # When publishing a valid payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse3 = await client.publish(
        Opt.some(pubsub_topics.CURRENT_NESTED), message3, serverRemotePeerInfo
      )

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse3
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      check (pubsub_topics.CURRENT_NESTED, message3) == handlerFuture.read()

      # When publishing a valid payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse4 = await client.publish(
        Opt.some(pubsub_topics.SHARDING), message4, serverRemotePeerInfo
      )

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse4
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      check (pubsub_topics.SHARDING, message4) == handlerFuture.read()

      # When publishing a valid payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse5 = await client.publish(
        Opt.some(pubsub_topics.PLAIN), message5, serverRemotePeerInfo
      )

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse5
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      check (pubsub_topics.PLAIN, message5) == handlerFuture.read()

      # When publishing a valid payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse6 = await client.publish(
        Opt.some(pubsub_topics.LEGACY), message6, serverRemotePeerInfo
      )

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse6
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      check (pubsub_topics.LEGACY, message6) == handlerFuture.read()

      # When publishing a valid payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse7 = await client.publish(
        Opt.some(pubsub_topics.LEGACY_NESTED), message7, serverRemotePeerInfo
      )

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse7
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      check (pubsub_topics.LEGACY_NESTED, message7) == handlerFuture.read()

      # When publishing a valid payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse8 = await client.publish(
        Opt.some(pubsub_topics.LEGACY_ENCODING), message8, serverRemotePeerInfo
      )

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse8
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      check (pubsub_topics.LEGACY_ENCODING, message8) == handlerFuture.read()

      # When publishing a valid payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse9 =
        await client.publish(Opt.some(pubsubTopic), message9, serverRemotePeerInfo)

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse9
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      check (pubsubTopic, message9) == handlerFuture.read()

    asyncTest "Valid Payload Sizes":
      # Given some valid payloads
      let
        overheadBytes: uint64 = 112
        message1 =
          fakeWakuMessage(contentTopic = contentTopic, payload = getByteSequence(1024))
          # 1KiB
        message2 = fakeWakuMessage(
          contentTopic = contentTopic, payload = getByteSequence(10 * 1024)
        ) # 10KiB
        message3 = fakeWakuMessage(
          contentTopic = contentTopic, payload = getByteSequence(100 * 1024)
        ) # 100KiB
        message4 = fakeWakuMessage(
          contentTopic = contentTopic,
          payload = getByteSequence(DefaultMaxWakuMessageSize - overheadBytes - 1),
        ) # Inclusive Limit
        message5 = fakeWakuMessage(
          contentTopic = contentTopic,
          payload = getByteSequence(DefaultMaxWakuMessageSize + 64 * 1024),
        ) # Exclusive Limit

      # When publishing the 1KiB payload
      let publishResponse1 =
        await client.publish(Opt.some(pubsubTopic), message1, serverRemotePeerInfo)

      # Then the message is received by the server
      assertResultOk publishResponse1
      check (pubsubTopic, message1) == (await handlerFuture.waitForResult()).value()

      # When publishing the 10KiB payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse2 =
        await client.publish(Opt.some(pubsubTopic), message2, serverRemotePeerInfo)

      # Then the message is received by the server
      assertResultOk publishResponse2
      check (pubsubTopic, message2) == (await handlerFuture.waitForResult()).value()

      # When publishing the 100KiB payload
      handlerFuture = newPushHandlerFuture()
      let publishResponse3 =
        await client.publish(Opt.some(pubsubTopic), message3, serverRemotePeerInfo)

      # Then the message is received by the server
      assertResultOk publishResponse3
      check (pubsubTopic, message3) == (await handlerFuture.waitForResult()).value()

      # When publishing the 1MiB + 63KiB + 911B payload (1113999B)
      handlerFuture = newPushHandlerFuture()
      let publishResponse4 =
        await client.publish(Opt.some(pubsubTopic), message4, serverRemotePeerInfo)

      # Then the message is received by the server
      assertResultOk publishResponse4
      check (pubsubTopic, message4) == (await handlerFuture.waitForResult()).value()

      # When publishing the 1MiB + 63KiB + 912B payload (1114000B)
      handlerFuture = newPushHandlerFuture()
      let publishResponse5 =
        await client.publish(Opt.some(pubsubTopic), message5, serverRemotePeerInfo)

      # Then the message is not received by the server
      check:
        publishResponse5.isErr()
        publishResponse5.error.code == LightPushErrorCode.PAYLOAD_TOO_LARGE
        (await handlerFuture.waitForResult()).isErr()

    asyncTest "A request over the server's max message size is rejected unread":
      # Given a server whose max message size is well below the payload
      let
        smallSwitch = newTestSwitch()
        smallServer =
          await newTestWakuLightpushNode(smallSwitch, handler, maxMessageSize = 1024)
        bigMessage = fakeWakuMessage(
          contentTopic = contentTopic,
          payload = getByteSequence(DefaultSafetyBufferProtocolOverhead + 2048),
        )
      await smallSwitch.start()
      defer:
        await smallSwitch.stop()

      # When publishing it
      let publishResponse = await client.publish(
        Opt.some(pubsubTopic), bigMessage, smallSwitch.peerInfo.toRemotePeerInfo()
      )

      # Then the server replies that it is too large and never handles it
      check:
        publishResponse.isErr()
        publishResponse.error.code == LightPushErrorCode.PAYLOAD_TOO_LARGE
        (await handlerFuture.waitForResult()).isErr()

    asyncTest "Invalid Encoding Payload":
      # Given a payload with an invalid encoding
      let fakeBuffer = @[byte(42)]

      # When publishing the payload
      let publishResponse = await server.handleRequest(clientPeerId, fakeBuffer)

      # And the error is returned
      check:
        publishResponse.requestId == "N/A"
        publishResponse.statusCode == LightPushErrorCode.BAD_REQUEST
        publishResponse.statusDesc.isSome()
        scanf(publishResponse.statusDesc.get(), decodeRpcFailure)

    asyncTest "A message whose meta exceeds the limit is rejected with the service's BAD_REQUEST":
      # Given a message whose meta is one byte over the limit
      let message = fakeWakuMessage(meta = newSeq[byte](MaxMetaAttrLength + 1))

      # When publishing it
      let publishResponse =
        await client.publish(Opt.some(pubsubTopic), message, serverRemotePeerInfo)

      # Then the service's decode error reaches the caller
      check:
        publishResponse.isErr()
        publishResponse.error.code == LightPushErrorCode.BAD_REQUEST
        publishResponse.error.desc.get("").startsWith(decodeRpcFailure)

    asyncTest "Handle Error":
      # Given a lightpush server that fails
      let
        handlerError = "handler-error"
        handlerFuture2 = newFuture[void]()
        handler2 = proc(
            peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
        ): Future[WakuLightPushResult] {.async.} =
          handlerFuture2.complete()
          return lighpushErrorResult(
            LightPushErrorCode.PAYLOAD_TOO_LARGE, handlerError,
            PublishLocalErrorCode.RelayMessageTooLarge,
          )

      let
        serverSwitch2 = newTestSwitch()
        server2 = await newTestWakuLightpushNode(serverSwitch2, handler2)

      await serverSwitch2.start()

      let serverRemotePeerInfo2 = serverSwitch2.peerInfo.toRemotePeerInfo()

      # When publishing a payload
      let publishResponse =
        await client.publish(Opt.some(pubsubTopic), message, serverRemotePeerInfo2)

      # Then the response is negative
      check:
        publishResponse.error.code == LightPushErrorCode.PAYLOAD_TOO_LARGE
        publishResponse.error.desc == Opt.some(handlerError)
        publishResponse.error.localErrorCode == PublishLocalErrorCode.None
        (await handlerFuture2.waitForResult()).isOk()

      # Cleanup
      await serverSwitch2.stop()

    asyncTest "Check timestamp is not zero":
      ## This test validates that, even the generated message has a timestamp of 0,
      ## the node will eventually set a timestamp when publishing the message.
      let
        zeroTimestamp = 0
        meta = "TEST-META"
        message = fakeWakuMessage(
          payloads.ALPHABETIC, content_topics.CURRENT, meta, zeroTimestamp
        )

      # When publishing a valid payload
      let publishResponse =
        await client.publish(Opt.some(pubsubTopic), message, serverRemotePeerInfo)

      # Then the message is received by the server
      discard await handlerFuture.withTimeout(FUTURE_TIMEOUT)
      assertResultOk publishResponse
      check handlerFuture.finished()

      # And the message is received with the correct topic and payload
      let (readPubsubTopic, readMessage) = handlerFuture.read()

      check:
        pubsubTopic == readPubsubTopic
        message.payload == readMessage.payload
        message.contentTopic == readMessage.contentTopic
        message.meta == readMessage.meta
        message.timestamp != readMessage.timestamp
        message.ephemeral == readMessage.ephemeral
        message.proof == readMessage.proof
        message.version == readMessage.version
        readMessage.timestamp > 0

  suite "Verification of PushResponse Payload":
    asyncTest "Positive Responses":
      # When sending a valid PushRequest
      let publishResponse =
        await client.publish(Opt.some(pubsubTopic), message, serverRemotePeerInfo)

      # Then the response is positive
      assertResultOk publishResponse

    # TODO: Improve: Add more negative responses variations
    asyncTest "Negative Responses":
      # Given a server that does not support Waku Lightpush
      let
        serverSwitch2 = newTestSwitch()
        serverRemotePeerInfo2 = serverSwitch2.peerInfo.toRemotePeerInfo()

      await serverSwitch2.start()
      defer:
        await serverSwitch2.stop()

      # When sending an invalid PushRequest
      let publishResponse =
        await client.publish(Opt.some(pubsubTopic), message, serverRemotePeerInfo2)

      # Then the response reports a dial failure
      check:
        publishResponse.isErr()
        publishResponse.error.code == LightPushErrorCode.NO_PEERS_TO_RELAY
        publishResponse.error.desc ==
          Opt.some(dialFailure & ": " & $serverRemotePeerInfo2 & " is not accessible")
        publishResponse.error.localErrorCode == PublishLocalErrorCode.DialFailure

    asyncTest "a request write failure leaves delivery uncertain":
      let conn = FailedWriteConnectionRef(
        peerId: serverRemotePeerInfo.peerId, isClosed: true, isEof: true
      )
      let res = await client.publish(Opt.some(pubsubTopic), message, Connection(conn))
      check:
        res.isErr()
        res.error.code == LightPushErrorCode.INTERNAL_SERVER_ERROR
        res.error.localErrorCode == PublishLocalErrorCode.RequestWriteFailed
        not res.error.localErrorCode.notSent()

    asyncTest "the exchange timeout cancels a stalled request write":
      let conn = StalledWriteConnectionRef(
        peerId: serverRemotePeerInfo.peerId, isClosed: true, isEof: true
      )
      let res = await client
        .publish(
          Opt.some(pubsubTopic),
          message,
          Connection(conn),
          exchangeTimeout = chronos.milliseconds(50),
        )
        .wait(chronos.seconds(2))
      check:
        conn.writeCancelled
        res.isErr()
        res.error.localErrorCode == PublishLocalErrorCode.RequestWriteFailed
        not res.error.localErrorCode.notSent()

suite "Waku Lightpush Client - response size":
  asyncTest "a response above the read limit is an error result":
    let
      serverSwitch = newTestSwitch()
      clientSwitch = newTestSwitch()
    proc reply(conn: Connection, proto: string) {.async: (raises: [CancelledError]).} =
      try:
        let buf = await conn.readLp(int(DefaultMaxWakuMessageSize) * 2)
        let req = LightpushRequest.decode(buf).valueOr:
          return
        let resp = LightPushResponse(
          requestId: req.requestId,
          statusCode: LightPushSuccessCode.SUCCESS,
          statusDesc: Opt.some('x'.repeat(DefaultMaxPushResponseSize + 1)),
        )
        await conn.writeLp(resp.encode())
      except LPStreamError:
        return

    serverSwitch.mount(LPProtocol.new(codecs = @[WakuLightPushCodec], handler = reply))
    let client = newTestWakuLightpushClient(clientSwitch)
    await allFutures(serverSwitch.start(), clientSwitch.start())

    let res = await client.publish(
      Opt.some(DefaultPubsubTopic),
      fakeWakuMessage(),
      serverSwitch.peerInfo.toRemotePeerInfo(),
    )
    check:
      res.isErr()
      res.error.localErrorCode == PublishLocalErrorCode.ResponseReadFailed
      not res.error.localErrorCode.notSent()

    await allFutures(clientSwitch.stop(), serverSwitch.stop())

suite "Waku Lightpush error status":
  test "only an INVALID_MESSAGE reply with the RLN validator text is RlnRejectedByService":
    proc codeOfReply(code: LightPushStatusCode, desc: string): PublishLocalErrorCode =
      let reply =
        LightPushResponse(requestId: "1", statusCode: code, statusDesc: Opt.some(desc))
      return reply.toPushResult().error.localErrorCode

    check:
      codeOfReply(LightPushErrorCode.INVALID_MESSAGE, RlnValidatorErrorMsg & ": x") ==
        PublishLocalErrorCode.RlnRejectedByService
      # The service node has no proof for the message, and it rejected no proof.
      codeOfReply(LightPushErrorCode.OUT_OF_RLN_PROOF, "out of proof") ==
        PublishLocalErrorCode.None
      codeOfReply(LightPushErrorCode.SERVICE_NOT_AVAILABLE, RlnValidatorErrorMsg) ==
        PublishLocalErrorCode.None
      codeOfReply(LightPushErrorCode.INVALID_MESSAGE, "another rejection") ==
        PublishLocalErrorCode.None

  test "isRlnRejection is true only for the three RLN local error codes":
    check:
      PublishLocalErrorCode.RlnRejectedLocally.isRlnRejection()
      PublishLocalErrorCode.RlnRejectedByService.isRlnRejection()
      PublishLocalErrorCode.RlnRefreshScheduled.isRlnRejection()
      not PublishLocalErrorCode.RelayValidationFailed.isRlnRejection()
      not PublishLocalErrorCode.RlnProofAttachmentFailed.isRlnRejection()
        # also a proof that this node failed to attach
      not PublishLocalErrorCode.None.isRlnRejection() # also an OUT_OF_RLN_PROOF reply
