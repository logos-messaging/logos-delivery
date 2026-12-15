{.used.}

import std/[json, strutils]
import testutils/unittests
import logos_delivery/api/events/messaging_client_events
import library/json_event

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
