{.used.}

import std/[importutils, strutils]
import chronos, results, testutils/unittests, brokers/broker_context
import
  logos_delivery,
  logos_delivery/waku/[waku_core, waku_node, node/peer_manager],
  logos_delivery/waku/node/waku_node/lightpush,
  logos_delivery/waku/rln/[rln_plugin, rln_lez/rln_lez, types as rln_types],
  logos_delivery/messaging/delivery_service/send_service/mix_processor,
  ../testlib/[testasync, wakucore, wakunode, wakunodeconf]

privateAccess(MessagingClient) # tests set `sendTimeClock` for timestamp checks

const
  TestTopic = ContentTopic("/test/1/max-payload/proto")
  LongTopic = ContentTopic("/test/1/" & repeat('a', 120) & "/proto")

proc startBystander(): Future[WakuNode] {.async.} =
  ## A started peer with no service protocols so `send` passes `NotConnected`.
  var bystander: WakuNode
  lockNewGlobalBrokerContext:
    bystander = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    bystander.mountMetadata(TestClusterId, @[0'u16]).isOkOr:
      raiseAssert "Failed to mount metadata: " & error
    await bystander.start()
  return bystander

proc connectBystander(node: LogosDelivery, bystander: WakuNode) {.async.} =
  await node.waku.node.connectToNodes(@[bystander.peerInfo.toRemotePeerInfo()])
  checkUntilTimeout:
    node.waku.node.peerManager.switch.isConnected(bystander.peerInfo.peerId)

proc mountStubRln(node: LogosDelivery, proofBytes: Opt[int]): ref int =
  let draws = new int
  proc generate(
      message: WakuMessage
  ): Future[Result[seq[byte], rln_types.RlnError]] {.async.} =
    draws[].inc()
    return ok(newSeq[byte](proofBytes.get(0)))

  node.waku.node.rlnPlugin =
    Opt.some(RlnPlugin(name: "stub", generateProof: generate, proofSize: proofBytes))
  return draws

proc newNode(
    level: AnonymityLevel = AnonymityLevel.None,
    maxMessageSize = "",
    clusterId = TestClusterId,
    numShards = 1'u16,
    mode = LogosDeliveryMode.Core,
): Future[LogosDelivery] {.async.} =
  var nodeConf = defaultTestNodeConf(mode)
  nodeConf.kernel.quicSupport = false
  nodeConf.kernel.clusterId = Opt.some(clusterId)
  nodeConf.kernel.numShardsInNetwork = numShards
  nodeConf.kernel.shards = @[0'u16]
  if maxMessageSize.len > 0:
    nodeConf.kernel.maxMessageSize = maxMessageSize
  nodeConf.anonymityLevel = Opt.some(level)
  if level != AnonymityLevel.None:
    nodeConf.kernel.mix = Opt.some(true)
    nodeConf.kernel.mixAllowAllAddresses = true
  var node: LogosDelivery
  lockNewGlobalBrokerContext:
    node = (await LogosDelivery.new(nodeConf)).expect("LogosDelivery.new")
  return node

suite "Messaging API maxPayloadSize":
  asyncTest "works before start while running after stop and with zero clock":
    let noneNode = await newNode(AnonymityLevel.None)
    let reqNode = await newNode(AnonymityLevel.Required)
    let noneClient = noneNode.messagingClient
    let reqClient = reqNode.messagingClient

    let beforeNone = noneClient.maxPayloadSize(TestTopic)
    let beforeReq = reqClient.maxPayloadSize(TestTopic)
    check:
      beforeNone.isOk()
      beforeReq.isOk()
      beforeNone.value > beforeReq.value
      beforeReq.value > 0

    var noneStarted, reqStarted = false
    defer:
      if noneStarted:
        let stopRes = await noneNode.stop()
        check stopRes.isOk()
      if reqStarted:
        let stopRes = await reqNode.stop()
        check stopRes.isOk()
    (await noneNode.start()).expect("start none")
    noneStarted = true
    (await reqNode.start()).expect("start req")
    reqStarted = true
    let runningNone = noneClient.maxPayloadSize(TestTopic)
    let runningReq = reqClient.maxPayloadSize(TestTopic)
    (await noneNode.stop()).expect("stop none")
    noneStarted = false
    (await reqNode.stop()).expect("stop req")
    reqStarted = false
    let stoppedNone = noneClient.maxPayloadSize(TestTopic)
    let stoppedReq = reqClient.maxPayloadSize(TestTopic)
    check:
      runningNone == beforeNone
      runningReq == beforeReq
      stoppedNone == beforeNone
      stoppedReq == beforeReq

    # Edge mode and a pre-NTP zero clock give the same deterministic limits.
    let edgeNone = await newNode(AnonymityLevel.None, mode = LogosDeliveryMode.Edge)
    let edgeReq = await newNode(AnonymityLevel.Required, mode = LogosDeliveryMode.Edge)
    edgeNone.messagingClient.sendTimeClock = proc(): Timestamp {.gcsafe, raises: [].} =
      Timestamp(0)
    edgeReq.messagingClient.sendTimeClock = proc(): Timestamp {.gcsafe, raises: [].} =
      Timestamp(0)
    check:
      edgeNone.messagingClient.maxPayloadSize(TestTopic) == beforeNone
      edgeReq.messagingClient.maxPayloadSize(TestTopic) == beforeReq

  asyncTest "None and Preferred match send under wall clock and worst-case timestamp":
    let bystander = await startBystander()
    defer:
      await bystander.stop()

    let node = await newNode(AnonymityLevel.None)
    let prefNode = await newNode(AnonymityLevel.Preferred)
    (await node.start()).expect("start")
    defer:
      (await node.stop()).expect("stop")
    (await prefNode.start()).expect("start pref")
    defer:
      (await prefNode.stop()).expect("stop pref")
    await node.connectBystander(bystander)
    await prefNode.connectBystander(bystander)
    let client = node.messagingClient
    let prefClient = prefNode.messagingClient

    let maxNone = client.maxPayloadSize(TestTopic).expect("None limit")
    let maxPref = prefClient.maxPayloadSize(TestTopic).expect("Preferred")
    let maxDurable =
      client.maxPayloadSize(TestTopic, ephemeral = false).expect("durable")
    check:
      maxPref == maxNone
      # `ephemeral = true` takes 3 wire bytes (2-byte field-31 tag + 1-byte value).
      maxDurable == maxNone + 3

    # On a 9-byte wall clock, the budget leaves 1 wire byte of timestamp headroom.
    let okEphemeral = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](maxNone), ephemeral = true)
    )
    let okDurable = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](maxNone), ephemeral = false)
    )
    let tooLargeWall = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](maxNone + 2), ephemeral = true)
    )
    check:
      okEphemeral.isOk()
      okDurable.isOk()
      tooLargeWall.isErr()
      tooLargeWall.error.kind == SendErrorKind.TooLarge

    # Worst-case 10-byte timestamp: exact to the byte.
    client.sendTimeClock = proc(): Timestamp {.gcsafe, raises: [].} =
      high(Timestamp) - 10
    let okMaxTs = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](maxNone), ephemeral = true)
    )
    let overMaxTs = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](maxNone + 1), ephemeral = true)
    )
    let okDurableMaxTs = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](maxDurable), ephemeral = false)
    )
    let overDurableMaxTs = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](maxDurable + 1), ephemeral = false)
    )
    check:
      okMaxTs.isOk()
      overMaxTs.isErr()
      overMaxTs.error.kind == SendErrorKind.TooLarge
      okDurableMaxTs.isOk()
      overDurableMaxTs.isErr()
      overDurableMaxTs.error.kind == SendErrorKind.TooLarge

    prefClient.sendTimeClock = proc(): Timestamp {.gcsafe, raises: [].} =
      high(Timestamp) - 10
    let okPrefMaxTs = await prefClient.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](maxPref), ephemeral = true)
    )
    let overPrefMaxTs = await prefClient.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](maxPref + 1), ephemeral = true)
    )
    check:
      okPrefMaxTs.isOk()
      overPrefMaxTs.isErr()
      overPrefMaxTs.error.kind == SendErrorKind.TooLarge

  asyncTest "Required matches mix send and RLN proof reduces both limits":
    let bystander = await startBystander()
    defer:
      await bystander.stop()

    let noneNode = await newNode(AnonymityLevel.None)
    let node = await newNode(AnonymityLevel.Required)
    let noneClient = noneNode.messagingClient
    let client = node.messagingClient
    let plainNoRln = noneClient.maxPayloadSize(TestTopic).expect("ok")
    let mixNoRln = client.maxPayloadSize(TestTopic).expect("ok")
    let mixDurableNoRln =
      client.maxPayloadSize(TestTopic, ephemeral = false).expect("durable mix")
    check:
      mixNoRln > 2000
      mixNoRln < 4000
      mixDurableNoRln >= mixNoRln + 2 # 3 bytes unless crossing a varint boundary

    # A validate-only RLN plugin (no proof generator) adds no proof overhead.
    noneNode.waku.node.rlnPlugin = Opt.some(RlnPlugin(name: "validate-only"))
    node.waku.node.rlnPlugin = Opt.some(RlnPlugin(name: "validate-only"))
    check:
      noneClient.maxPayloadSize(TestTopic).expect("ok") == plainNoRln
      client.maxPayloadSize(TestTopic).expect("ok") == mixNoRln

    # Real RlnLez declares a 289 B proof (2-byte tag + 2-byte len + 289 B = 293 B).
    noneNode.waku.node.rlnPlugin = Opt.some(RlnLez.init().toRlnPlugin())
    node.waku.node.rlnPlugin = Opt.some(RlnLez.init().toRlnPlugin())
    check:
      plainNoRln - noneClient.maxPayloadSize(TestTopic).expect("ok") == 293
      mixNoRln - client.maxPayloadSize(TestTopic).expect("ok") == 293

    # Clear RLN to test plain mix send bounds, then mount a counting stub RLN.
    node.waku.node.rlnPlugin = Opt.none(RlnPlugin)
    (await node.start()).expect("start")
    defer:
      (await node.stop()).expect("stop")
    await node.connectBystander(bystander)

    client.sendTimeClock = proc(): Timestamp {.gcsafe, raises: [].} =
      high(Timestamp) - 10
    let overMix = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](mixNoRln + 1), ephemeral = true)
    )
    let okMix = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](mixNoRln), ephemeral = true)
    )
    let okMixDurable = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](mixDurableNoRln), ephemeral = false)
    )
    let overMixDurable = await client.send(
      MessageEnvelope.init(
        TestTopic, newSeq[byte](mixDurableNoRln + 1), ephemeral = false
      )
    )
    check:
      overMix.isErr()
      overMix.error.kind == SendErrorKind.TooLarge
      MixTooLargeReason in overMix.error.desc
      okMix.isOk()
      okMixDurable.isOk()
      overMixDurable.isErr()
      overMixDurable.error.kind == SendErrorKind.TooLarge
      MixTooLargeReason in overMixDurable.error.desc

    let draws = mountStubRln(node, Opt.some(289))
    let mixWithRln = client.maxPayloadSize(TestTopic).expect("rln mix")
    let overRln = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](mixWithRln + 1), ephemeral = true)
    )
    check:
      mixNoRln - mixWithRln == 293
      overRln.isErr()
      overRln.error.kind == SendErrorKind.TooLarge
      MixTooLargeReason in overRln.error.desc
      draws[] == 0 # refused before drawing an RLN proof
    let okRln = await client.send(
      MessageEnvelope.init(TestTopic, newSeq[byte](mixWithRln), ephemeral = true)
    )
    check okRln.isOk()

    # An RLN backend with no declared proof size fails cleanly.
    discard mountStubRln(node, Opt.none(int))
    let unknownProofErr = client.maxPayloadSize(TestTopic).errorOr("")
    check:
      "Permanent: " in unknownProofErr
      "proof size" in unknownProofErr

  asyncTest "accounts for maxMessageSize cap topic length shard length and metaLen":
    # Small maxMessageSize caps Required below the mix packet capacity.
    let smallNoneNode = await newNode(AnonymityLevel.None, maxMessageSize = "1KiB")
    let smallReqNode = await newNode(AnonymityLevel.Required, maxMessageSize = "1KiB")
    let smallNone =
      smallNoneNode.messagingClient.maxPayloadSize(TestTopic).expect("None")
    let smallReq =
      smallReqNode.messagingClient.maxPayloadSize(TestTopic).expect("Required")
    check:
      smallReq == smallNone
      smallReq < 1024

    let shortNode = await newNode(clusterId = 3'u16, numShards = 1'u16)
    let shortMixNode =
      await newNode(AnonymityLevel.Required, clusterId = 3'u16, numShards = 1'u16)
    let longMixNode =
      await newNode(AnonymityLevel.Required, clusterId = 160'u16, numShards = 1'u16)
    let shortClient = shortNode.messagingClient
    let shortTopicPlain = shortClient.maxPayloadSize(TestTopic).expect("ok")
    let longTopicPlain = shortClient.maxPayloadSize(LongTopic).expect("ok")
    let shortShardMix =
      shortMixNode.messagingClient.maxPayloadSize(TestTopic).expect("ok")
    let longShardMix =
      longMixNode.messagingClient.maxPayloadSize(TestTopic).expect("ok")

    # `LongTopic` is 134 bytes (2-byte varint vs 1-byte); `/rs/160/0` adds 2 bytes.
    check:
      shortTopicPlain - longTopicPlain == LongTopic.len - TestTopic.len + 1
      shortShardMix - longShardMix == 2

    # Explicit `metaLen` matches `send` with a `meta` of that length.
    let bystander = await startBystander()
    defer:
      await bystander.stop()
    (await shortNode.start()).expect("start")
    defer:
      (await shortNode.stop()).expect("stop")
    await shortNode.connectBystander(bystander)
    shortClient.sendTimeClock = proc(): Timestamp {.gcsafe, raises: [].} =
      high(Timestamp) - 10
    const metaBytes = MaxMetaAttrLength
    let maxWithMeta =
      shortClient.maxPayloadSize(TestTopic, metaLen = metaBytes).expect("meta limit")
    let metaOk = await shortClient.send(
      MessageEnvelope.init(
        TestTopic,
        newSeq[byte](maxWithMeta),
        ephemeral = true,
        meta = newSeq[byte](metaBytes),
      )
    )
    let metaOver = await shortClient.send(
      MessageEnvelope.init(
        TestTopic,
        newSeq[byte](maxWithMeta + 1),
        ephemeral = true,
        meta = newSeq[byte](metaBytes),
      )
    )
    check:
      shortTopicPlain - maxWithMeta == metaBytes + 2 # 1-byte tag + 1-byte len + bytes
      metaOk.isOk()
      metaOver.isErr()
      metaOver.error.kind == SendErrorKind.TooLarge

  test "varint boundaries match protobuf and mix lightpush encoding":
    let baseMsg = WakuMessage(
      contentTopic: TestTopic, timestamp: getNowInNanosecondTime(), ephemeral: true
    )
    let baseLen = baseMsg.encode().len

    # Probe limits around payload lengths 0, 1, 127/128, and 16383/16384.
    var probeLimits: seq[int]
    for targetPayload in [0, 1, 126, 127, 128, 129, 16382, 16383, 16384, 16385]:
      var probe = baseMsg
      probe.payload = newSeq[byte](targetPayload)
      let exact = probe.encode().len
      for delta in [-1, 0, 1]:
        if exact + delta >= baseLen:
          probeLimits.add(exact + delta)

    for limit in probeLimits:
      let best = maxWakuMessagePayloadSize(baseMsg, limit).expect("best")
      var fits = baseMsg
      fits.payload = newSeq[byte](best)
      var over = baseMsg
      over.payload = newSeq[byte](best + 1)
      check:
        fits.encode().len <= limit
        over.encode().len > limit

    let pubsubTopic = PubsubTopic("/waku/2/rs/3/0")
    for proofLen in [0, 289]:
      let msg = WakuMessage(
        contentTopic: TestTopic,
        timestamp: getNowInNanosecondTime(),
        ephemeral: true,
        proof: newSeq[byte](proofLen),
      )
      let best = mixLightpushMaxPayloadSize(pubsubTopic, msg).expect("mix best")
      var fits = msg
      fits.payload = newSeq[byte](best)
      var over = msg
      over.payload = newSeq[byte](best + 1)
      let (fitsSize, mixLimit) = mixLightpushSize(pubsubTopic, fits)
      check:
        fitsSize <= mixLimit
        mixLightpushSize(pubsubTopic, over).size > mixLimit

    # Sweep Mix overhead across payload 127/128 and down to 0/1 and overflow.
    let probeEmpty = WakuMessage(
      contentTopic: ContentTopic("/t/1/x/p"),
      timestamp: getNowInNanosecondTime(),
      ephemeral: true,
    )
    let (probeEmptySize, probeMixLimit) = mixLightpushSize(pubsubTopic, probeEmpty)
    let nearZero = probeMixLimit - probeEmptySize + 1
    var offsets: seq[int]
    for d in (nearZero - 136) .. (nearZero - 128):
      offsets.add(d)
    for d in (nearZero - 8) .. (nearZero + 2):
      offsets.add(d)
    var sawPayload1, sawPayload127, sawPayload128, sawZeroPayload, sawOverflow = false
    for extraTopic in offsets:
      let msg = WakuMessage(
        contentTopic: ContentTopic("/t/1/" & repeat('x', extraTopic) & "/p"),
        timestamp: getNowInNanosecondTime(),
        ephemeral: true,
      )
      let res = mixLightpushMaxPayloadSize(pubsubTopic, msg)
      let (emptySize, mixLimit) = mixLightpushSize(pubsubTopic, msg)
      if emptySize > mixLimit:
        check res.isErr()
        sawOverflow = true
      else:
        check res.isOk()
        if res.isErr():
          continue
        let best = res.value
        if best == 1:
          sawPayload1 = true
        elif best == 127:
          sawPayload127 = true
        elif best == 128:
          sawPayload128 = true
        elif best == 0:
          sawZeroPayload = true
        var fits = msg
        fits.payload = newSeq[byte](best)
        var over = msg
        over.payload = newSeq[byte](best + 1)
        check:
          mixLightpushSize(pubsubTopic, fits).size <= mixLimit
          mixLightpushSize(pubsubTopic, over).size > mixLimit
    check:
      sawPayload1
      sawPayload127
      sawPayload128
      sawZeroPayload
      sawOverflow

    # Empty WakuMessage (`baseMsgLen == 0`) hits the `ok(0)` / overflow boundary.
    let emptyMsg = WakuMessage()
    let (baseEmptySize, emptyLimit) = mixLightpushSize(PubsubTopic("/x"), emptyMsg)
    let emptyNearZero = emptyLimit - baseEmptySize + 2
    var sawEmptyZero, sawEmptyOverflow = false
    for topicLen in (emptyNearZero - 6) .. (emptyNearZero + 2):
      let topic = PubsubTopic("/" & repeat('x', topicLen - 1))
      let res = mixLightpushMaxPayloadSize(topic, emptyMsg)
      let (size, limit) = mixLightpushSize(topic, emptyMsg)
      if size > limit:
        check res.isErr()
        sawEmptyOverflow = true
      else:
        check res.isOk()
        if res.isOk() and res.value == 0:
          sawEmptyZero = true
    check:
      sawEmptyZero
      sawEmptyOverflow

  asyncTest "refuses invalid inputs unconfigured sharding and oversized overhead":
    var nilClient: MessagingClient = nil
    check nilClient.maxPayloadSize(TestTopic).isErr()

    let node = await newNode(AnonymityLevel.None)
    let reqNode = await newNode(AnonymityLevel.Required)
    let client = node.messagingClient
    check:
      client.maxPayloadSize(ContentTopic("")).errorOr("") ==
        "MissingRequiredField: content_topic"
      client.maxPayloadSize(ContentTopic("not-a-topic")).isErr()
      client.maxPayloadSize(ContentTopic("/app/1/\xFF/proto")).errorOr("") ==
        "DecodeFailure: content_topic is not valid UTF-8"
      client.maxPayloadSize(TestTopic, metaLen = -1).isErr()
      client.maxPayloadSize(TestTopic, metaLen = MaxMetaAttrLength + 1).errorOr("") ==
        "InvalidLengthField: meta"
      client.maxPayloadSize(TestTopic, metaLen = high(int)).errorOr("") ==
        "InvalidLengthField: meta"
      reqNode.messagingClient
        .maxPayloadSize(ContentTopic("/test/1/" & repeat('z', 4096) & "/proto"))
        .isErr()

    let tinyNoneNode = await newNode(AnonymityLevel.None, maxMessageSize = "10B")
    let tinyReqNode = await newNode(AnonymityLevel.Required, maxMessageSize = "10B")
    check:
      tinyNoneNode.messagingClient.maxPayloadSize(TestTopic).isErr()
      tinyReqNode.messagingClient.maxPayloadSize(TestTopic).isErr()

    # Zero maxMessageSize fails for plain/Preferred, while Required keeps Mix limit.
    let zeroNoneNode = await newNode(AnonymityLevel.None)
    let zeroPrefNode = await newNode(AnonymityLevel.Preferred)
    let zeroReqNode = await newNode(AnonymityLevel.Required)
    zeroNoneNode.waku.conf.networkConf.maxMessageSizeBytes = 0'u64
    zeroPrefNode.waku.conf.networkConf.maxMessageSizeBytes = 0'u64
    zeroReqNode.waku.conf.networkConf.maxMessageSizeBytes = 0'u64
    check:
      zeroNoneNode.messagingClient.maxPayloadSize(TestTopic).isErr()
      zeroPrefNode.messagingClient.maxPayloadSize(TestTopic).isErr()
      zeroReqNode.messagingClient.maxPayloadSize(TestTopic).isOk()

    # maxMessageSize above int.high fails instead of overflowing int conversion.
    zeroNoneNode.waku.conf.networkConf.maxMessageSizeBytes = uint64(int.high) + 1'u64
    check zeroNoneNode.messagingClient.maxPayloadSize(TestTopic).isErr()

    # Static sharding (no autosharding) cannot map a content topic to a shard.
    var staticConf = defaultTestNodeConf()
    staticConf.kernel.quicSupport = false
    staticConf.kernel.numShardsInNetwork = 0'u16
    var staticNode: LogosDelivery
    lockNewGlobalBrokerContext:
      staticNode = (await LogosDelivery.new(staticConf)).expect("LogosDelivery.new")
    check staticNode.messagingClient.maxPayloadSize(TestTopic).isErr()
