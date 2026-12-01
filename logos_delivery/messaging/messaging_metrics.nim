## Messaging layer counters.
##
## Each receive counter has a `live` series and a `history` series, for four
## receive series in total. The send attempt counter has two series, one for
## `relay` and one for `lightpush`.
##
## nim-metrics appends `_total` to each counter name on export.

{.push raises: [].}

import metrics
import logos_delivery/api/types, logos_delivery/waku/waku_core/metric_labels

declarePublicCounter logos_delivery_send_store_validation_timeouts,
  "messages propagated but failed without store-node validation within the retry window"
declarePublicCounter logos_delivery_send_attempt_failures,
  "failed Relay and Lightpush attempts in the send service", ["protocol"]
declarePublicCounter logos_delivery_recv_messages,
  "messages delivered to the application, live from the network or history from Store",
  ["source"]
declarePublicCounter logos_delivery_recv_message_bytes,
  "payload bytes of the messages delivered to the application, by source", ["source"]

# A labelled series exists from its first increment. Start every source at zero,
# so the series are scraped before the first message and can be read at any time.
for source in MessageSource:
  logos_delivery_recv_messages.inc(0, labelValues = [enumLabel(source)])
  logos_delivery_recv_message_bytes.inc(0, labelValues = [enumLabel(source)])

logos_delivery_send_attempt_failures.inc(0, labelValues = ["relay"])
logos_delivery_send_attempt_failures.inc(0, labelValues = ["lightpush"])

proc recordStoreValidationTimeout*() =
  logos_delivery_send_store_validation_timeouts.inc()

proc recordReceived*(source: MessageSource, payloadBytes: int) =
  logos_delivery_recv_messages.inc(labelValues = [enumLabel(source)])
  logos_delivery_recv_message_bytes.inc(
    payloadBytes.int64, labelValues = [enumLabel(source)]
  )

{.pop.}
