## Messaging layer core: the `MessagingClient` type plus its construction and
## lifecycle. The public operations (subscribe / unsubscribe / send) live in
## `messaging/api.nim`.
import std/sequtils, results, chronos, chronicles
import
  logos_delivery/conf/messaging_conf,
  logos_delivery/api/messaging_client_api,
  logos_delivery/waku/waku,
  logos_delivery/waku/waku_core/time,
  logos_delivery/waku/api/[publish, health, capabilities],
  logos_delivery/waku/node/health_monitor,
  logos_delivery/waku/persistency/persistency,
  logos_delivery/messaging/delivery_service/[recv_service, send_service],
  logos_delivery/messaging/rate_limit_manager/rate_limit_manager

export messaging_client_api, messaging_conf

type MessagingClient* = ref object
  brokerCtx*: BrokerContext
  waku*: Waku ## The Waku kernel this layer drives; read by `messaging/api/*`.
  anonymityLevel*: AnonymityLevel ## The anonymity level configured for this client.
  receivePath*: ReceivePath ## Chosen from the kernel's capabilities at `new`.
  sendService*: SendService
  rateLimitManager*: RateLimitManager
  recvService*: RecvService
  historyQueryTimeout*: Duration ## Per-RPC timeout for on-demand Store queries.
  activeHistoryQueries*: seq[FutureBase] ## In-flight Store RPCs cancelled by stop.
  historyStopEpoch*: uint64 ## Incremented on stop to fence restart ABA races.
  persistencyJob*: persistency.Job
  started*: bool
    ## `start` sets it last and `stop` clears it first. `checkApiAvailability` reads it.
  stopping*: bool ## True while `stop` runs.
  pauseFut*: Future[Result[void, string]].Raising([CancelledError])
    ## The pause of an edge node: its wait, then its teardown. Set from `pause`
    ## until `resume` or `stop`; `nil` otherwise.
  resuming*: bool ## True while `resume` waits for a pause that is under way.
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

func checkServedBy*(
    conf: MessagingConf, capabilities: set[KernelCapability]
): Result[void, string] =
  ## Every setting of `conf` that needs a protocol has it on the node.
  if conf.anonymityLevel != AnonymityLevel.None and
      KernelCapability.Mix notin capabilities:
    return err(
      "the node does not mount mix (set mix=true, or leave mix unset on a preset that runs mix; a KernelConf built in Nim sets protocolsConf.mix.enabled), needed by the anonymity level: " &
        $conf.anonymityLevel
    )
  return ok()

proc new*(T: type MessagingClient, conf: MessagingConf, waku: Waku): Result[T, string] =
  ## The messaging layer chains onto Waku: it drives the underlying Waku kernel
  ## for transport while exposing its own send/recv API.
  let capabilities = waku.capabilities()
  conf.checkServedBy(capabilities).isOkOr:
    return err("invalid messaging config: " & error)
  let reliability = conf.reliability
  let anonymityLevel = conf.anonymityLevel
  let rateLimitConfig = conf.rateLimit
  let rateLimitManager = ?RateLimitManager.new(
    rateLimitConfig,
    rlnQuotaProvider(waku),
    epochSizeProvider = proc(): Opt[uint64] {.gcsafe, raises: [].} =
      waku.rlnEpochSizeSec(),
  )
  let sendProcessor = setupSendProcessorChain(waku, anonymityLevel)
  let sendService = ?SendService.new(reliability, waku, rateLimitManager, sendProcessor)
  let backfill = ?BackfillState.init(conf)
  let receivePath = capabilities.receivePath()
  let recvService = RecvService.new(waku, receivePath, backfill)

  if anonymityLevel == AnonymityLevel.Required:
    waku.setConnectionStatusAdjuster(requireMixReady)
  # Log the values that the preset, the flags and the defaults give.
  info "Messaging API settings",
    reliability = reliability,
    anonymityLevel = anonymityLevel,
    receivePath = receivePath,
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
      receivePath: receivePath,
      sendService: sendService,
      rateLimitManager: rateLimitManager,
      recvService: recvService,
      historyQueryTimeout: backfill.queryTimeout,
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
