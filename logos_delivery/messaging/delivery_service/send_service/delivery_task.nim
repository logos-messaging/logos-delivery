import results, std/[sets, times], chronos, libp2p/peerid
import brokers/broker_context
import
  logos_delivery/waku/waku_core,
  logos_delivery/api/types,
  logos_delivery/api/conf/modes,
  logos_delivery/waku/requests/node_requests,
  logos_delivery/messaging/messaging_metrics

export MixFailure, MixFailureKind

type DeliveryState* {.pure.} = enum
  Entry
  SuccessfullyPropagated
    # message is known to be sent to the network but not yet validated
  SuccessfullyValidated
    # message is known to be stored at least on one store node, thus validated
  FallbackRetry # retry sending with fallback processor if available
  NextRoundRetry # waits for its next attempt
  FailedToDeliver # final state of failed delivery

type DeliveryTask* = ref object
  pubsubTopic*: PubsubTopic
  msg*: WakuMessage
  msgHash*: WakuMessageHash
  tryCount*: int
  state*: DeliveryState
  firstPropagatedTime*: Opt[Moment]
    ## Set once on the first successful propagation; never reset on re-publish.
    ## Anchors the archive wait before the first Store query (see
    ## `nextStoreValidationBatch`).
  firstAdmittedTime*: Opt[Moment]
    ## Set when `send` charges the rate-limit budget. A rejected RLN proof clears
    ## it, so the new proof gets a new admission.
  admittedInEpoch*: Opt[uint64]
    ## The epoch, as `RateLimitManager` counts them, that `send` admitted the
    ## message in. It is the manager's own epoch serial (1, 2, 3…), not the RLN
    ## epoch index. `none` when the manager does not limit sends: the message was
    ## admitted and nothing was counted. A new RLN proof after a rejected one takes
    ## a new admission and replaces it.
  admissionRefundable*: bool
    ## True when `send` took one unit of the epoch budget for this message and
    ## the message has not used it yet: no RLN proof drew a message id for it,
    ## and no send attempt went out. If the task ends while this is true,
    ## `finish` returns the unit to the budget with `RateLimitManager.release`.

  propagatedEventEmitted*: bool
    ## Set when the task emits `MessagePropagatedEvent`. After a restart, the send
    ## service does not send the task again.
  anonymityLevel*: AnonymityLevel
  anonymized*: bool ## Set at the first anonymous send attempt and never cleared.
  deanonymized*: bool
    ## Set by a relay or lightpush attempt, unless nothing left this node.
    ## A stop of the send service during such an attempt leaves it set.
    ## No later attempt clears it.
    ## Once it is set, a `Preferred` task gets no more mix attempts.
    ## `anonymized` can be set too, when a mix attempt came first.
  propagatedAnonymously*: bool
    ## Set when an anonymous path propagated the message. No store node confirms
    ## it: the query would name the message from this node's own address.
  seenOnNetwork: bool
    ## Set true when this node received the message from the network while the task
    ## waits to propagate. A mix exit publishes before it replies, so a message
    ## whose reply was lost can come back before the attempt times out.
    ## The send processors also set it when a relay rejects the message as already seen.
  onSeenOnNetwork*: proc() {.gcsafe, raises: [].}
    ## Called when `markSeenOnNetwork` runs; set while an attempt waits on it.
  mixFailure*: Opt[MixFailure]
    ## Why mix last could not deliver this `Required` task.
    ## None before a failure and after a mix attempt that propagated. The send
    ## service counts it in `logos_delivery_mix_send_failures` if the task fails.
  lastMixAttemptTime*: Opt[Moment]
    ## When the last mix attempt of this task started, none before the first one.
  lastStoreQueryTime*: Opt[Moment]
    ## When a Store peer was last asked about this task, none before the first query.
  storeValidationWaited*: timer.Duration
    ## The time that `deliver` waited for a Store confirmation of this task. A
    ## stop keeps it, so the validation window continues after a restart.
  deliverHandle*: Future[void]
    ## The `deliver` of the send service for this task. Nil or finished while
    ## it does not run.
  storeAnswer*: Future[void]
    ## Completes when a Store node reports the message. Nil while the send service
    ## does not wait for a Store confirmation of this task.
  resendCount*: int
    ## How many times the send service sent the message again after a Store miss.
  failedLightpushPeers*: HashSet[PeerId]
    ## Lightpush peers whose retryable send attempt failed for this task,
    ## deprioritized on subsequent retries within `DeliveryWindow`.
  resendExclude*: HashSet[PeerId]
    ## Lightpush peers that already accepted the message, rejected a send as
    ## already seen, failed after write (`ResponseReadFailed`), or received a
    ## Store-miss resend; skipped by later resends.
  storeMissed*: bool
    ## A Store node answered without the message. Each later Store query for
    ## this task can ask each Store node.
  errorDesc*: string

proc new*(
    T: typedesc[DeliveryTask],
    envelop: MessageEnvelope,
    brokerCtx: BrokerContext,
    timestamp: Timestamp,
): Result[T, string] =
  ## Stamps the message with `timestamp`. The timestamp, and so the hash, never
  ## changes after this.
  let msg = envelop.toWakuMessage(timestamp)
  # TODO: use sync request for such as soon as available
  let relayShardRes = (
    RequestRelayShard.request(brokerCtx, Opt.none(PubsubTopic), envelop.contentTopic)
  ).valueOr:
    debug "RequestRelayShard.request failed", error = error
    return err("failed to create DeliveryTask: " & $error)

  let pubsubTopic = relayShardRes.relayShard.toPubsubTopic()
  let msgHash = computeMessageHash(pubsubTopic, msg)

  return ok(T(pubsubTopic: pubsubTopic, msg: msg, msgHash: msgHash))

proc loggedHash*(task: DeliveryTask): string =
  ## Use this value for every INFO and ERROR record that names a task.
  ## At the `Preferred` and `Required` levels, a hash would tie the send to this node.
  if task.anonymityLevel != AnonymityLevel.None:
    "withheld"
  else:
    task.msgHash.to0xHex()

proc messageAge*(self: DeliveryTask): timer.Duration =
  ## How far the message timestamp is from the clock of this node. A validator
  ## compares the same two values, so a timestamp ahead of the clock also counts.
  let actual = getNanosecondTime(getTime().toUnixFloat())
  return nanoseconds(abs(actual - self.msg.timestamp))

proc propagationAge*(self: DeliveryTask): timer.Duration =
  ## Time elapsed since the message was first successfully propagated.
  ## Stable across re-publishes; ZeroDuration until first propagation.
  if self.firstPropagatedTime.isSome():
    return timer.Moment.now() - self.firstPropagatedTime.get()
  else:
    return ZeroDuration

proc isDeliveryTimedOut*(self: DeliveryTask, window: timer.Duration): bool =
  ## True when the task did not propagate within `window` of its message
  ## timestamp. Store and RLN validators refuse a message far off their clock, so
  ## a later attempt would be refused anyway.
  return self.firstPropagatedTime.isNone() and self.messageAge() > window

func seenOnNetwork*(self: DeliveryTask): bool =
  ## True once `markSeenOnNetwork` has recorded that the network has the message.
  self.seenOnNetwork

proc markSeenOnNetwork*(self: DeliveryTask) =
  ## Records that the network already has the message, and runs `onSeenOnNetwork`.
  self.seenOnNetwork = true
  if not self.onSeenOnNetwork.isNil():
    self.onSeenOnNetwork()

proc isEphemeral*(self: DeliveryTask): bool =
  return self.msg.ephemeral
