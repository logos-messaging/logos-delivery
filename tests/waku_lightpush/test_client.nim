{.used.}

import
  results,
  std/[importutils, strscans, strutils],
  testutils/unittests,
  chronos,
  metrics,
  libp2p/crypto/crypto

import
  logos_delivery/waku/[
    node/peer_manager,
    waku_core,
    waku_lightpush,
    waku_lightpush/client {.all.},
    waku_lightpush/protocol_metrics,
    rln/markers,
  ],
  ../testlib/[assertions, wakucore, testasync, futures, fake_tcp_server],
  ./lightpush_utils,
  ../resources/[pubsub_topics, content_topics, payloads]

type
  FailedWriteConnectionRef = ref object of Connection
  FailedReadConnectionRef = ref object of Connection
  StalledWriteConnectionRef = ref object of Connection
    writeStarted: bool
    writeCancelled: bool

  UnansweredConnectionRef = ref object of Connection
    ## A stream to a peer that takes the request, gives no reply and does not end
    ## the stream.
    readStarted: Future[void]

method write(
    conn: FailedWriteConnectionRef, data: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  raise newException(LPStreamError, "test write failure")

method write(
    conn: FailedReadConnectionRef, data: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  discard

method readOnce(
    conn: FailedReadConnectionRef, pbytes: pointer, nbytes: int
): Future[int] {.async: (raises: [CancelledError, LPStreamError]).} =
  raise newException(LPStreamError, "test read failure")

method write(
    conn: StalledWriteConnectionRef, data: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  conn.writeStarted = true
  try:
    # The write ends only when the caller cancels it.
    await Future[void].Raising([CancelledError]).init("stalled write")
  except CancelledError as exc:
    conn.writeCancelled = true
    raise exc

method write(
    conn: UnansweredConnectionRef, data: sink seq[byte]
): Future[void] {.async: (raises: [CancelledError, LPStreamError]).} =
  discard

method readOnce(
    conn: UnansweredConnectionRef, pbytes: pointer, nbytes: int
): Future[int] {.async: (raises: [CancelledError, LPStreamError]).} =
  if not conn.readStarted.finished():
    conn.readStarted.complete()
  # The read ends only when the caller cancels it.
  await Future[void].Raising([CancelledError]).init("no reply")
  return 0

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
  proc codeOfReply(code: LightPushStatusCode, desc: string): PublishLocalErrorCode =
    let reply =
      LightPushResponse(requestId: "1", statusCode: code, statusDesc: Opt.some(desc))
    return reply.toPushResult().error.localErrorCode

  test "only an INVALID_MESSAGE reply with the RLN validator text is RlnRejectedByService":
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

  test "only an INVALID_MESSAGE reply with the already-seen text is DuplicateMessageByService":
    check:
      codeOfReply(LightPushErrorCode.INVALID_MESSAGE, DuplicateMessageDesc) ==
        PublishLocalErrorCode.DuplicateMessageByService
      codeOfReply(LightPushErrorCode.SERVICE_NOT_AVAILABLE, DuplicateMessageDesc) ==
        PublishLocalErrorCode.None

  test "isDuplicate is true only for the two duplicate codes":
    check:
      PublishLocalErrorCode.DuplicateMessage.isDuplicate()
      PublishLocalErrorCode.DuplicateMessageByService.isDuplicate()
      not PublishLocalErrorCode.InvalidMessage.isDuplicate()
      not PublishLocalErrorCode.None.isDuplicate()

  test "isRlnRejection is true only for the three RLN local error codes":
    check:
      PublishLocalErrorCode.RlnRejectedLocally.isRlnRejection()
      PublishLocalErrorCode.RlnRejectedByService.isRlnRejection()
      PublishLocalErrorCode.RlnRefreshScheduled.isRlnRejection()
      not PublishLocalErrorCode.RelayValidationFailed.isRlnRejection()
      not PublishLocalErrorCode.RlnProofAttachmentFailed.isRlnRejection()
        # also a proof that this node failed to attach
      not PublishLocalErrorCode.None.isRlnRejection() # also an OUT_OF_RLN_PROOF reply

proc lightpushErrorCount(label: string): float64 =
  try:
    return logos_delivery_lightpush_v3_errors.valueByName(
      "logos_delivery_lightpush_v3_errors_total", [label]
    )
  except ValueError:
    return 0.0

suite "Waku Lightpush Client request timeout":
  var
    serverSwitch {.threadvar.}: Switch
    clientSwitch {.threadvar.}: Switch
    client {.threadvar.}: WakuLightPushClient
    wasReset {.threadvar.}: Future[bool]

  proc unresponsiveHandler(
      conn: Connection, proto: string
  ) {.async: (raises: [CancelledError]).} =
    var buf: array[32, byte]
    try:
      discard await conn.readLp(int(DefaultMaxWakuMessageSize) * 2)
      # The read after the end of the stream raises the cause of the end.
      while (await conn.readOnce(addr buf[0], buf.len)) > 0:
        discard
      discard await conn.readOnce(addr buf[0], buf.len)
      if not wasReset.finished():
        wasReset.complete(false)
    except LPStreamResetError:
      if not wasReset.finished():
        wasReset.complete(true)
    except LPStreamError:
      if not wasReset.finished():
        wasReset.complete(false)

  asyncSetup:
    privateAccess(WakuLightPushClient)
    wasReset = newFuture[bool]("stream of the request")
    serverSwitch = newTestSwitch()
    serverSwitch.mount(
      LPProtocol.new(codecs = @[WakuLightPushCodec], handler = unresponsiveHandler)
    )
    clientSwitch = newTestSwitch()
    client = newTestWakuLightpushClient(clientSwitch)
    client.pushRequestTimeout = chronos.milliseconds(300)
    await allFutures(serverSwitch.start(), clientSwitch.start())
    await clientSwitch.connect(
      serverSwitch.peerInfo.peerId, serverSwitch.peerInfo.addrs
    )

  asyncTeardown:
    await allFutures(clientSwitch.stop(), serverSwitch.stop())

  asyncTest "the request timeout ends a stalled request write":
    let beforeWriteErrs = lightpushErrorCount(writeFailure)
    let conn = StalledWriteConnectionRef(peerId: serverSwitch.peerInfo.peerId)
    conn.initStream()
    let publish =
      client.publish(Opt.some(DefaultPubsubTopic), fakeWakuMessage(), Connection(conn))
    check await publish.withTimeout(FUTURE_TIMEOUT)
    if not publish.completed():
      return
    let res = publish.read()
    check:
      conn.writeStarted
      conn.writeCancelled
      conn.wasResetLocally()
      res.isErr()
      lightpushErrorCount(writeFailure) == beforeWriteErrs + 1.0
    if res.isErr():
      check:
        res.error.code == LightPushErrorCode.SERVICE_NOT_AVAILABLE
        res.error.localErrorCode == PublishLocalErrorCode.RequestWriteFailed
        res.error.desc.get("").startsWith("Lightpush write timed out after: ")

  asyncTest "stream errors on write and read reset the stream and count errors":
    let beforeWriteErrs = lightpushErrorCount(writeFailure)
    let writeConn = FailedWriteConnectionRef(peerId: serverSwitch.peerInfo.peerId)
    writeConn.initStream()
    let writeRes = await client.publish(
      Opt.some(DefaultPubsubTopic), fakeWakuMessage(), Connection(writeConn)
    )
    check:
      writeConn.wasResetLocally()
      writeRes.isErr()
      lightpushErrorCount(writeFailure) == beforeWriteErrs + 1.0
    if writeRes.isErr():
      check:
        writeRes.error.code == LightPushErrorCode.INTERNAL_SERVER_ERROR
        writeRes.error.localErrorCode == PublishLocalErrorCode.RequestWriteFailed
        writeRes.error.desc.get("") == "Lightpush write failed: test write failure"

    let beforeReadErrs = lightpushErrorCount(readFailure)
    let readConn = FailedReadConnectionRef(peerId: serverSwitch.peerInfo.peerId)
    readConn.initStream()
    let readRes = await client.publish(
      Opt.some(DefaultPubsubTopic), fakeWakuMessage(), Connection(readConn)
    )
    check:
      readConn.wasResetLocally()
      readRes.isErr()
      lightpushErrorCount(readFailure) == beforeReadErrs + 1.0
    if readRes.isErr():
      check:
        readRes.error.code == LightPushErrorCode.INTERNAL_SERVER_ERROR
        readRes.error.localErrorCode == PublishLocalErrorCode.ResponseReadFailed
        readRes.error.desc.get("") == "Lightpush read failed: test read failure"

  asyncTest "the request timeout resets the stream of a request with no reply":
    let beforeReadErrs = lightpushErrorCount(readFailure)
    let publish = client.publish(
      Opt.some(DefaultPubsubTopic),
      fakeWakuMessage(),
      serverSwitch.peerInfo.toRemotePeerInfo(),
    )
    check await publish.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not publish.completed():
      return
    let res = publish.read()
    check:
      res.isErr()
      lightpushErrorCount(readFailure) == beforeReadErrs + 1.0
    if res.isErr():
      check:
        res.error.code == LightPushErrorCode.SERVICE_NOT_AVAILABLE
        res.error.localErrorCode == PublishLocalErrorCode.ResponseReadFailed
        res.error.desc.get("").startsWith("Lightpush read timed out after: ")
    check await wasReset.withTimeout(FUTURE_TIMEOUT)
    check wasReset.completed() and wasReset.read()

  asyncTest "a cancel of a request with no reply does not wait for the peer":
    ## A stop of the send service cancels its requests, and it must end while a
    ## peer holds the stream of a request.
    privateAccess(WakuLightPushClient)
    let conn = UnansweredConnectionRef(
      peerId: serverSwitch.peerInfo.peerId, readStarted: newFuture[void]("read started")
    )
    conn.initStream()
    # The request timeout must not end the request before the cancel.
    client.pushRequestTimeout = FUTURE_TIMEOUT_LONG
    let publish =
      client.publish(Opt.some(DefaultPubsubTopic), fakeWakuMessage(), Connection(conn))
    check await conn.readStarted.withTimeout(FUTURE_TIMEOUT)
    # `join` keeps the timeout from a cancel of `cancelAndWait`, which would wait for it.
    check await publish.cancelAndWait().join().withTimeout(FUTURE_TIMEOUT)
    check:
      publish.cancelled()
      conn.isClosed
      conn.wasResetLocally()

  asyncTest "an explicit timeout parameter overrides pushRequestTimeout":
    privateAccess(WakuLightPushClient)
    client.pushRequestTimeout = FUTURE_TIMEOUT_LONG
    let publish = client.publish(
      Opt.some(DefaultPubsubTopic),
      fakeWakuMessage(),
      serverSwitch.peerInfo.toRemotePeerInfo(),
      timeout = Opt.some(chronos.milliseconds(500)),
    )
    check await publish.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not publish.completed():
      return
    let res = publish.read()
    check res.isErr()
    if res.isErr():
      check:
        res.error.code == LightPushErrorCode.SERVICE_NOT_AVAILABLE
        res.error.localErrorCode == PublishLocalErrorCode.ResponseReadFailed
    check await wasReset.withTimeout(FUTURE_TIMEOUT)
    check wasReset.completed() and wasReset.read()

  asyncTest "an explicit timeout parameter bounds a stalled dial and reports DialFailure":
    privateAccess(WakuLightPushClient)
    let beforeDialErrs = lightpushErrorCount(dialFailure)
    let fake = newFakeTcpServer(closeAtOnce = false)
    defer:
      await fake.stop()
    let stalledPeer = RemotePeerInfo.init(
      PeerId.init(generateSecp256k1Key()).tryGet(),
      @[MultiAddress.init("/ip4/127.0.0.1/tcp/" & $fake.port()).tryGet()],
    )
    client.pushRequestTimeout = FUTURE_TIMEOUT_LONG
    let publish = client.publish(
      Opt.some(DefaultPubsubTopic),
      fakeWakuMessage(),
      stalledPeer,
      timeout = Opt.some(chronos.milliseconds(300)),
    )
    check await publish.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    if not publish.completed():
      return
    let res = publish.read()
    check:
      fake.accepted >= 1
      res.isErr()
      lightpushErrorCount(dialFailure) == beforeDialErrs + 1.0
    if res.isErr():
      check:
        res.error.code == LightPushErrorCode.SERVICE_NOT_AVAILABLE
        res.error.localErrorCode == PublishLocalErrorCode.DialFailure
        res.error.localErrorCode.notSent()
        res.error.desc.get("").startsWith("Lightpush dial timed out after: ")

  asyncTest "a non-positive explicit timeout fails before dialing":
    let beforeDialErrs = lightpushErrorCount(dialFailure)
    let fake = newFakeTcpServer(closeAtOnce = false)
    defer:
      await fake.stop()
    let stalledPeer = RemotePeerInfo.init(
      PeerId.init(generateSecp256k1Key()).tryGet(),
      @[MultiAddress.init("/ip4/127.0.0.1/tcp/" & $fake.port()).tryGet()],
    )
    for limit in [ZeroDuration, chronos.milliseconds(-1)]:
      let res = await client.publish(
        Opt.some(DefaultPubsubTopic),
        fakeWakuMessage(),
        stalledPeer,
        timeout = Opt.some(limit),
      )
      check:
        fake.accepted == 0
        res.isErr()
        lightpushErrorCount(dialFailure) == beforeDialErrs
      if res.isErr():
        check:
          res.error.code == LightPushErrorCode.SERVICE_NOT_AVAILABLE
          res.error.localErrorCode == PublishLocalErrorCode.DialFailure
          res.error.localErrorCode.notSent()
          res.error.desc.get("") == "Lightpush timed out before dial"

  asyncTest "a non-positive timeout on an existing connection fails before writing":
    let beforeWriteErrs = lightpushErrorCount(writeFailure)
    for limit in [ZeroDuration, chronos.milliseconds(-1)]:
      let conn = StalledWriteConnectionRef(peerId: serverSwitch.peerInfo.peerId)
      conn.initStream()
      let res = await client.publish(
        Opt.some(DefaultPubsubTopic),
        fakeWakuMessage(),
        Connection(conn),
        Opt.some(limit),
      )
      check:
        not conn.writeStarted
        not conn.writeCancelled
        conn.wasResetLocally()
        res.isErr()
        lightpushErrorCount(writeFailure) == beforeWriteErrs
      if res.isErr():
        check:
          res.error.code == LightPushErrorCode.SERVICE_NOT_AVAILABLE
          res.error.localErrorCode == PublishLocalErrorCode.RequestWriteFailed
          res.error.desc.get("") == "Lightpush timed out before write"

  asyncTest "a reply without remote EOF does not hang stream teardown":
    let holdOpen = newAsyncEvent()
    proc noEofHandler(
        conn: Connection, proto: string
    ) {.async: (raises: [CancelledError]).} =
      try:
        let raw = await conn.readLp(int(DefaultMaxWakuMessageSize) * 2)
        let req = LightpushRequest.decode(raw).valueOr:
          return
        let resp = LightPushResponse(
          requestId: req.requestId,
          statusCode: LightPushSuccessCode.SUCCESS,
          relayPeerCount: Opt.some(1'u32),
        )
        await conn.writeLp(resp.encode())
        # Keep the stream open without sending FIN until test teardown.
        await holdOpen.wait()
      except LPStreamError:
        discard

    let noEofSwitch = newTestSwitch()
    noEofSwitch.mount(
      LPProtocol.new(codecs = @[WakuLightPushCodec], handler = noEofHandler)
    )
    await noEofSwitch.start()
    defer:
      holdOpen.fire()
      await noEofSwitch.stop()

    let conn = await clientSwitch.dial(
      noEofSwitch.peerInfo.peerId, noEofSwitch.peerInfo.addrs, WakuLightPushCodec
    )
    let publish = client.publish(Opt.some(DefaultPubsubTopic), fakeWakuMessage(), conn)
    check await publish.withTimeout(CloseWithEofTimeout + FUTURE_TIMEOUT_MEDIUM)
    if not publish.completed():
      return
    let res = publish.read()
    let wrapped = conn.getWrapped()
    check:
      res.isOk() and res.get() == 1'u32
      conn.wasResetLocally()
      conn.closed()
      not wrapped.isNil() and wrapped.wasResetLocally() and wrapped.closed()
