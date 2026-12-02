{.used.}

import
  results,
  std/strutils,
  testutils/unittests,
  chronos,
  std/strformat,
  libp2p/crypto/crypto,
  libp2p/protocols/pubsub/pubsub

import
  logos_delivery/api/events/kernel_events,
  logos_delivery/waku/[
    waku_core,
    waku_core/topics/sharding,
    waku_relay,
    node/peer_manager,
    waku_node,
    waku_lightpush,
    waku_filter_v2/client,
    rln,
    rln/rln_plugin,
  ],
  ../testlib/[wakucore, wakunode, testasync],
  ../resources/payloads,
  ../waku_rln_relay/[rln/waku_rln_relay_utils, utils_onchain]

const PublishedToOnePeer = 1

suite "Waku Lightpush - End To End":
  var
    handlerFuture {.threadvar.}: Future[(PubsubTopic, WakuMessage)]
    handler {.threadvar.}: PushRequestHandler

    server {.threadvar.}: WakuNode
    client {.threadvar.}: WakuNode

    serverRemotePeerInfo {.threadvar.}: RemotePeerInfo
    pubsubTopic {.threadvar.}: PubsubTopic
    contentTopic {.threadvar.}: ContentTopic
    message {.threadvar.}: WakuMessage

  asyncSetup:
    let
      serverKey = generateSecp256k1Key()
      clientKey = generateSecp256k1Key()

    server = newTestWakuNode(serverKey)
    client = newTestWakuNode(clientKey)

    await allFutures(server.start(), client.start())
    await server.start()

    (await server.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    check (await server.mountLightpush()).isOk() # without rln-relay
    client.mountLightpushClient()

    serverRemotePeerInfo = server.peerInfo.toRemotePeerInfo()
    pubsubTopic = DefaultPubsubTopic
    contentTopic = DefaultContentTopic
    message = fakeWakuMessage()

  asyncTeardown:
    await server.stop()

  suite "Assessment of Message Relaying Mechanisms":
    asyncTest "Via 11/WAKU2-RELAY from Relay/Full Node":
      # Given a light lightpush client
      let lightpushClient = newTestWakuNode(generateSecp256k1Key())
      lightpushClient.mountLightpushClient()

      # When the client publishes a message
      let publishResponse = await lightpushClient.lightpushPublish(
        Opt.some(pubsubTopic), message, Opt.some(serverRemotePeerInfo)
      )

      if not publishResponse.isOk():
        echo "Publish failed: ", publishResponse.error.code

      # Then the message is not relayed but not due to RLN
      assert publishResponse.isErr(), "We expect an error response"

      assert (publishResponse.error.code == LightPushErrorCode.NO_PEERS_TO_RELAY),
        "incorrect error response"

  suite "Waku LightPush Validation Tests":
    asyncTest "Validate message size exceeds limit":
      # Over the relay limit but within the lightpush read cap, so relay rejects it
      let msgOverLimit = fakeWakuMessage(
        contentTopic = contentTopic,
        payload = getByteSequence(DefaultMaxWakuMessageSize + 1),
      )

      # When the client publishes an over-limit message
      let publishResponse = await client.lightpushPublish(
        Opt.some(pubsubTopic), msgOverLimit, Opt.some(serverRemotePeerInfo)
      )

      check:
        publishResponse.isErr()
        publishResponse.error.code == LightPushErrorCode.PAYLOAD_TOO_LARGE
        publishResponse.error.desc ==
          Opt.some(
            fmt"Message size exceeded maximum of: {DefaultMaxWakuMessageSize} bytes"
          )

suite "RLN Proofs as a Lightpush Service":
  var
    server {.threadvar.}: WakuNode
    serverRln {.threadvar.}: RlnEvm
    client {.threadvar.}: WakuNode
    manager {.threadvar.}: RlnEvmGroupManager
    wakuRlnConfig {.threadvar.}: WakuRlnConfig

    serverRemotePeerInfo {.threadvar.}: RemotePeerInfo
    pubsubTopic {.threadvar.}: PubsubTopic
    contentTopic {.threadvar.}: ContentTopic
    message {.threadvar.}: WakuMessage

  asyncSetup:
    let
      serverKey = generateSecp256k1Key()
      clientKey = generateSecp256k1Key()

    server = newTestWakuNode(serverKey)
    client = newTestWakuNode(clientKey)

    await runSharedAnvil()
    manager = await setupRlnEvm(deployContracts = false)

    # mount rln-relay
    # match prod epoch window to reduce test flake
    wakuRlnConfig = getWakuRlnConfig(
      manager = manager,
      userMessageLimit = 20,
      index = MembershipIndex(1),
      epochSizeSec = 600,
    )

    await allFutures(server.start(), client.start())
    await server.start()

    (await server.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    serverRln = await server.mountOnchainRln(wakuRlnConfig)
    check (await server.mountLightPush()).isOk()
    client.mountLightPushClient()

    let manager1 = cast[RlnEvmGroupManager](serverRln.groupManager)
    let idCredentials1 = generateCredentials()

    (await manager1.register(idCredentials1, UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error

    let rootUpdated1 = await manager1.updateRoots()
    info "Updated root for node1", rootUpdated1

    if rootUpdated1:
      let proofResult = await manager1.fetchMerkleProofElements()
      if proofResult.isErr():
        error "Failed to fetch Merkle proof", error = proofResult.error
      manager1.merkleProofCache = proofResult.get()

    serverRemotePeerInfo = server.peerInfo.toRemotePeerInfo()
    pubsubTopic = DefaultPubsubTopic
    contentTopic = DefaultContentTopic
    message = fakeWakuMessage()

  asyncTeardown:
    await server.stop()

  suite "Lightpush attaching RLN proofs":
    asyncTest "Message is published when RLN enabled":
      # Given a light lightpush client
      let lightpushClient = newTestWakuNode(generateSecp256k1Key())
      lightpushClient.mountLightPushClient()

      # Attach the RLN proof. In production the client mounts RLN and generates the
      # proof in lightpushPublish; here we generate it using the server's RLN plugin
      # since both ends share group state via the in-memory manager.
      let msgWithProof = (await attachProof(server.rlnPlugin, message)).get()

      # When the client publishes a message
      let publishResponse = await lightpushClient.lightpushPublish(
        Opt.some(pubsubTopic), msgWithProof, Opt.some(serverRemotePeerInfo)
      )

      if not publishResponse.isOk():
        echo "Publish failed: ", publishResponse.error()

      # Then the message is not relayed but not due to RLN
      assert publishResponse.isErr(), "We expect an error response"
      check publishResponse.error.code == LightPushErrorCode.NO_PEERS_TO_RELAY

    asyncTest "invalidate + regenerate refetches merkle path and rebuilds proof":
      # Exercises what a retry after a 420 (INVALID_MESSAGE) or 504
      # (OUT_OF_RLN_PROOF) rejection relies on: invalidateMerkleProofCache
      # empties the cached path so the next proof generation refetches it from
      # chain, and the backend's generateProof builds a new proof even for a
      # message that already carries one.
      let firstMsg = (await attachProof(server.rlnPlugin, message)).get()
      check firstMsg.proof.len > 0

      # Corrupt the cache to model a stale/invalid witness — the same state a
      # 420/504 rejection would leave us in.
      let manager = cast[RlnEvmGroupManager](serverRln.groupManager)
      let goodCache = manager.merkleProofCache
      manager.merkleProofCache = newSeq[byte](goodCache.len)
      check manager.merkleProofCache != goodCache

      # Retry path: invalidate the cache so the next proof-gen refetches from
      # chain, then regenerate the proof.
      manager.invalidateMerkleProofCache()
      var secondMsg = firstMsg
      secondMsg.proof = (await server.rlnPlugin.get().generateProof(firstMsg)).get()

      check:
        secondMsg.proof.len > 0
        # Regenerated, not passed through — Groth16 proofs carry random
        # blinding, so a fresh call produces different bytes.
        secondMsg.proof != firstMsg.proof
        # Cache was refetched from chain, overwriting the corruption.
        manager.merkleProofCache == goodCache

    # The tests below drive `server.lightpushPublish(...)` directly against the
    # server node. Because `server.wakuLightPush` is mounted (and no lightpush
    # client is), lightpushPublish takes the self-request path — it still runs
    # the full client-side flow (proof gen, RLN-rejection classification), but
    # the request lands in the local pushHandler instead of going over the
    # wire. Swapping in a stub pushHandler lets each test control exactly what
    # each attempt sees.

    asyncTest "RLN-related 420 surfaces as 504 and schedules a merkle proof refresh":
      var callCount = 0
      let stub: PushRequestHandler = proc(
          peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
      ): Future[WakuLightPushResult] {.async.} =
        inc callCount
        return lighpushErrorResult(
          LightPushErrorCode.INVALID_MESSAGE, RlnValidatorErrorMsg,
          PublishLocalErrorCode.RlnRejectedLocally,
        )
      server.wakuLightPush.pushHandler = stub

      let manager = cast[RlnEvmGroupManager](serverRln.groupManager)
      let goodCache = manager.merkleProofCache
      check goodCache.len > 0

      let response = await server.lightpushPublish(Opt.some(pubsubTopic), message)

      check:
        # The rejection is surfaced immediately — no internal republish — and
        # normalized to 504 so callers can key their retry on it.
        callCount == 1
        response.isErr()
        response.error.code == LightPushErrorCode.OUT_OF_RLN_PROOF
        response.error.desc.get("").contains(RlnProofRefreshScheduledMsg)
        response.error.localErrorCode == PublishLocalErrorCode.RlnRefreshScheduled

      # The refresh runs detached from the publish call: the cache was
      # dropped and a refetch is in flight. Once it settles the path is
      # fresh again.
      let inFlight = manager.proofPathRefreshInFlightFut
      if not inFlight.isNil():
        await inFlight.join()
      check manager.merkleProofCache == goodCache

    asyncTest "504 (OUT_OF_RLN_PROOF) from the service passes through without republish":
      var callCount = 0
      let stub: PushRequestHandler = proc(
          peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
      ): Future[WakuLightPushResult] {.async.} =
        inc callCount
        return lighpushErrorResult(
          LightPushErrorCode.OUT_OF_RLN_PROOF, "simulated out-of-proof",
          PublishLocalErrorCode.RlnProofAttachmentFailed,
        )
      server.wakuLightPush.pushHandler = stub

      let response = await server.lightpushPublish(Opt.some(pubsubTopic), message)

      check:
        callCount == 1
        response.isErr()
        response.error.code == LightPushErrorCode.OUT_OF_RLN_PROOF

    asyncTest "caller retry after 504 lands on the refreshed merkle path":
      var callCount = 0
      let stub: PushRequestHandler = proc(
          peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
      ): Future[WakuLightPushResult] {.async.} =
        inc callCount
        if callCount == 1:
          return lighpushErrorResult(
            LightPushErrorCode.INVALID_MESSAGE, RlnValidatorErrorMsg,
            PublishLocalErrorCode.RlnRejectedLocally,
          )
        return lightpushSuccessResult(1)
      server.wakuLightPush.pushHandler = stub

      let firstResponse = await server.lightpushPublish(Opt.some(pubsubTopic), message)

      check:
        firstResponse.isErr()
        firstResponse.error.code == LightPushErrorCode.OUT_OF_RLN_PROOF

      # Model the caller-level retry (send service next round, REST handler):
      # a second publish regenerates the proof against the refreshed cache.
      let secondResponse = await server.lightpushPublish(Opt.some(pubsubTopic), message)

      check:
        callCount == 2
        secondResponse.isOk()
        secondResponse.get() == 1

    asyncTest "420 without the RLN error text passes through unchanged":
      var callCount = 0
      let stub: PushRequestHandler = proc(
          peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
      ): Future[WakuLightPushResult] {.async.} =
        inc callCount
        return lighpushErrorResult(
          LightPushErrorCode.INVALID_MESSAGE, "unrelated rejection",
          PublishLocalErrorCode.RelayValidationFailed,
        )
      server.wakuLightPush.pushHandler = stub

      let response = await server.lightpushPublish(Opt.some(pubsubTopic), message)

      check:
        callCount == 1
        response.isErr()
        response.error.code == LightPushErrorCode.INVALID_MESSAGE

    asyncTest "error codes outside 420/504 pass through unchanged":
      var callCount = 0
      let stub: PushRequestHandler = proc(
          peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
      ): Future[WakuLightPushResult] {.async.} =
        inc callCount
        return lighpushErrorResult(
          LightPushErrorCode.INTERNAL_SERVER_ERROR, "unrelated failure",
          PublishLocalErrorCode.MessageIdGenerationFailed,
        )
      server.wakuLightPush.pushHandler = stub

      let response = await server.lightpushPublish(Opt.some(pubsubTopic), message)

      check:
        callCount == 1
        response.isErr()
        response.error.code == LightPushErrorCode.INTERNAL_SERVER_ERROR

    asyncTest "a timestamp outside the validators' bound is INVALID_MESSAGE":
      ## Proof generation refuses it as Permanent before anything is
      ## published. The fault is in the request, so it is the client's
      ## INVALID_MESSAGE, not the node's OUT_OF_RLN_PROOF.
      var callCount = 0
      let stub: PushRequestHandler = proc(
          peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
      ): Future[WakuLightPushResult] {.async.} =
        inc callCount
        return lighpushErrorResult(
          LightPushErrorCode.INTERNAL_SERVER_ERROR, "must not be published",
          PublishLocalErrorCode.MessageIdGenerationFailed,
        )
      server.wakuLightPush.pushHandler = stub

      let anHourAgo = now() - 3_600_000_000_000 # nanoseconds
      let response = await server.lightpushPublish(
        Opt.some(pubsubTopic), fakeWakuMessage(ts = anHourAgo)
      )

      check:
        callCount == 0
        response.isErr()
        response.error.code == LightPushErrorCode.INVALID_MESSAGE
        response.error.localErrorCode == PublishLocalErrorCode.RlnProofAttachmentRejected

    asyncTest "rejection passes through unchanged when RLN is not mounted":
      # Detach the RLN backend so there is no refresh hook to call, even for an
      # RLN-tagged 420. Restore before teardown so server.stop() stops the
      # backend it was constructed with.
      let savedPlugin = server.rlnPlugin
      reset(server.rlnPlugin)

      var callCount = 0
      let stub: PushRequestHandler = proc(
          peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
      ): Future[WakuLightPushResult] {.async.} =
        inc callCount
        return lighpushErrorResult(
          LightPushErrorCode.INVALID_MESSAGE,
          RlnValidatorErrorMsg & ": simulated",
          PublishLocalErrorCode.RlnRejectedLocally,
        )
      server.wakuLightPush.pushHandler = stub

      let response = await server.lightpushPublish(Opt.some(pubsubTopic), message)

      server.rlnPlugin = savedPlugin

      check:
        callCount == 1
        response.isErr()
        response.error.code == LightPushErrorCode.INVALID_MESSAGE
        # The old reply round trip classified this as RlnRejectedByService.
        response.error.localErrorCode == PublishLocalErrorCode.RlnRejectedLocally

suite "Waku Lightpush message delivery":
  asyncTest "lightpush message flow succeed":
    ## Setup
    let
      lightNodeKey = generateSecp256k1Key()
      lightNode = newTestWakuNode(lightNodeKey)
      bridgeNodeKey = generateSecp256k1Key()
      bridgeNode = newTestWakuNode(bridgeNodeKey)
      destNodeKey = generateSecp256k1Key()
      destNode = newTestWakuNode(destNodeKey)

    await allFutures(destNode.start(), bridgeNode.start(), lightNode.start())

    (await destNode.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    (await bridgeNode.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    check (await bridgeNode.mountLightPush()).isOk()
    lightNode.mountLightPushClient()

    discard await lightNode.peerManager.dialPeer(
      bridgeNode.peerInfo.toRemotePeerInfo(), WakuLightPushCodec
    )
    await sleepAsync(100.milliseconds)
    await destNode.connectToNodes(@[bridgeNode.peerInfo.toRemotePeerInfo()])

    ## Given
    const CustomPubsubTopic = "/waku/2/rs/0/1"
    let message = fakeWakuMessage()

    var completionFutRelay = newFuture[bool]()
    proc relayHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      check:
        topic == CustomPubsubTopic
        msg == message
      completionFutRelay.complete(true)

    destNode.subscribe((kind: PubsubSub, topic: CustomPubsubTopic), relayHandler).isOkOr:
      assert false, "Failed to subscribe to relay"

    # Wait for subscription to take effect
    await sleepAsync(100.millis)

    ## When
    let res = await lightNode.lightpushPublish(Opt.some(CustomPubsubTopic), message)
    assert res.isOk(), $res.error
    assert res.get() == 1, "Expected to relay the message to 1 node"

    ## Then
    check await completionFutRelay.withTimeout(5.seconds)

    ## Cleanup
    await allFutures(lightNode.stop(), bridgeNode.stop(), destNode.stop())

  asyncTest "A lightpushed message is pushed to a filter subscriber of the service node":
    ## Setup
    let
      lightNode = newTestWakuNode(generateSecp256k1Key())
      serviceNode = newTestWakuNode(generateSecp256k1Key())
      filterNode = newTestWakuNode(generateSecp256k1Key())

    await allFutures(lightNode.start(), serviceNode.start(), filterNode.start())

    (await serviceNode.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    check (await serviceNode.mountLightPush()).isOk()
    await serviceNode.mountFilter()
    lightNode.mountLightPushClient()
    await filterNode.mountFilterClient()

    const CustomPubsubTopic = "/waku/2/rs/0/1"
    let
      message = fakeWakuMessage(contentTopic = DefaultContentTopic)
      serviceRemotePeerInfo = serviceNode.peerInfo.toRemotePeerInfo()

    proc noopHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      discard

    serviceNode.subscribe((kind: PubsubSub, topic: CustomPubsubTopic), noopHandler).isOkOr:
      assert false, "Failed to subscribe to relay"

    var pushHandlerFuture = newFuture[(string, WakuMessage)]()
    filterNode.wakuFilterClient.registerPushHandler(
      proc(
          pubsubTopic: PubsubTopic, msg: WakuMessage
      ): Future[void] {.async, closure, gcsafe.} =
        pushHandlerFuture.complete((pubsubTopic, msg))
    )

    discard
      await lightNode.peerManager.dialPeer(serviceRemotePeerInfo, WakuLightPushCodec)
    let subscribeResponse = await filterNode.filterSubscribe(
      Opt.some(CustomPubsubTopic), @[DefaultContentTopic], serviceRemotePeerInfo
    )
    check subscribeResponse.isOk()

    ## When the light node lightpushes a message through the service node, which
    ## has no relay peer
    discard await lightNode.lightpushPublish(Opt.some(CustomPubsubTopic), message)

    ## Then the filter subscriber of the service node gets it
    require await pushHandlerFuture.withTimeout(5.seconds)
    let (pushedPubsubTopic, pushedMsg) = pushHandlerFuture.read()
    check:
      pushedPubsubTopic == CustomPubsubTopic
      pushedMsg == message

    ## Cleanup
    await allFutures(lightNode.stop(), serviceNode.stop(), filterNode.stop())

  asyncTest "A message lightpushed through the service node is announced to its app":
    ## Setup
    let
      lightNode = newTestWakuNode(generateSecp256k1Key())
      serviceNode = newTestWakuNode(generateSecp256k1Key())
      destNode = newTestWakuNode(generateSecp256k1Key())

    await allFutures(destNode.start(), serviceNode.start(), lightNode.start())
    defer:
      await allFutures(lightNode.stop(), serviceNode.stop(), destNode.stop())

    (await destNode.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    (await serviceNode.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    check (await serviceNode.mountLightPush()).isOk()
    lightNode.mountLightPushClient()

    discard await lightNode.peerManager.dialPeer(
      serviceNode.peerInfo.toRemotePeerInfo(), WakuLightPushCodec
    )
    await sleepAsync(100.milliseconds)
    await destNode.connectToNodes(@[serviceNode.peerInfo.toRemotePeerInfo()])

    const CustomPubsubTopic = "/waku/2/rs/0/1"
    let message = fakeWakuMessage()

    proc noopHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      discard

    # The nodes of a test share one broker context. `destNode` subscribes on
    # relay only, so that its app does not emit the event that this test awaits.
    let relayOnlyHandler: WakuRelayHandler = proc(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async.} =
      discard
    destNode.wakuRelay.subscribe(CustomPubsubTopic, relayOnlyHandler)
    serviceNode.subscribe((kind: PubsubSub, topic: CustomPubsubTopic), noopHandler).isOkOr:
      assert false, "Failed to subscribe to relay"
    await sleepAsync(100.millis)

    let seenFut = newFuture[WakuMessage]()
    let listener = MessageSeenEvent.listen(
      serviceNode.brokerCtx,
      proc(event: MessageSeenEvent) {.async: (raises: []).} =
        if not seenFut.finished():
          seenFut.complete(event.message)
      ,
    )
    require listener.isOk()
    defer:
      await MessageSeenEvent.dropListener(serviceNode.brokerCtx, listener.get())

    ## When the light node lightpushes a message through the service node
    let res = await lightNode.lightpushPublish(Opt.some(CustomPubsubTopic), message)
    assert res.isOk(), $res.error

    ## Then the app of the service node is told that the message was seen, as
    ## the message did not come from the app of the service node itself
    require await seenFut.withTimeout(5.seconds)
    check seenFut.read() == message

  asyncTest "A lightpushed message reaches the relay subscribers of the service node":
    ## The service node publishes it, so gossipsub never brings it back. The
    ## message is the client's, so the service node's own subscribers get it.
    ## Setup
    let
      lightNode = newTestWakuNode(generateSecp256k1Key())
      serviceNode = newTestWakuNode(generateSecp256k1Key())

    await allFutures(lightNode.start(), serviceNode.start())

    (await serviceNode.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    check (await serviceNode.mountLightPush()).isOk()
    lightNode.mountLightPushClient()

    const CustomPubsubTopic = "/waku/2/rs/0/1"
    let
      message = fakeWakuMessage(contentTopic = DefaultContentTopic)
      serviceRemotePeerInfo = serviceNode.peerInfo.toRemotePeerInfo()

    var received: seq[(PubsubTopic, WakuMessage)]
    proc relayHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      received.add((topic, msg))

    serviceNode.subscribe((kind: PubsubSub, topic: CustomPubsubTopic), relayHandler).isOkOr:
      assert false, "Failed to subscribe to relay"

    discard
      await lightNode.peerManager.dialPeer(serviceRemotePeerInfo, WakuLightPushCodec)

    ## When the light node lightpushes a message through the service node, which
    ## has no relay peer
    discard await lightNode.lightpushPublish(Opt.some(CustomPubsubTopic), message)

    ## Then the relay subscriber of the service node gets it, once
    check received == @[(CustomPubsubTopic, message)]

    ## Cleanup
    await allFutures(lightNode.stop(), serviceNode.stop())

  asyncTest "A node's own lightpush does not reach its relay subscribers":
    ## The message is the node's own, as with a relay publish.
    ## Setup
    let serviceNode = newTestWakuNode(generateSecp256k1Key())
    await serviceNode.start()

    (await serviceNode.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    check (await serviceNode.mountLightPush()).isOk()

    const CustomPubsubTopic = "/waku/2/rs/0/1"
    let message = fakeWakuMessage(contentTopic = DefaultContentTopic)

    var received: seq[(PubsubTopic, WakuMessage)]
    proc relayHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      received.add((topic, msg))

    serviceNode.subscribe((kind: PubsubSub, topic: CustomPubsubTopic), relayHandler).isOkOr:
      assert false, "Failed to subscribe to relay"

    ## When the node lightpushes a message to itself
    discard await serviceNode.lightpushPublish(Opt.some(CustomPubsubTopic), message)

    ## Then its relay subscriber does not get it
    check received.len == 0

    ## Cleanup
    await serviceNode.stop()

  asyncTest "Publishing without a pubsub topic delivers on the shard derived from the content topic":
    ## Setup
    let
      lightNode = newTestWakuNode(generateSecp256k1Key())
      bridgeNode = newTestWakuNode(generateSecp256k1Key())
      destNode = newTestWakuNode(generateSecp256k1Key())

    await allFutures(destNode.start(), bridgeNode.start(), lightNode.start())
    defer:
      await allFutures(lightNode.stop(), bridgeNode.stop(), destNode.stop())

    (await destNode.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    (await bridgeNode.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    check (await bridgeNode.mountLightPush()).isOk()
    lightNode.mountLightPushClient()
    lightNode.mountAutoSharding(DefaultClusterId, 8).isOkOr:
      assert false, "Failed to mount autosharding: " & $error

    await destNode.connectToNodes(@[bridgeNode.peerInfo.toRemotePeerInfo()])

    ## Given
    let derivedShard = lightNode.wakuAutoSharding
      .get()
      .getShard(DefaultContentTopic).valueOr:
        raiseAssert "Failed to derive the shard: " & error
    let message = fakeWakuMessage(contentTopic = DefaultContentTopic)
    var completionFutRelay = newFuture[bool]()
    proc relayHandler(
        topic: PubsubTopic, msg: WakuMessage
    ): Future[void] {.async, gcsafe.} =
      check:
        topic == $derivedShard
        msg == message
      completionFutRelay.complete(true)

    destNode.subscribe((kind: PubsubSub, topic: $derivedShard), relayHandler).isOkOr:
      assert false, "Failed to subscribe to relay"

    checkUntilTimeout:
      bridgeNode.hasGossipsubPeer($derivedShard, destNode.peerInfo.peerId)

    ## When
    let res = await lightNode.lightpushPublish(
      Opt.none(PubsubTopic), message, Opt.some(bridgeNode.peerInfo.toRemotePeerInfo())
    )

    ## Then
    check:
      res.isOk()
      await completionFutRelay.withTimeout(5.seconds)

  asyncTest "Publishing without a pubsub topic fails when autosharding is not mounted":
    ## Setup
    let lightNode = newTestWakuNode(generateSecp256k1Key())

    lightNode.mountLightPushClient()

    ## When
    let res = await lightNode.lightpushPublish(
      Opt.none(PubsubTopic),
      fakeWakuMessage(contentTopic = DefaultContentTopic),
      Opt.some(
        RemotePeerInfo.init("16Uiu2HAmFccGe5iezmyRDQZuLPRP7FqpqXLjnocmMRk18pmTZs2j")
      ),
    )

    ## Then
    check:
      res.isErr()
      res.error.code == LightPushErrorCode.INVALID_MESSAGE
      res.error.desc ==
        Opt.some("Pubsub topic must be specified when static sharding is enabled")
      res.error.localErrorCode == PublishLocalErrorCode.MissingPubsubTopic

  asyncTest "lightpushPublish gives each local failure its local error code":
    let peer =
      RemotePeerInfo.init("16Uiu2HAmFccGe5iezmyRDQZuLPRP7FqpqXLjnocmMRk18pmTZs2j")
    let noLightpush = newTestWakuNode(generateSecp256k1Key())
    let lightNode = newTestWakuNode(generateSecp256k1Key())
    lightNode.mountLightPushClient()
    let message = fakeWakuMessage(contentTopic = DefaultContentTopic)

    for (id, node, toPeer, mixify, localErrorCode) in [
      (
        "no lightpush",
        noLightpush,
        Opt.some(peer),
        false,
        PublishLocalErrorCode.LightpushUnavailable,
      ),
      ("no mix", lightNode, Opt.some(peer), true, PublishLocalErrorCode.MixUnavailable),
      (
        "no service peer",
        lightNode,
        Opt.none(RemotePeerInfo),
        false,
        PublishLocalErrorCode.NoServicePeer,
      ),
    ]:
      checkpoint id
      let res = await node.lightpushPublish(
        Opt.some(DefaultPubsubTopic), message, toPeer, mixify
      )
      check:
        res.isErr()
        res.error.localErrorCode == localErrorCode

suite "Waku Lightpush mounting behavior":
  asyncTest "fails to mount when relay is not mounted":
    ## Given a node without Relay mounted
    let
      key = generateSecp256k1Key()
      node = newTestWakuNode(key)

    # Do not mount Relay on purpose
    check node.wakuRelay.isNil()

    ## Then mounting Lightpush must fail
    let res = await node.mountLightPush()
    check:
      res.isErr()
      res.error == MountWithoutRelayError

suite "Waku Lightpush relay push handler":
  proc pushWithNoRelayPeer(
      rejection = Opt.none(string), kind = RelayValidatorKind.Other
  ): Future[WakuLightPushResult] {.async.} =
    ## The result of the push handler of a node with relay and no relay peer.
    ## With `rejection`, a validator of `kind` rejects each message with that
    ## text.
    proc reject(
        pubsubTopic: PubsubTopic, message: WakuMessage
    ): Future[pubsub.ValidationResult] {.async.} =
      return pubsub.ValidationResult.Reject

    let node = newTestWakuNode(generateSecp256k1Key())
    (await node.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    if rejection.isSome():
      node.wakuRelay.addValidator(reject, rejection.get(), kind)
    return
      await getRelayPushHandler(node.wakuRelay)(DefaultPubsubTopic, fakeWakuMessage())

  asyncTest "a validator rejection retains its local classification":
    # The validator's kind decides, not its text.
    for (rejection, kind, localErrorCode) in [
      (
        "another rejection", RelayValidatorKind.RateLimitProof,
        PublishLocalErrorCode.RlnRejectedLocally,
      ),
      (
        RlnValidatorErrorMsg, RelayValidatorKind.Other,
        PublishLocalErrorCode.RelayValidationFailed,
      ),
    ]:
      checkpoint rejection
      let res = await pushWithNoRelayPeer(Opt.some(rejection), kind)
      check:
        res.isErr()
        res.error.localErrorCode == localErrorCode

  test "Relay preserves the duplicate reason for the current attempt":
    let res = mapPubishingErrorToPushResult(PublishOutcome.DuplicateMessage, 0)
    check:
      res.isErr()
      res.error.code == LightPushErrorCode.INVALID_MESSAGE
      res.error.localErrorCode == PublishLocalErrorCode.DuplicateMessage
      res.error.localErrorCode.notSent()

  asyncTest "a push with no relay peer is NoRelayPeer":
    let res = await pushWithNoRelayPeer()
    check:
      res.isErr()
      res.error.code == LightPushErrorCode.NO_PEERS_TO_RELAY
      res.error.localErrorCode == PublishLocalErrorCode.NoRelayPeer
