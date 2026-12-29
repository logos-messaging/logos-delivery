## `LogosDelivery` is the project entry point. It is a pure concentrator: it
## owns exactly one instance of each API layer
##
##   Waku  <-  MessagingClient
##
## and chains them together (each layer drives the one below it). Every layer
## keeps its own, separate public API — `LogosDelivery` only wires them up and
## drives the shared `new` / `start` / `stop` / `close` lifecycle.

{.push raises: [].}

import results, chronos, chronicles

# Each layer has a core module (type + new/start/stop) and an api/ folder whose
# modules each implement a differentiated set of operations, plus an events
# surface. The concentrator re-exports them so library consumers get the full
# surface from `import logos_delivery`. (The per-layer `events` modules share a
# stem, so they are imported under aliases.)

# Waku layer
import logos_delivery/waku/waku
export waku except
  beginPause, pauseTransport, pauseForKeepReceiving, resumeTransport,
  resumeFromKeepReceiving, resumeToKeepReceiving, isEdgePaused, isKeepReceivingPaused,
  isEdge
import
  logos_delivery/waku/api/[
    topics, relay, subscriptions, filter, lightpush, store, peer_manager, discovery,
    debug, health, ping,
  ]
export
  topics, relay, subscriptions, filter, lightpush, store, peer_manager, discovery,
  debug, health, ping
# Kernel event surface (`MessageSeenEvent`) plus the remaining waku health events.
import logos_delivery/api/events/kernel_events
export kernel_events
import logos_delivery/waku/api/events/health_events
export health_events
import logos_delivery/waku/api/events/node_events
export node_events

# Messaging layer
import logos_delivery/messaging/[messaging_client, messaging_client_lifecycle]
export messaging_client
import logos_delivery/messaging/api/[subscription, send, payload_size]
export subscription, send, payload_size
import logos_delivery/api/events/messaging_client_events
export messaging_client_events

import logos_delivery/api/logos_delivery_api
export logos_delivery_api
import logos_delivery/waku/api/capabilities
import logos_delivery/waku/factory/app_callbacks
import tools/confutils/cli_args
export cli_args
import logos_delivery/waku/node/health_monitor/online_monitor
import logos_delivery/api/conf/logos_delivery_conf
export logos_delivery_conf

logScope:
  topics = "logosdelivery"

const DefaultPauseDisconnectDelay* = chronos.minutes(1)
  ## How long a paused node keeps receiving before it disconnects.
  ## A host that comes back within it finds the node as it left it.

type
  LifecycleState* {.pure.} = enum
    Stopped
    Starting
    Running
    Paused
    Stopping
    Closed

  PauseAction {.pure.} = enum
    PauseSilent
    PauseKeepReceiving
    Resume

  PendingPauseOp = ref object
    action: PauseAction

  LogosDelivery* = ref object ## Entry point. Holds one instance of each API layer.
    waku*: Waku
    messagingClient*: MessagingClient
    state: LifecycleState
    lifecycleLock: AsyncLock
      ## Held for the whole of `start`, `stop`, `close`, `pause`, and `resume`.
    stopWaiters: int
      ## Non-zero while `stop` or `close` is waiting on or holding `lifecycleLock`.
    pauseDelayFut: Future[void]
      ## Pending delayed pause timer while waiting for `disconnectAfter`.
    pauseDelayGen: uint64
      ## Monotonic counter invalidating superseded delayed pause timers.
    activeResumeFut: Future[Result[void, string]]
      ## In-flight transport wake or resume cancelled by an opposing transition or stop.
    activeResumeAction: Opt[PauseAction]
      ## Transition action owning `activeResumeFut` while it is in flight.
    activeResumeCancelled: bool
      ## True when an opposing transition or `stop` cancelled `activeResumeFut`.
    pendingPauseOps: seq[PendingPauseOp]
      ## Active and queued immediate pause/resume operations in arrival order.
    pausedKeepReceiving: bool
      ## True while paused in `keepReceiving` mode with filter receiving active.
    pauseFlushed: bool
      ## True once the current paused state flushed and checkpointed persistence.

  StopHook* = proc(): Future[void] {.async: (raises: []), gcsafe.}

proc buildLogosDeliveryStack(
    kernelConf: KernelConf,
    messagingConf: Opt[MessagingConf],
    appCallbacks: AppCallbacks,
): Future[Result[LogosDelivery, string]] {.async.} =
  ## Mounts each layer iff its config object is given.
  if messagingConf.isSome():
    # Check before `Waku.new` so a config error opens no archive or RLN backend.
    messagingConf.get().checkServedBy(kernelConf.protocolsConf.capabilities()).isOkOr:
      return err("invalid messaging config: " & error)
  let waku = (await Waku.new(kernelConf, appCallbacks)).valueOr:
    return err("failed to create Waku: " & error)

  var messagingClient: MessagingClient
  if messagingConf.isSome():
    let created = MessagingClient.new(messagingConf.get(), waku)
    if created.isErr():
      # `Waku.new` already starts archive loops and the RLN backend.
      # noCancel: a cancelled rollback leaves them running.
      (await noCancel waku.close()).isOkOr:
        error "Failed to close Waku after a failed MessagingClient.new", error = error
      return err("failed to create MessagingClient: " & created.error)
    messagingClient = created.get()

  return ok(LogosDelivery(waku: waku, messagingClient: messagingClient))

proc applyMessagingFlags(self: NodeAppConf, messaging: var MessagingConf) =
  ## Sets each Messaging API flag the command line gives.
  if self.reliabilityEnabled.isSome():
    messaging.reliability = self.reliabilityEnabled.get()
  if self.anonymityLevel.isSome():
    messaging.anonymityLevel = self.anonymityLevel.get()

proc resolveCliConf*(conf: NodeAppConf): Result[LogosDeliveryConf, string] =
  ## CLI translation: `conf.messagingApi` mounts the messaging client above the
  ## kernel.
  let kernel = conf.kernel
  if not conf.messagingApi:
    if conf.hasMessagingFlags():
      return err("the Messaging API flags require --messaging-api")
    return LogosDeliveryConf.init(kernel)
  var messaging = MessagingConf()
  conf.applyMessagingFlags(messaging)
  return LogosDeliveryConf.init(kernel, messaging)

proc new*(
    T: type LogosDelivery, conf: NodeAppConf, appCallbacks: AppCallbacks = nil
): Future[Result[LogosDelivery, string]] {.async.} =
  ## CLI adapter: translates the logosdeliverynode config and builds the stack.
  let resolved = resolveCliConf(conf).valueOr:
    return err("failed to translate the configuration: " & error)
  return await LogosDelivery.new(resolved, appCallbacks)

proc new*(
    T: type LogosDelivery, conf: LogosDeliveryConf, appCallbacks: AppCallbacks = nil
): Future[Result[LogosDelivery, string]] {.async.} =
  ## Builds the stack from a resolved per-layer config; each layer is
  ## mounted iff its config is present.
  return
    await buildLogosDeliveryStack(conf.kernelConf, conf.messagingConf, appCallbacks)

proc new*(
    T: type LogosDelivery,
    conf: NodeCliConf,
    mode: LogosDeliveryMode,
    messaging = Opt.none(MessagingConf),
    appCallbacks: AppCallbacks = nil,
): Future[Result[LogosDelivery, string]] {.async.} =
  ## Messaging entry point (app dev). Start `conf` from `defaultApiNodeCliConf`;
  ## `mode` and `conf.preset` shape it. Without `messaging` the node takes
  ## `MessagingConf()`. Any other node: build a `LogosDeliveryConf`
  ## (`LogosDeliveryConf.init`) and pass it to `new(conf)`.
  let resolved = LogosDeliveryConf.init(conf, mode, messaging).valueOr:
    return err("failed to synthesize configuration: " & error)
  return await LogosDelivery.new(resolved, appCallbacks)

func lifecycleState*(self: LogosDelivery): LifecycleState =
  self.state

proc lifecycle(self: LogosDelivery): AsyncLock =
  ## Made on first use, so that a zero-initialised `LogosDelivery` is valid.
  if self.lifecycleLock.isNil():
    self.lifecycleLock = newAsyncLock()
  self.lifecycleLock

func isRunning*(self: LogosDelivery): bool =
  ## True while a layer still holds what `stop` releases.
  let transportUp =
    not self.waku.isNil() and (
      (not self.waku.node.isNil() and self.waku.node.started) or self.waku.isEdgePaused()
    )
  let messagingUp = not self.messagingClient.isNil() and self.messagingClient.started
  transportUp or messagingUp

proc cancelPendingPauseDelay(self: LogosDelivery) =
  self.pauseDelayGen.inc()
  if not self.pauseDelayFut.isNil():
    self.pauseDelayFut.cancelSoon()
    self.pauseDelayFut = nil

proc removePendingOp(self: LogosDelivery, op: PendingPauseOp) =
  let idx = self.pendingPauseOps.find(op)
  if idx >= 0:
    self.pendingPauseOps.delete(idx)

func pauseActionFor(keepReceiving: bool): PauseAction =
  if keepReceiving: PauseAction.PauseKeepReceiving else: PauseAction.PauseSilent

func latestPendingAction(self: LogosDelivery): Opt[PauseAction] =
  if self.pendingPauseOps.len > 0:
    return Opt.some(self.pendingPauseOps[^1].action)
  return Opt.none(PauseAction)

func isSuperseded(self: LogosDelivery, op: PendingPauseOp): bool =
  self.stopWaiters > 0 or
    (self.pendingPauseOps.len > 0 and self.pendingPauseOps[^1].action != op.action)

proc emitDelayedPauseFailed(
    self: LogosDelivery, delayed: Opt[Duration], message: string
) =
  if delayed.isNone():
    return
  let delayMs = delayed.get().milliseconds
  error "Failed to pause the node", error = message, disconnectAfterMs = delayMs
  EventNodeError.emit(
    self.waku.brokerCtx,
    NodeErrorKind.PauseFailed,
    message,
    @[("disconnectAfterMs", $delayMs)],
  )

proc executePause(
    self: LogosDelivery, keepReceiving = false, delayed = Opt.none(Duration)
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  if self.stopWaiters > 0 or
      self.state notin {LifecycleState.Running, LifecycleState.Paused}:
    return err("could not pause: node is not started")
  if not self.waku.isEdge():
    return err("could not pause: only an edge node can be paused")

  let op = PendingPauseOp(action: pauseActionFor(keepReceiving))
  self.pendingPauseOps.add(op)
  defer:
    self.removePendingOp(op)

  if not self.activeResumeFut.isNil() and not self.activeResumeFut.finished() and
      self.activeResumeAction != Opt.some(op.action):
    self.activeResumeCancelled = true
    self.activeResumeFut.cancelSoon()

  await self.lifecycle.acquire()
  defer:
    self.lifecycle.release2()

  if self.isSuperseded(op) or
      self.state notin {LifecycleState.Running, LifecycleState.Paused}:
    return err("could not pause: cancelled")
  if self.state == LifecycleState.Paused and self.pausedKeepReceiving == keepReceiving and
      self.pauseFlushed:
    return ok()

  var pauseRes = Result[void, string].ok()
  if not keepReceiving:
    if self.state == LifecycleState.Running or self.pausedKeepReceiving:
      # Reject new sends, kernel ops, and dials before the first await.
      # Pause RecvService first so no new MessageReceivedEvent fires.
      self.pauseFlushed = false
      if not self.messagingClient.isNil():
        self.messagingClient.markSendPaused()
      self.waku.beginPause()
      if not self.messagingClient.isNil():
        await noCancel self.messagingClient.pauseRecv()
      if not self.messagingClient.isNil():
        await noCancel self.messagingClient.pauseSend()

    pauseRes = await noCancel self.waku.pauseTransport()
    self.state = LifecycleState.Paused
    self.pausedKeepReceiving = false
    self.pauseFlushed = pauseRes.isOk()
  elif self.state == LifecycleState.Running:
    self.pauseFlushed = false
    if not self.messagingClient.isNil():
      self.messagingClient.markSendPaused()
    if not self.messagingClient.isNil():
      await noCancel self.messagingClient.pauseRecvLoops()
    if not self.messagingClient.isNil():
      await noCancel self.messagingClient.pauseSend()

    pauseRes = await noCancel self.waku.pauseForKeepReceiving()
    self.state = LifecycleState.Paused
    self.pausedKeepReceiving = true
    self.pauseFlushed = pauseRes.isOk()
  elif self.pausedKeepReceiving:
    pauseRes = await noCancel self.waku.pauseForKeepReceiving()
    self.state = LifecycleState.Paused
    self.pauseFlushed = pauseRes.isOk()
  else:
    self.pauseFlushed = false
    if not self.messagingClient.isNil():
      await noCancel self.messagingClient.enableLiveRecv()
    var wakeCompleted = false
    let wakeFut = self.waku.resumeToKeepReceiving()
    self.activeResumeCancelled = false
    self.activeResumeAction = Opt.some(PauseAction.PauseKeepReceiving)
    self.activeResumeFut = wakeFut
    defer:
      if self.activeResumeFut == wakeFut:
        self.activeResumeFut = nil
        self.activeResumeAction = Opt.none(PauseAction)
        self.activeResumeCancelled = false
      if not wakeCompleted:
        if not wakeFut.finished():
          await noCancel wakeFut.cancelAndWait()
        if not self.messagingClient.isNil():
          await noCancel self.messagingClient.pauseRecv()
        (await noCancel self.waku.pauseTransport()).isOkOr:
          debug "Rollback pause after failed keepReceiving wake failed", error = error

    let wakeRes =
      try:
        await wakeFut
      except CancelledError as exc:
        if self.activeResumeCancelled:
          return err("could not pause: cancelled")
        raise exc

    if self.waku.isKeepReceivingPaused():
      wakeCompleted = true
      self.state = LifecycleState.Paused
      self.pausedKeepReceiving = true
      self.pauseFlushed = wakeRes.isOk()
    pauseRes = wakeRes

  if self.isSuperseded(op):
    return err("could not pause: cancelled")
  pauseRes.isOkOr:
    let msg = "could not pause: " & error
    self.emitDelayedPauseFailed(delayed, msg)
    return err(msg)
  return ok()

proc runDelayedPause(
    self: LogosDelivery, delay: Duration, keepReceiving: bool, expectedGen: uint64
) {.async: (raises: [CancelledError]).} =
  try:
    await sleepAsync(delay)
  except CancelledError as exc:
    raise exc
  finally:
    if self.pauseDelayGen == expectedGen:
      self.pauseDelayFut = nil

  if self.stopWaiters > 0 or self.pauseDelayGen != expectedGen or
      self.state notin {LifecycleState.Running, LifecycleState.Paused}:
    return
  (await noCancel self.executePause(keepReceiving, Opt.some(delay))).isOkOr:
    debug "Delayed pause did not complete", error = error

proc pause*(
    self: LogosDelivery,
    disconnectAfter = DefaultPauseDisconnectDelay,
    keepReceiving = false,
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Tells an edge node that its host moved to the background.
  ## `disconnectAfter` is `DefaultPauseDisconnectDelay` by default.
  ## `keepReceiving` is false by default.
  ## With `keepReceiving == true`, keeps Switch and filter subscriptions active.
  ## Filter peers are pinged every 180 s on `CLOCK_BOOTTIME` while other loops stop.
  ## With `disconnectAfter == ZeroDuration`, waits until teardown and flush complete.
  ## If persistence flush fails, returns an error while leaving the node paused.
  ## With a positive delay, schedules teardown and returns immediately.
  ## If a delayed pause fails later, emits `EventNodeError` of kind `PauseFailed`.
  if self.waku.isNil():
    return err("Waku node is not initialized")
  if self.stopWaiters > 0 or
      self.state notin {LifecycleState.Running, LifecycleState.Paused}:
    return err("could not pause: node is not started")
  if not self.waku.isEdge():
    return err("could not pause: only an edge node can be paused")

  self.cancelPendingPauseDelay()

  if disconnectAfter > ZeroDuration:
    let target = pauseActionFor(keepReceiving)
    let latest = self.latestPendingAction()
    if latest == Opt.some(target) or (
      latest.isNone() and self.state == LifecycleState.Paused and
      self.pausedKeepReceiving == keepReceiving and self.pauseFlushed
    ):
      return ok()
    self.pauseDelayFut =
      self.runDelayedPause(disconnectAfter, keepReceiving, self.pauseDelayGen)
    return ok()

  return await self.executePause(keepReceiving)

proc resume*(
    self: LogosDelivery
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Ends a pause: restarts transport sockets, discovery, and upper-layer services.
  ## A no-op on a running node that is not paused.
  if self.waku.isNil():
    return err("Waku node is not initialized")
  if self.stopWaiters > 0 or
      self.state notin {LifecycleState.Running, LifecycleState.Paused}:
    return err("could not resume: node is not started")
  if not self.waku.isEdge():
    return ok()

  self.cancelPendingPauseDelay()

  let op = PendingPauseOp(action: PauseAction.Resume)
  self.pendingPauseOps.add(op)
  defer:
    self.removePendingOp(op)

  if not self.activeResumeFut.isNil() and not self.activeResumeFut.finished() and
      self.activeResumeAction != Opt.some(PauseAction.Resume):
    self.activeResumeCancelled = true
    self.activeResumeFut.cancelSoon()

  await self.lifecycle.acquire()
  defer:
    self.lifecycle.release2()

  if self.isSuperseded(op) or
      self.state notin {LifecycleState.Running, LifecycleState.Paused}:
    return err("could not resume: cancelled")
  if self.state == LifecycleState.Running:
    return ok()

  let wasKeepReceiving = self.pausedKeepReceiving
  var resumeCompleted = false
  self.pauseFlushed = false
  let resumeFut =
    if wasKeepReceiving:
      self.waku.resumeFromKeepReceiving()
    else:
      self.waku.resumeTransport()
  self.activeResumeCancelled = false
  self.activeResumeAction = Opt.some(PauseAction.Resume)
  self.activeResumeFut = resumeFut
  defer:
    if self.activeResumeFut == resumeFut:
      self.activeResumeFut = nil
      self.activeResumeAction = Opt.none(PauseAction)
      self.activeResumeCancelled = false
    if not resumeCompleted:
      if not resumeFut.finished():
        await noCancel resumeFut.cancelAndWait()
      if wasKeepReceiving:
        if not self.waku.isKeepReceivingPaused() and not self.waku.isEdgePaused():
          (await noCancel self.waku.pauseForKeepReceiving()).isOkOr:
            debug "Rollback keepReceiving pause after failed resume failed",
              error = error
      elif not self.waku.isEdgePaused():
        (await noCancel self.waku.pauseTransport()).isOkOr:
          debug "Rollback pause after failed resume failed", error = error

  let res =
    try:
      await resumeFut
    except CancelledError as exc:
      if self.activeResumeCancelled:
        return err("could not resume: cancelled")
      raise exc
  res.isOkOr:
    return err("could not resume: " & error)

  if self.isSuperseded(op):
    return err("could not resume: cancelled")

  if not self.messagingClient.isNil():
    self.messagingClient.resumeServices()
  self.state = LifecycleState.Running
  self.pausedKeepReceiving = false
  resumeCompleted = true
  return ok()

proc start*(self: LogosDelivery): Future[Result[void, string]] {.async.} =
  ## Starts each present layer bottom-up: transport, then messaging.
  ## Only a stopped node starts. A start on a running node is a no-op. A start
  ## during a start or a stop returns an error. A start that fails stops the
  ## layers. After a failed stop, a start returns an error until a stop
  ## succeeds. A start on a stopped node with a layer still up returns an
  ## error too.
  if self.waku.isNil():
    return err("Waku node is not initialized")

  case self.state
  of LifecycleState.Running:
    return ok()
  of LifecycleState.Paused:
    return err("cannot start while node is paused")
  of LifecycleState.Starting:
    return err("cannot start while a start is in progress")
  of LifecycleState.Stopping:
    # A failed stop also leaves this state.
    return err("cannot start before a stop completes")
  of LifecycleState.Closed:
    return err("cannot start a closed node")
  of LifecycleState.Stopped:
    # A layer can be up on a `Stopped` node: after a failed rollback, or when
    # the layer was started on its own.
    if self.isRunning():
      return err("cannot start a node with one layer already up")

  # A start does not wait for the lock.
  # On a stopped node, only a waiting stop or close holds it.
  if not self.lifecycle.tryAcquire():
    return err("cannot start while a stop is in progress")
  self.state = LifecycleState.Starting

  var startSucceeded = false
  defer:
    self.state = if startSucceeded: LifecycleState.Running else: LifecycleState.Stopped
    self.lifecycle.release2()

  # Waku.start stops the node when it fails after the node started.
  (await self.waku.start()).isOkOr:
    return err("failed to start Waku: " & error)

  defer:
    if not startSucceeded:
      # noCancel: a cancelled rollback leaves the node half stopped.
      if not self.messagingClient.isNil():
        await noCancel self.messagingClient.stop()
      (await noCancel self.waku.stop()).isOkOr:
        error "Failed to stop after a failed start", error = error

  if not self.messagingClient.isNil():
    self.messagingClient.start().isOkOr:
      return err("failed to start MessagingClient: " & error)

  self.pausedKeepReceiving = false
  self.pauseFlushed = false
  startSucceeded = true
  return ok()

proc stop*(
    self: LogosDelivery, beforeLayers: StopHook = nil
): Future[Result[void, string]] {.async.} =
  ## Stops in reverse order so higher layers drain before their dependencies.
  ## A stop during a start waits for the start to end, then stops. The layers
  ## are stopped only when one of them runs.
  ## `beforeLayers` runs under the lock, before the first layer stops, so a
  ## start that comes while it runs returns an error.
  self.stopWaiters.inc()
  self.cancelPendingPauseDelay()
  if not self.activeResumeFut.isNil() and not self.activeResumeFut.finished():
    self.activeResumeCancelled = true
    self.activeResumeFut.cancelSoon()
  defer:
    self.stopWaiters.dec()
  await self.lifecycle.acquire()
  if self.state == LifecycleState.Closed:
    self.lifecycle.release2()
    return ok()
  self.state = LifecycleState.Stopping
  self.pausedKeepReceiving = false
  self.pauseFlushed = false
  var stopSucceeded = false
  defer:
    # After a failed stop the transport can still be up. The state stays
    # `Stopping`, so that a start returns an error until a stop succeeds.
    if stopSucceeded:
      self.state = LifecycleState.Stopped
    self.lifecycle.release2()

  if not beforeLayers.isNil():
    await beforeLayers()

  # A stop of a stopped transport logs libp2p warnings.
  if self.isRunning():
    if not self.messagingClient.isNil():
      await self.messagingClient.stop()
    if not self.waku.isNil():
      (await self.waku.stop()).isOkOr:
        return err("failed to stop Waku: " & error)

  stopSucceeded = true
  return ok()

proc close*(
    self: LogosDelivery, beforeLayers: StopHook = nil
): Future[Result[void, string]] {.async.} =
  ## Stops any running layer and permanently closes Waku.
  ## Marks the node Closed even on failure or cancel, so close cannot be retried.
  ## A closed node cannot start again.
  self.stopWaiters.inc()
  self.cancelPendingPauseDelay()
  if not self.activeResumeFut.isNil() and not self.activeResumeFut.finished():
    self.activeResumeCancelled = true
    self.activeResumeFut.cancelSoon()
  defer:
    self.stopWaiters.dec()
  await self.lifecycle.acquire()
  if self.state == LifecycleState.Closed:
    self.lifecycle.release2()
    return ok()
  self.state = LifecycleState.Stopping
  self.pausedKeepReceiving = false
  self.pauseFlushed = false
  defer:
    self.state = LifecycleState.Closed
    self.lifecycle.release2()

  if not beforeLayers.isNil():
    await beforeLayers()

  if not self.messagingClient.isNil() and self.messagingClient.started:
    # noCancel: local service stop must finish so Waku.close always runs.
    await noCancel self.messagingClient.stop()
  if not self.waku.isNil():
    (await self.waku.close()).isOkOr:
      return err("failed to close Waku: " & error)

  return ok()

proc isOnline*(self: LogosDelivery): Future[Result[bool, string]] {.async.} =
  if self.waku.isNil():
    return err("Waku node is not initialized")
  return await self.waku.isOnline()

proc getConnectionStatus*(
    self: LogosDelivery
): Future[Result[ConnectionStatus, string]] {.async.} =
  if self.waku.isNil():
    return err("Waku node is not initialized")
  return await self.waku.getConnectionStatus()

proc ensureMessaging*(self: LogosDelivery): Result[void, string] =
  ## Fails if the node has no messaging client (a kernel-only node).
  if self.isNil() or self.messagingClient.isNil():
    return err("node has no messaging client (kernel-only node)")
  ok()

# Compile-time check that each concrete type satisfies its API concept.
static:
  doAssert Waku is KernelApi
  doAssert MessagingClient is MessagingApi
  doAssert LogosDelivery is LogosDeliveryApi
