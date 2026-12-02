## Messaging layer counters.
##
## Label cardinality is bounded by construction: every `record*` proc takes a
## typed enum, `LightPushStatusCode`, or `MixFailure` rather than a string, and
## maps it through `enumLabel` or `statusLabel`.
##
## nim-metrics appends `_total` to each counter name on export.

{.push raises: [].}

import metrics
import logos_delivery/api/types, logos_delivery/waku/waku_core/metric_labels
import logos_delivery/waku/node/health_monitor/mix_readiness
import logos_delivery/waku/waku_lightpush/[common, rpc]

declarePublicCounter logos_delivery_send_store_validation_timeouts,
  "messages propagated but failed without store-node validation within the retry window"
declarePublicCounter logos_delivery_send_attempt_failures,
  "failed Relay and Lightpush attempts in the send service", ["protocol"]
declarePublicCounter logos_delivery_recv_messages,
  "messages delivered to the application, live from the network or history from Store",
  ["source"]
declarePublicCounter logos_delivery_recv_message_bytes,
  "payload bytes of the messages delivered to the application, by source", ["source"]
declarePublicCounter logos_delivery_mix_fallbacks,
  "Preferred send tasks handed from mix to the plain path, by reason", ["reason"]
declarePublicCounter logos_delivery_mix_send_attempts,
  "mix send attempts, by result", ["result"]
declarePublicCounter logos_delivery_mix_send_failures,
  "Required send tasks that failed, by the last reason mix could not deliver them",
  ["reason"]

type
  MixFallbackReason* {.pure.} = enum
    ## Local reasons a `Preferred` send leaves mix for the plain path, besides
    ## `MixUnusable`.
    MsgSizeExceeded
    WindowElapsed

  MixAttemptResult* {.pure.} = enum
    ## Non-error outcomes of a mix send attempt.
    Propagated
    SeenOnNetwork
      ## The attempt ended because the network already has the message.
      ## The message came back to this node, or a relay rejected it as already seen.

  MixFailureKind* {.pure.} = enum
    ## Why mix could not deliver a `Required` task.
    Unusable
    MsgSizeExceeded
    LightPushError

  MixFailure* = object
    case kind*: MixFailureKind
    of MixFailureKind.Unusable:
      unusable*: MixUnusable
    of MixFailureKind.MsgSizeExceeded:
      discard
    of MixFailureKind.LightPushError:
      code*: LightPushStatusCode

func init*(T: type MixFailure, unusable: MixUnusable): T =
  T(kind: MixFailureKind.Unusable, unusable: unusable)

func init*(T: type MixFailure, code: LightPushStatusCode): T =
  T(kind: MixFailureKind.LightPushError, code: code)

func msgSizeExceeded*(T: type MixFailure): T =
  T(kind: MixFailureKind.MsgSizeExceeded)

func `==`*(a, b: MixFailure): bool =
  if a.kind != b.kind:
    return false
  case a.kind
  of MixFailureKind.Unusable:
    return a.unusable == b.unusable
  of MixFailureKind.MsgSizeExceeded:
    return true
  of MixFailureKind.LightPushError:
    return a.code == b.code

# A labelled series exists from its first increment. Start every series at zero,
# so the series are scraped before the first message and can be read at any time.
for source in MessageSource:
  logos_delivery_recv_messages.inc(0, labelValues = [enumLabel(source)])
  logos_delivery_recv_message_bytes.inc(0, labelValues = [enumLabel(source)])
for unusable in MixUnusable:
  if unusable != MixUnusable.None:
    logos_delivery_mix_fallbacks.inc(0, labelValues = [enumLabel(unusable)])
    logos_delivery_mix_send_failures.inc(0, labelValues = [enumLabel(unusable)])
for reason in MixFallbackReason:
  logos_delivery_mix_fallbacks.inc(0, labelValues = [enumLabel(reason)])
for outcome in MixAttemptResult:
  logos_delivery_mix_send_attempts.inc(0, labelValues = [enumLabel(outcome)])
logos_delivery_mix_send_failures.inc(
  0, labelValues = [enumLabel(MixFailureKind.MsgSizeExceeded)]
)
for code in LightPushErrorCode.fields:
  logos_delivery_mix_send_attempts.inc(0, labelValues = [statusLabel(code)])
  logos_delivery_mix_send_failures.inc(0, labelValues = [statusLabel(code)])
logos_delivery_mix_send_attempts.inc(0, labelValues = [OtherLabel])
logos_delivery_mix_send_failures.inc(0, labelValues = [OtherLabel])

logos_delivery_send_attempt_failures.inc(0, labelValues = ["relay"])
logos_delivery_send_attempt_failures.inc(0, labelValues = ["lightpush"])

proc recordStoreValidationTimeout*() =
  logos_delivery_send_store_validation_timeouts.inc()

proc recordReceived*(source: MessageSource, payloadBytes: int) =
  logos_delivery_recv_messages.inc(labelValues = [enumLabel(source)])
  logos_delivery_recv_message_bytes.inc(
    payloadBytes.int64, labelValues = [enumLabel(source)]
  )

proc recordMixFallback*(unusable: MixUnusable) =
  if unusable == MixUnusable.None:
    return
  logos_delivery_mix_fallbacks.inc(labelValues = [enumLabel(unusable)])

proc recordMixFallback*(reason: MixFallbackReason) =
  logos_delivery_mix_fallbacks.inc(labelValues = [enumLabel(reason)])

proc recordMixAttempt*(outcome: MixAttemptResult) =
  logos_delivery_mix_send_attempts.inc(labelValues = [enumLabel(outcome)])

proc recordMixAttempt*(code: LightPushStatusCode) =
  logos_delivery_mix_send_attempts.inc(labelValues = [statusLabel(code)])

proc recordMixSendFailure*(failure: MixFailure) =
  case failure.kind
  of MixFailureKind.Unusable:
    if failure.unusable == MixUnusable.None:
      return
    logos_delivery_mix_send_failures.inc(labelValues = [enumLabel(failure.unusable)])
  of MixFailureKind.MsgSizeExceeded:
    logos_delivery_mix_send_failures.inc(
      labelValues = [enumLabel(MixFailureKind.MsgSizeExceeded)]
    )
  of MixFailureKind.LightPushError:
    logos_delivery_mix_send_failures.inc(labelValues = [statusLabel(failure.code)])

{.pop.}
