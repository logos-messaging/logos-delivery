import results, chronos
import brokers/broker_context
import logos_delivery/waku/waku, logos_delivery/waku/api/publish
import logos_delivery/api/conf/modes
import ./delivery_task

{.push raises: [].}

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

proc parkForRlnProofRefresh*(task: DeliveryTask, waku: Waku, error: ErrorStatus) =
  ## The service refused the task's proof as RLN-invalid: its proof went stale
  ## against a moved merkle root. Schedules a background merkle-path refresh,
  ## unless `lightpushPublish` already scheduled it (`RlnRefreshScheduled`), and
  ## clears the proof so the next retry regenerates one against the refreshed
  ## path; `attachRlnProof` reuses an existing proof, so without the clear the
  ## rejected bytes would be resent. Resetting admission charges the new nonce
  ## the regenerated proof draws. Without a backend refresh hook a retry would
  ## be rejected the same way, so the task fails with the text of `error`.
  let refreshScheduled =
    error.localErrorCode == LightPushLocalErrorCode.RlnRefreshScheduled or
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
    keepTrying = task.state == DeliveryState.FallbackRetry

  # A task still in `FallbackRetry` exhausted the chain without delivering, and
  # one still in `Entry` was never attempted because no processor had a usable
  # peer yet (e.g. a lightpush peer that finishes registering right after the
  # first send). Both must wait for the next attempt.
  if task.state == DeliveryState.FallbackRetry or task.state == DeliveryState.Entry:
    task.state = DeliveryState.NextRoundRetry
