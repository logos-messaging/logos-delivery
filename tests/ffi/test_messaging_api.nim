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

  asyncTest "returns decimal limits before start and rejects invalid inputs":
    var conf = defaultTestNodeConf()
    conf.kernel.quicSupport = false
    var delivery: LogosDelivery
    lockNewGlobalBrokerContext:
      delivery = (await LogosDelivery.new(conf)).expect("LogosDelivery.new")

    let noneRes = await delivery.logosdelivery_max_payload_size(Topic, "None")
    let prefRes = await delivery.logosdelivery_max_payload_size(Topic, "Preferred")
    let reqRes = await delivery.logosdelivery_max_payload_size(Topic, "Required")
    let lowerNone = await delivery.logosdelivery_max_payload_size(Topic, "none")
    let lowerPref = await delivery.logosdelivery_max_payload_size(Topic, "preferred")
    let lowerReq = await delivery.logosdelivery_max_payload_size(Topic, "required")
    let upperReq = await delivery.logosdelivery_max_payload_size(Topic, "REQUIRED")
    check:
      noneRes.isOk()
      prefRes.isOk()
      reqRes.isOk()
      lowerNone == noneRes
      lowerPref == prefRes
      lowerReq == reqRes
      upperReq == reqRes
      noneRes.value == prefRes.value
      noneRes.value ==
        $delivery.messagingClient
          .maxPayloadSize(ContentTopic(Topic), AnonymityLevel.None)
          .expect("None")
      reqRes.value ==
        $delivery.messagingClient
          .maxPayloadSize(ContentTopic(Topic), AnonymityLevel.Required)
          .expect("Required")
      parseInt(noneRes.value) > parseInt(reqRes.value)

    for badLevelStr in ["Bogus", "", "N_o_n_e"]:
      let badLevel = await delivery.logosdelivery_max_payload_size(Topic, badLevelStr)
      check:
        badLevel.isErr()
        ("Invalid anonymity level: " & badLevelStr) in badLevel.error

    for badTopicStr in ["", "not-a-topic", "/app/1/\xFF/proto"]:
      let badTopic = await delivery.logosdelivery_max_payload_size(badTopicStr, "None")
      check:
        badTopic.isErr()
        badTopic.error.startsWith("MaxPayloadSize failed: ")

    var started = false
    defer:
      if started:
        discard await delivery.stop()
    (await delivery.start()).expect("start")
    started = true
    let runningNone = await delivery.logosdelivery_max_payload_size(Topic, "None")
    let runningReq = await delivery.logosdelivery_max_payload_size(Topic, "Required")
    (await delivery.stop()).expect("stop")
    started = false
    let stoppedNone = await delivery.logosdelivery_max_payload_size(Topic, "None")
    let stoppedReq = await delivery.logosdelivery_max_payload_size(Topic, "Required")
    check:
      runningNone == noneRes
      runningReq == reqRes
      stoppedNone == noneRes
      stoppedReq == reqRes

  asyncTest "refuses a kernel-only node":
    var kernelOnly: LogosDelivery
    lockNewGlobalBrokerContext:
      kernelOnly = (await LogosDelivery.new(KernelConf(defaultTestWakuNodeConf()))).expect(
        "LogosDelivery.new"
      )

    let res = await kernelOnly.logosdelivery_max_payload_size(Topic, "None")
    check:
      res.isErr()
      "MaxPayloadSize failed: " in res.error
      "kernel-only" in res.error
