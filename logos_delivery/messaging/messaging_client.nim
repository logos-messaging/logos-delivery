## Messaging layer core: the `MessagingClient` type plus its construction and
## lifecycle. The public operations (subscribe / unsubscribe / send) live in
## `messaging/api.nim`.
import std/sequtils, results, chronos, chronicles
import
  logos_delivery/api/events/kernel_events,
  logos_delivery/api/conf/messaging_conf,
  logos_delivery/api/messaging_client_api,
  logos_delivery/waku/waku,
  logos_delivery/waku/waku_core/time,
  logos_delivery/waku/api/[publish, health],
  logos_delivery/waku/node/health_monitor,
  logos_delivery/waku/factory/conf_builder/waku_conf_builder,
  logos_delivery/waku/persistency/persistency,
  logos_delivery/messaging/delivery_service/[recv_service, send_service],
  logos_delivery/messaging/rate_limit_manager/rate_limit_manager

export messaging_client_api, messaging_conf

type MessagingClient* = ref object
  brokerCtx*: BrokerContext
  waku*: Waku ## The Waku kernel this layer drives; read by `messaging/api/*`.
  anonymityLevel*: AnonymityLevel ## The anonymity level configured for this client.
  sendService*: SendService
  rateLimitManager*: RateLimitManager
  rateLimitListener*: RateLimitStatusChangedEventListener
    ## Reads the budget when the rate-limit backend becomes ready.
  recvService*: RecvService
  persistencyJob*: persistency.Job
  started*: bool
    ## `start` sets it last and `stop` clears it first. `checkApiAvailability` reads it.
  stopping*: bool ## True while `stop` runs.
  sendTimeClock: proc(): Timestamp {.gcsafe, raises: [].}
    ## The clock that `nextTimestamp` reads. A test can set a clock that does not
    ## move.
  lastSendTimeClock: Timestamp ## The reading of `sendTimeClock` at the last send.
  lastSendTimeStampDelta: int64
    ## What the last send added to `lastSendTimeClock` for its stamp: 0 for the
    ## first send of a clock step, then 1, 2, and so on.

proc nextTimestamp*(self: MessagingClient): Timestamp =
  ## A timestamp for a new message. When the clock gives the reading of the last
  ## send again, the stamp takes 1 ns more than the last one, so two sends in one
  ## clock step are two messages. When the clock moves, forward or back, the stamp
  ## is the clock again. `send` does not suspend, so this needs no lock.
  let now = self.sendTimeClock()
  if now == self.lastSendTimeClock:
    self.lastSendTimeStampDelta.inc()
  else:
    self.lastSendTimeClock = now
    self.lastSendTimeStampDelta = 0
  return now + self.lastSendTimeStampDelta

proc rlnQuotaProvider(waku: Waku): QuotaProvider =
  ## Sources the rate limit manager's epoch budget from RLN. The closure
  ## queries `waku` on each call, so a node whose RLN mounts after
  ## construction upgrades from the local fallback automatically.
  return proc(
      timestamp: uint64
  ): Future[Opt[EpochQuota]] {.async: (raises: [CancelledError]), gcsafe.} =
    let res =
      try:
        await waku.rlnEpochQuota(timestamp)
      except CancelledError as exc:
        raise exc
      except CatchableError:
        return Opt.none(EpochQuota)
    let quota = res.valueOr:
      return Opt.none(EpochQuota)
    return Opt.some(quota)

proc requireMixReady*(
    status: ConnectionStatus, protocols: seq[ProtocolHealth]
): ConnectionStatus {.gcsafe, raises: [].} =
  ## `Required` has no plain fallback, so without mix nothing can be sent.
  if protocols.anyIt(it.protocol == $MixProtocol and it.health == HealthStatus.READY):
    return status
  return ConnectionStatus.Disconnected

proc new*(
    T: type MessagingClient, conf: MessagingClientConf, waku: Waku
): Result[T, string] =
  ## The messaging layer chains onto Waku: it drives the underlying Waku kernel
  ## for transport while exposing its own send/recv API.
  let reliability = conf.reliabilityEnabled.get(DefaultReliability)
  let anonymityLevel = conf.anonymityLevel.get(DefaultAnonymityLevel)
  let rateLimitConfig = conf.rateLimitConfig()
  let rateLimitManager = ?RateLimitManager.new(
    rateLimitConfig,
    rlnQuotaProvider(waku),
    epochSizeProvider = proc(): Opt[uint64] {.gcsafe, raises: [].} =
      waku.rlnEpochSizeSec(),
  )
  waku.setSendBudgetProvider(
    proc(): Opt[RateLimitBudget] {.gcsafe, raises: [].} =
      rateLimitManager.budget()
  )
  rateLimitManager.onExhaustedChange = proc() {.gcsafe, raises: [].} =
    waku.notifyRateLimitChange()
  let sendProcessor = setupSendProcessorChain(waku, anonymityLevel).valueOr:
    return err("failed to setup SendProcessorChain: " & error)
  let sendService = ?SendService.new(reliability, waku, rateLimitManager, sendProcessor)
  let backfill = ?BackfillState.init(conf)
  let recvService = RecvService.new(waku, backfill)

  if anonymityLevel == AnonymityLevel.Required:
    waku.setConnectionStatusAdjuster(requireMixReady)
  # Log the values that the preset, the flags and the defaults give.
  info "Messaging API settings",
    reliability = reliability,
    anonymityLevel = anonymityLevel,
    rateLimitEnabled = rateLimitConfig.enabled,
    rateLimitEpochPeriodSec = rateLimitConfig.epochPeriodSec,
    rateLimitMessagesPerEpoch = rateLimitConfig.messagesPerEpoch,
    maxSendsInFlight = MaxSendsInFlight,
    backfillEnabled = backfill.enabled,
    backfillRequestTimeout = backfill.queryTimeout

  return ok(
    T(
      waku: waku,
      anonymityLevel: anonymityLevel,
      sendService: sendService,
      rateLimitManager: rateLimitManager,
      recvService: recvService,
      brokerCtx: waku.brokerCtx,
      sendTimeClock: getNowInNanosecondTime,
    )
  )

proc checkApiAvailability*(self: MessagingClient): Result[void, string] =
  ## Shared guard for the api operation module.
  if self.isNil():
    return err("MessagingClient is not initialized")
  if not self.started:
    return err("node is not started")

  return ok()
