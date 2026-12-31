{.used.}

import chronos, results, testutils/unittests
import brokers/broker_context
import
  logos_delivery,
  library/kernel_api/protocols/relay_api {.all.},
  library/kernel_api/protocols/lightpush_api {.all.},
  library/kernel_api/protocols/store_api {.all.},
  library/logos_delivery_api/messaging_api {.all.},
  ./ffi_nimmain_stub,
  ../testlib/wakunodeconf

const NotAJsonObject = ["", "{", "not json", "[]", "null", "1", "\"text\""]

suite "FFI API with malformed JSON":
  asyncTest "calls answer with an error":
    var delivery: LogosDelivery
    lockNewGlobalBrokerContext:
      delivery = (await LogosDelivery.new(defaultTestNodeConf())).expect("node")

    const topic = "/waku/2/rs/1/0"
    for json in NotAJsonObject:
      checkpoint("input: " & json)
      check:
        (await delivery.waku_relay_publish(topic, json, 1000)).isErr()
        (await delivery.waku_lightpush_publish(topic, json)).isErr()
        (await delivery.waku_store_query(json, "", 1000)).isErr()
        (await delivery.logosdelivery_send(json)).isErr()

  asyncTest "a missing field is an error":
    var delivery: LogosDelivery
    lockNewGlobalBrokerContext:
      delivery = (await LogosDelivery.new(defaultTestNodeConf())).expect("node")

    const topic = "/waku/2/rs/1/0"
    check:
      (await delivery.waku_relay_publish(topic, """{"payload":"aGk="}""", 1000)).isErr()
      (await delivery.waku_lightpush_publish(topic, """{"payload":"aGk="}""")).isErr()
      (await delivery.waku_store_query("{}", "", 1000)).isErr()
      (await delivery.logosdelivery_send("""{"payload":"aGk="}""")).isErr()
