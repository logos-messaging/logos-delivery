import std/sets, chronicles, results, chronos
import brokers/broker_context
import logos_delivery/waku/waku, logos_delivery/waku/api/publish
import logos_delivery/api/conf/modes
import ./delivery_task

{.push raises: [].}

logScope:
  topics = "send service processor"

type BaseSendProcessor* = ref object of RootObj
  fallbackProcessor*: BaseSendProcessor
  anonymityLevel*: AnonymityLevel
  brokerCtx*: BrokerContext

proc chain*(self: BaseSendProcessor, next: BaseSendProcessor) =
  self.fallbackProcessor = next

method isValidProcessor*(
    self: BaseSendProcessor, task: DeliveryTask
): bool {.base, gcsafe.} =
  return false

method checkBeforeSend*(
    self: BaseSendProcessor, task: DeliveryTask
): Result[void, SendError] {.base, gcsafe, raises: [].} =
  ## Refuses a message in `send`, before it spends budget or a message id.
  return ok()

method sendImpl*(
    self: BaseSendProcessor, task: DeliveryTask
): Future[void] {.async, base.} =
  ## Makes one attempt. An override counts the attempt in `task.tryCount` before
  ## it sends, because the send service reads that count to tell that the
  ## attempt used the admission of the task.
  assert false, "Not implemented"

method canResend*(self: BaseSendProcessor, task: DeliveryTask): bool {.base, gcsafe.} =
  ## True when this processor can send the task again after a Store miss.
  return false

method resendImpl*(
    self: BaseSendProcessor, task: DeliveryTask
): Future[void] {.async: (raises: [CancelledError]), base.} =
  ## Sends the task again. A processor that returns true from `canResend` must
  ## override it, and it must log each error and raise only `CancelledError`, as
  ## no caller reads a result.
  assert false, "Not implemented"

proc resend*(
    self: BaseSendProcessor, task: DeliveryTask
) {.async: (raises: [CancelledError]).} =
  ## Sends the task again through the first processor of the chain that can.
  var currentProcessor: BaseSendProcessor = self
  while not currentProcessor.isNil():
    if currentProcessor.canResend(task):
      await currentProcessor.resendImpl(task)
      return
    currentProcessor = currentProcessor.fallbackProcessor
  debug "Store miss resend skipped, no eligible processor",
    msg_hash = task.loggedHash(), excluded = task.resendExclude.len

proc parkForRlnProofRefresh*(task: DeliveryTask, waku: Waku, error: ErrorStatus) =
  ## Requests an RLN proof refresh unless `lightpushPublish` already called the
  ## hook. Clears the rejected proof because proof attachment reuses an existing
  ## proof. Resets admission so the next attempt charges the new nonce. Fails
  ## the task when the backend has no refresh hook.
  let refreshScheduled =
    error.localErrorCode == PublishLocalErrorCode.RlnRefreshScheduled or
    waku.onRlnProofRejected()
  if not refreshScheduled:
    task.state = DeliveryState.FailedToDeliver
    task.errorDesc = error.desc.get($error.code)
    return
  task.msg.proof = @[]
  task.firstAdmittedTime = Opt.none(Moment)
  task.state = DeliveryState.NextRoundRetry

method process*(
    self: BaseSendProcessor, task: DeliveryTask
): Future[void] {.async, base.} =
  var currentProcessor: BaseSendProcessor = self
  var keepTrying = true
  while not currentProcessor.isNil() and keepTrying:
    if currentProcessor.isValidProcessor(task):
      await currentProcessor.sendImpl(task)
    currentProcessor = currentProcessor.fallbackProcessor
    # When the message comes back from the network, no fallback processor resends it.
    keepTrying = task.state == DeliveryState.FallbackRetry and not task.seenOnNetwork

  # A task still in `FallbackRetry` left the chain without delivering, and
  # one still in `Entry` was never attempted because no processor had a usable
  # peer yet (e.g. a lightpush peer that finishes registering right after the
  # first send). Both must wait for the next attempt.
  if task.state == DeliveryState.FallbackRetry or task.state == DeliveryState.Entry:
    task.state = DeliveryState.NextRoundRetry
