{.used.}

import std/[json, strutils]
import chronos, results, testutils/unittests
import brokers/broker_context
import
  logos_delivery,
  library/json_event,
  library/logos_delivery_api/messaging_api,
  ./ffi_nimmain_stub,
  ../testlib/wakunodeconf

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

suite "FFI messaging API pause and resume":
  asyncTest "pauses and resumes an edge node rejects send while paused and refuses core":
    var coreConf = defaultTestNodeConf()
    coreConf.kernel.quicSupport = false
    var coreNode: LogosDelivery
    lockNewGlobalBrokerContext:
      coreNode = (await LogosDelivery.new(coreConf)).expect("LogosDelivery.new core")
    let coreStart = await coreNode.start()
    check coreStart.isOk()
    defer:
      let stopRes = await coreNode.stop()
      check stopRes.isOk()

    let corePauseErr = (await coreNode.logosdelivery_pause(0'u32, false)).errorOr("")
    check:
      corePauseErr.startsWith("Pause failed: ")
      "only an edge node can be paused" in corePauseErr

    var edgeConf = defaultTestNodeConf(mode = LogosDeliveryMode.Edge)
    edgeConf.kernel.quicSupport = false
    var edgeNode: LogosDelivery
    lockNewGlobalBrokerContext:
      edgeNode = (await LogosDelivery.new(edgeConf)).expect("LogosDelivery.new edge")
    let edgeStart = await edgeNode.start()
    check edgeStart.isOk()
    defer:
      let stopRes = await edgeNode.stop()
      check stopRes.isOk()

    let pauseRes = await edgeNode.logosdelivery_pause(0'u32, false)
    check:
      pauseRes.isOk()
      edgeNode.lifecycleState() == LifecycleState.Paused

    let sendErr = (
      await edgeNode.logosdelivery_send(
        """{"contentTopic":"/test/1/pause/proto","payload":"aGk="}"""
      )
    ).errorOr("")
    check:
      sendErr.startsWith("Send failed: ")
      "NotConnected" in sendErr

    let keepReceivingPauseRes = await edgeNode.logosdelivery_pause(0'u32, true)
    check:
      keepReceivingPauseRes.isOk()
      edgeNode.lifecycleState() == LifecycleState.Paused

    let resumeRes = await edgeNode.logosdelivery_resume()
    check:
      resumeRes.isOk()
      edgeNode.lifecycleState() == LifecycleState.Running
