{.used.}

import std/[json, sequtils, sets, strutils]
import chronos, results, stew/byteutils, testutils/unittests
import brokers/broker_context
import
  logos_delivery,
  logos_delivery/waku/
    [waku_core, waku_node, waku_archive/driver, api/publish, common/base64],
  library/json_event,
  library/logos_delivery_api/messaging_api,
  ./ffi_nimmain_stub,
  ../testlib/[wakucore, wakunode, wakunodeconf],
  ../waku_archive/archive_utils

suite "FFI messaging events anonymized JSON":
  test "message_sent and message_propagated flatten anonymized into JSON":
    const hash = "0x" & repeat('a', 64)

    for anonymized in [false, true]:
      let sent = parseJson(
        $newJsonEvent(
          "message_sent", MessageSentEvent(messageHash: hash, anonymized: anonymized)
        )
      )
      check:
        sent["eventType"].getStr() == "message_sent"
        sent["messageHash"].getStr() == hash
        sent["anonymized"].getBool() == anonymized

      let propagated = parseJson(
        $newJsonEvent(
          "message_propagated",
          MessagePropagatedEvent(messageHash: hash, anonymized: anonymized),
        )
      )
      check:
        propagated["eventType"].getStr() == "message_propagated"
        propagated["messageHash"].getStr() == hash
        propagated["anonymized"].getBool() == anonymized

suite "FFI messaging API logosdelivery_max_payload_size":
  const Topic = "/test/1/ffi-max-payload/proto"

  proc newFfiDelivery(level: AnonymityLevel): Future[LogosDelivery] {.async.} =
    var conf = defaultTestNodeConf()
    conf.kernel.quicSupport = false
    conf.anonymityLevel = Opt.some(level)
    conf.kernel.mix = Opt.some(level != AnonymityLevel.None)
    var delivery: LogosDelivery
    lockNewGlobalBrokerContext:
      delivery = (await LogosDelivery.new(conf)).expect("LogosDelivery.new")
    return delivery

  asyncTest "returns decimal limits before start and rejects invalid inputs":
    let noneDelivery = await newFfiDelivery(AnonymityLevel.None)
    let prefDelivery = await newFfiDelivery(AnonymityLevel.Preferred)
    let reqDelivery = await newFfiDelivery(AnonymityLevel.Required)

    let noneRes = await noneDelivery.logosdelivery_max_payload_size(Topic)
    let prefRes = await prefDelivery.logosdelivery_max_payload_size(Topic)
    let reqRes = await reqDelivery.logosdelivery_max_payload_size(Topic)
    check:
      noneRes.isOk()
      prefRes.isOk()
      reqRes.isOk()
      noneRes.value == prefRes.value
      noneRes.value ==
        $noneDelivery.messagingClient.maxPayloadSize(ContentTopic(Topic)).expect("None")
      reqRes.value ==
        $reqDelivery.messagingClient.maxPayloadSize(ContentTopic(Topic)).expect(
          "Required"
        )
      parseInt(noneRes.value) > parseInt(reqRes.value)

    for (badTopicStr, wantSubstr) in [
      ("", "MissingRequiredField: content_topic"),
      ("not-a-topic", "shard"),
      ("/app/1/\xFF/proto", "DecodeFailure: content_topic is not valid UTF-8"),
    ]:
      let badTopicErr =
        (await noneDelivery.logosdelivery_max_payload_size(badTopicStr)).errorOr("")
      check:
        badTopicErr.startsWith("MaxPayloadSize failed: ")
        wantSubstr in badTopicErr

    var noneStarted, reqStarted = false
    defer:
      if noneStarted:
        let stopRes = await noneDelivery.stop()
        check stopRes.isOk()
      if reqStarted:
        let stopRes = await reqDelivery.stop()
        check stopRes.isOk()
    (await noneDelivery.start()).expect("start none")
    noneStarted = true
    (await reqDelivery.start()).expect("start req")
    reqStarted = true
    let runningNone = await noneDelivery.logosdelivery_max_payload_size(Topic)
    let runningReq = await reqDelivery.logosdelivery_max_payload_size(Topic)
    (await noneDelivery.stop()).expect("stop none")
    noneStarted = false
    (await reqDelivery.stop()).expect("stop req")
    reqStarted = false
    let stoppedNone = await noneDelivery.logosdelivery_max_payload_size(Topic)
    let stoppedReq = await reqDelivery.logosdelivery_max_payload_size(Topic)
    check:
      runningNone == noneRes
      runningReq == reqRes
      stoppedNone == noneRes
      stoppedReq == reqRes

  asyncTest "refuses a kernel-only node":
    var kernelOnly: LogosDelivery
    lockNewGlobalBrokerContext:
      kernelOnly = (
        await LogosDelivery.new(
          LogosDeliveryConf.init(defaultTestWakuNodeConf()).expect("kernel conf")
        )
      ).expect("LogosDelivery.new")

    let kernelOnlyErr =
      (await kernelOnly.logosdelivery_max_payload_size(Topic)).errorOr("")
    check:
      "MaxPayloadSize failed: " in kernelOnlyErr
      "kernel-only" in kernelOnlyErr

type FfiStoreEnv = ref object
  storeNode: WakuNode
  driver: ArchiveDriver
  delivery: LogosDelivery
  pubsubTopic: PubsubTopic

proc setupFfiStoreEnv(topic: string): Future[FfiStoreEnv] {.async.} =
  var storeNode: WakuNode
  var driver: ArchiveDriver
  lockNewGlobalBrokerContext:
    storeNode = newTestWakuNode(generateSecp256k1Key(), quicEnabled = false)
    driver = newSqliteArchiveDriver()
    storeNode.mountArchive(driver).expect("mountArchive")
    storeNode.mountMetadata(TestClusterId, @[0'u16]).expect("mountMetadata")
    await storeNode.mountStore()
    await storeNode.start()

  let storePeer = storeNode.peerInfo.toRemotePeerInfo()
  var conf = defaultTestNodeConf()
  conf.kernel.quicSupport = false
  conf.kernel.storenode = $storePeer.addrs[0] & "/p2p/" & $storePeer.peerId

  var delivery: LogosDelivery
  lockNewGlobalBrokerContext:
    delivery = (await LogosDelivery.new(conf)).expect("LogosDelivery.new")
  let pubsubTopic =
    delivery.waku.resolvePubsubTopic(ContentTopic(topic)).expect("resolve shard")
  return FfiStoreEnv(
    storeNode: storeNode, driver: driver, delivery: delivery, pubsubTopic: pubsubTopic
  )

proc teardown(env: FfiStoreEnv) {.async.} =
  let closeDelivery = await env.delivery.close()
  check closeDelivery.isOk()
  await env.storeNode.stop()
  let closeDriver = await env.driver.close()
  check closeDriver.isOk()

proc putArchived(
    env: FfiStoreEnv, topic, payload: string, ts: Timestamp
): Future[WakuMessageHash] {.async.} =
  let msg = fakeWakuMessage(payload = payload.toBytes(), contentTopic = topic, ts = ts)
  let h = computeMessageHash(env.pubsubTopic, msg)
  let inserted = (await env.driver.put(h, env.pubsubTopic, msg)).expect("put msg")
  check inserted
  return h

proc newKernelOnlyDelivery(): Future[LogosDelivery] {.async.} =
  var kernelConf = defaultTestWakuNodeConf()
  kernelConf.quicSupport = false
  var kernelOnly: LogosDelivery
  lockNewGlobalBrokerContext:
    kernelOnly = (
      await LogosDelivery.new(LogosDeliveryConf.init(kernelConf).expect("kernel conf"))
    ).expect("LogosDelivery.new")
  return kernelOnly

suite "FFI messaging API logosdelivery_query_history":
  const
    HistoryTopic = "/test/1/ffi-history/proto"
    BaseTime = Timestamp(1_700_000_000_000_000_000'i64)
    OneHour = chronos.hours(1).nanos

  asyncTest "fetches history pages over FFI with typed args and rejects invalid inputs":
    let env = await setupFfiStoreEnv(HistoryTopic)
    defer:
      await env.teardown()

    let notStartedErr = (
      await env.delivery.logosdelivery_query_history(
        HistoryTopic, int64(BaseTime), int64(BaseTime + OneHour), "zz"
      )
    ).errorOr("")
    check "node is not started" in notStartedErr

    (await env.delivery.start()).expect("start")
    var hashes: seq[string]
    for i in 0 ..< 22:
      let h =
        await env.putArchived(HistoryTopic, "msg-" & $i, BaseTime + Timestamp(i * 10))
      hashes.add(h.to0xHex())

    let page1Json = parseJson(
      (
        await env.delivery.logosdelivery_query_history(
          HistoryTopic, int64(BaseTime), int64(BaseTime + OneHour), ""
        )
      ).expect("page1")
    )
    let page1Msgs = page1Json{"messages"}.getElems()
    check:
      page1Msgs.mapIt(it{"messageHash"}.getStr()) == hashes[0 ..< int(HistoryPageSize)]
      page1Json{"cursor"}.kind == JString
    if page1Msgs.len > 0:
      let firstMsg = page1Msgs[0]{"message"}
      check:
        firstMsg{"payload"}.getStr() == string(base64.encode("msg-0".toBytes()))
        firstMsg{"contentTopic"}.getStr() == HistoryTopic
        firstMsg{"timestamp"}.getBiggestInt() == int64(BaseTime)

    let page2Json = parseJson(
      (
        await env.delivery.logosdelivery_query_history(
          HistoryTopic,
          int64(BaseTime),
          int64(BaseTime + OneHour),
          page1Json{"cursor"}.getStr(),
        )
      ).expect("page2")
    )
    check:
      page2Json{"messages"}.getElems().mapIt(it{"messageHash"}.getStr()) ==
        hashes[int(HistoryPageSize) .. ^1]
      not page2Json.hasKey("cursor")

    let badCursorErr = (
      await env.delivery.logosdelivery_query_history(
        HistoryTopic, int64(BaseTime), int64(BaseTime + OneHour), "zz"
      )
    ).errorOr("")
    let badRangeErr = (
      await env.delivery.logosdelivery_query_history(
        HistoryTopic, int64(BaseTime), int64(BaseTime), ""
      )
    ).errorOr("")
    check:
      "invalid cursor" in badCursorErr
      "endTime must be after startTime" in badRangeErr

    (await env.delivery.stop()).expect("stop")
    let stoppedErr = (
      await env.delivery.logosdelivery_query_history(
        HistoryTopic, int64(BaseTime), int64(BaseTime + OneHour), "zz"
      )
    ).errorOr("")
    check "node is not started" in stoppedErr

  asyncTest "refuses a kernel-only node":
    let kernelOnly = await newKernelOnlyDelivery()
    defer:
      let closeRes = await kernelOnly.close()
      check closeRes.isOk()

    let errMsg = (
      await kernelOnly.logosdelivery_query_history(
        HistoryTopic, int64(BaseTime), int64(BaseTime + OneHour), ""
      )
    ).errorOr("")
    check:
      "QueryHistory failed: " in errMsg
      "kernel-only" in errMsg

suite "FFI messaging API logosdelivery_query_messages":
  const
    MsgTopic = "/test/1/ffi-query-msg/proto"
    BaseTime = Timestamp(1_700_000_000_000_000_000'i64)

  asyncTest "fetches single and batch messages over FFI with typed args":
    let env = await setupFfiStoreEnv(MsgTopic)
    defer:
      await env.teardown()

    let notStartedErr =
      (await env.delivery.logosdelivery_query_messages(@["not-hex"], "")).errorOr("")
    check "node is not started" in notStartedErr

    (await env.delivery.start()).expect("start")
    let h0 = (await env.putArchived(MsgTopic, "one", BaseTime + 1_000)).to0xHex()
    let h1 = (await env.putArchived(MsgTopic, "two", BaseTime + 2_000)).to0xHex()
    let missing = "0x" & repeat('b', 64)

    let singleJson = parseJson(
      (await env.delivery.logosdelivery_query_messages(@[h0], "")).expect("single")
    )
    check singleJson{"messages"}.getElems().mapIt(it{"messageHash"}.getStr()) == @[h0]

    let batchJson = parseJson(
      (await env.delivery.logosdelivery_query_messages(@[h0, missing, h1], MsgTopic)).expect(
        "batch"
      )
    )
    check batchJson{"messages"}.getElems().mapIt(it{"messageHash"}.getStr()).toHashSet() ==
      [h0, h1].toHashSet()

    var maxBatch = newSeq[string](MaxQueryMessageHashes)
    for i in 0 ..< maxBatch.len:
      maxBatch[i] = h0
    let maxBatchJson = parseJson(
      (await env.delivery.logosdelivery_query_messages(maxBatch, MsgTopic)).expect(
        "max batch"
      )
    )
    check maxBatchJson{"messages"}.getElems().mapIt(it{"messageHash"}.getStr()) == @[h0]

    var tooMany = newSeq[string](MaxQueryMessageHashes + 1)
    tooMany[0] = "not-hex"
    for i in 1 ..< tooMany.len:
      tooMany[i] = h0
    let emptyErr = (
      await env.delivery.logosdelivery_query_messages(newSeq[string](), "")
    ).errorOr("")
    let tooManyErr =
      (await env.delivery.logosdelivery_query_messages(tooMany, "")).errorOr("")
    let badHexErr =
      (await env.delivery.logosdelivery_query_messages(@["not-hex"], "")).errorOr("")
    let badTopicErr = (
      await env.delivery.logosdelivery_query_messages(@[h0], "not-a-topic")
    ).errorOr("")
    check:
      "messageHashes must not be empty" in emptyErr
      "messageHashes exceeds the maximum: 100" in tooManyErr
      "invalid messageHash" in badHexErr
      "QueryMessages failed: " in badTopicErr

    (await env.delivery.stop()).expect("stop")
    let stoppedErr =
      (await env.delivery.logosdelivery_query_messages(@["not-hex"], "")).errorOr("")
    check "node is not started" in stoppedErr

  asyncTest "refuses a kernel-only node":
    let kernelOnly = await newKernelOnlyDelivery()
    defer:
      let closeRes = await kernelOnly.close()
      check closeRes.isOk()

    let msgErr = (
      await kernelOnly.logosdelivery_query_messages(@["0x" & repeat('a', 64)], "")
    ).errorOr("")
    check:
      "QueryMessages failed: " in msgErr
      "kernel-only" in msgErr
