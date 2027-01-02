## Internal per-job storage thread.
##
## Exposes two operations to ``persistency.nim``:
##   * ``startStorageThread(ctx, dbPath)`` — spawn one worker, block until
##     it signals ready (or error). Returns a ``JobRuntime``.
##   * ``stopStorageThread(rt)`` — signal shutdown, join, free.
##
## The worker:
##   1. installs the supplied BrokerContext on its threadvar
##   2. opens the SQLite backend (creating the file + schema if absent)
##   3. registers the PersistEvent listener and the 6 RequestBroker
##      providers under that context
##   4. runs the chronos event loop until shutdown is signalled
##   5. clears providers + listeners, closes the backend, then closes the
##      thread's chronos dispatcher (see `releaseThreadDispatcher`)
##
## The arg struct lives in shared memory (``allocShared0``). The dbPath is
## carried as a shared cstring buffer rather than a Nim string to avoid
## refc ref-count traffic across threads. The arg is freed by
## ``stopStorageThread`` after ``joinThread`` returns.

import std/[os, locks]
import std/atomics # std/concurrency/atomics is the same module in Nim 2.2
import chronos, chronos/threadsync, chronicles, results
import brokers/[event_broker, request_broker, broker_context]
import
  brokers/internal/mt_broker_common # teardownBrokerThread, closeThreadDispatcherSelector
import ./[types, backend_comm, backend_sqlite]

export broker_context, backend_comm

logScope:
  topics = "persistency thread"

type
  ReadyState {.pure.} = enum
    Pending = 0
    Ready = 1
    Error = 2

  StorageThreadArg = object
    ctx: BrokerContext
    dbPath: cstring ## allocShared0'd; freed in closeJob
    dbPathLen: int ## bytes including the trailing NUL
    stopSignal: ThreadSignalPtr
      ## Fired by `stopStorageThread`. The worker closes it after its wait, so
      ## its fd leaves the selector of the worker. Nil once closed.
    stopLock: Lock ## Keeps `fireSync` and `close` of `stopSignal` apart.
    readyFlag: Atomic[int] ## values from ReadyState
    flushedSeq*: Atomic[uint64]
      ## Highest `PersistEvent.flushSeq` committed and WAL-checkpointed by the worker.
    flushFailedSeq*: Atomic[uint64]
      ## Highest `PersistEvent.flushSeq` whose write or WAL checkpoint failed.
    flushWriteFailed*: Atomic[bool]
      ## True once any fire-and-forget `PersistEvent.applyOps` failed on this job.
    errBuf: array[256, char] ## last error message, NUL-terminated

  StorageThread = Thread[ptr StorageThreadArg]

# ── arg helpers ─────────────────────────────────────────────────────────

proc allocArg(ctx: BrokerContext, dbPath: string): ptr StorageThreadArg =
  let arg = cast[ptr StorageThreadArg](allocShared0(sizeof(StorageThreadArg)))
  arg.ctx = ctx
  initLock(arg.stopLock)
  arg.dbPathLen = dbPath.len + 1
  arg.dbPath = cast[cstring](allocShared0(arg.dbPathLen))
  if dbPath.len > 0:
    copyMem(arg.dbPath, unsafeAddr dbPath[0], dbPath.len)
  return arg

proc freeArg(a: ptr StorageThreadArg) =
  if a.isNil():
    return
  if a.dbPath != nil:
    deallocShared(a.dbPath)
  deinitLock(a.stopLock)
  deallocShared(a)

proc recordErr(a: ptr StorageThreadArg, msg: string) =
  let n = min(msg.len, a.errBuf.len - 1)
  for i in 0 ..< n:
    a.errBuf[i] = msg[i]
  a.errBuf[n] = '\0'
  a.readyFlag.store(int(ReadyState.Error), moRelease)

proc errMsg(a: ptr StorageThreadArg): string =
  $cast[cstring](a.errBuf[0].addr)

# ── provider closures ───────────────────────────────────────────────────

proc encode(e: PersistencyError): string =
  encodeErr(e)

template unwrapErr(r: untyped): string =
  ## Disambiguates Result's `error` accessor from chronicles' `error` macro
  ## by binding through an explicitly-typed local before stringifying.
  block:
    let pe: PersistencyError = r.error()
    encode(pe)

proc registerProviders(
    backend: KvBackend, arg: ptr StorageThreadArg
): Result[void, string] =
  let ctx = arg.ctx
  ## Wires the 6 RequestBroker providers + the PersistEvent listener.
  ## All closures capture `backend` by reference (it lives for the entire
  ## thread lifetime).

  proc onGet(category: string, key: Key): Future[Result[KvGet, string]] {.async.} =
    let r = backend.getOne(category, key)
    if r.isErr:
      return err(unwrapErr(r))
    return ok(KvGet(value: r.get()))

  proc onExists(
      category: string, key: Key
  ): Future[Result[KvExists, string]] {.async.} =
    let r = backend.existsOne(category, key)
    if r.isErr:
      return err(unwrapErr(r))
    return ok(KvExists(value: r.get()))

  proc onScan(
      category: string, range: KeyRange, reverse: bool
  ): Future[Result[KvScan, string]] {.async.} =
    let r = backend.scanRange(category, range, reverse)
    if r.isErr:
      return err(unwrapErr(r))
    return ok(KvScan(rows: r.get()))

  proc onCount(
      category: string, range: KeyRange
  ): Future[Result[KvCount, string]] {.async.} =
    let r = backend.countRange(category, range)
    if r.isErr:
      return err(unwrapErr(r))
    return ok(KvCount(n: r.get()))

  proc onDelete(
      category: string, key: Key
  ): Future[Result[KvDelete, string]] {.async.} =
    let r = backend.deleteOne(category, key)
    if r.isErr:
      return err(unwrapErr(r))
    return ok(KvDelete(existed: r.get()))

  proc onPut(
      category: string, key: Key, payload: seq[byte]
  ): Future[Result[KvPut, string]] {.async.} =
    let existed = backend.existsOne(category, key)
    if existed.isErr:
      return err(unwrapErr(existed))
    let r = backend.applyOps(
      [TxOp(category: category, key: key, kind: txPut, payload: payload)]
    )
    if r.isErr:
      return err(unwrapErr(r))
    return ok(KvPut(replaced: existed.get()))

  # PersistEvent listener: log on failure and keep flush failing on dropped writes.
  var hasWriteError = false
  var receivedWrites: uint64 = 0
  proc onPersist(ev: PersistEvent): Future[void] {.async: (raises: []).} =
    if ev.ops.len > 0:
      receivedWrites.inc()
      let r = backend.applyOps(ev.ops)
      if r.isErr:
        let pe: PersistencyError = r.error()
        hasWriteError = true
        error "PersistEvent applyOps failed",
          error = pe.msg, kind = $pe.kind, opCount = ev.ops.len
    if ev.flushSeq != 0:
      if ev.expectedWrites > receivedWrites:
        hasWriteError = true
        error "PersistEvent dropped before flush",
          expected = ev.expectedWrites, received = receivedWrites
      let ck = backend.checkpoint()
      if ck.isErr:
        let pe: PersistencyError = ck.error()
        debug "PersistEvent checkpoint failed", error = pe.msg, kind = $pe.kind
      if hasWriteError or ck.isErr:
        if hasWriteError:
          arg.flushWriteFailed.store(true, moRelease)
        if ev.flushSeq > arg.flushFailedSeq.load(moAcquire):
          arg.flushFailedSeq.store(ev.flushSeq, moRelease)
      elif ev.flushSeq > arg.flushedSeq.load(moAcquire):
        arg.flushedSeq.store(ev.flushSeq, moRelease)

  KvGet.setProvider(ctx, onGet).isOkOr:
    return err("KvGet.setProvider: " & error)

  let existsRes = KvExists.setProvider(ctx, onExists)
  if existsRes.isErr:
    return err("KvExists.setProvider: " & existsRes.error())

  let scanRes = KvScan.setProvider(ctx, onScan)
  if scanRes.isErr:
    return err("KvScan.setProvider: " & scanRes.error())

  let countRes = KvCount.setProvider(ctx, onCount)
  if countRes.isErr:
    return err("KvCount.setProvider: " & countRes.error())

  let delRes = KvDelete.setProvider(ctx, onDelete)
  if delRes.isErr:
    return err("KvDelete.setProvider: " & delRes.error())

  let putRes = KvPut.setProvider(ctx, onPut)
  if putRes.isErr:
    return err("KvPut.setProvider: " & putRes.error())

  let listenRes = PersistEvent.listen(ctx, onPersist)
  if listenRes.isErr:
    return err("PersistEvent.listen: " & listenRes.error())

  return ok()

# ── thread proc ─────────────────────────────────────────────────────────

proc releaseThreadDispatcher() =
  ## chronos never closes a thread's dispatcher: its selector (epoll / kqueue)
  ## and its wake-up fd (eventfd / socketpair) would leak once per job.
  ## `teardownBrokerThread` must come first: it stops the broker dispatch loop
  ## and closes the broker signal, whose fd is still registered with the
  ## dispatcher, and `closeThreadDispatcher` asserts an empty selector. Its own
  ## `onThreadDestruction` hook, which runs later, is then a no-op.
  teardownBrokerThread()
  when declared(closeThreadDispatcher):
    # chronos after v4.4.1 (status-im/nim-chronos#614): closes the selector
    # and the wake-up fd.
    let diagnostic = closeThreadDispatcher()
    if diagnostic.isSome():
      error "storage thread dispatcher did not close cleanly", err = diagnostic.get()
  else:
    # Released chronos has no wake-up fd, only the selector to close.
    closeThreadDispatcherSelector()

proc storageThreadMain(arg: ptr StorageThreadArg) {.thread.} =
  ## Worker thread entrypoint. Errors during setup are surfaced via
  ## arg.errBuf + readyFlag=ReadyState.Error; the spawning thread checks both.

  setThreadBrokerContext(arg.ctx)
  var backend: KvBackend = nil
  var persistListening = false
  defer:
    # Shut down PersistEvent while backend and dispatcher are live.
    # teardownBrokerThread then retires and frees all Kv* broker rings/slabs.
    if persistListening:
      try:
        waitFor PersistEvent.shutdown(arg.ctx)
      except CatchableError as e:
        error "PersistEvent shutdown failed", error = e.msg
    releaseThreadDispatcher()
    if not backend.isNil():
      backend.close()

  let path = $arg.dbPath

  let backendRes =
    try:
      openBackend(path)
    except CatchableError as e:
      arg.recordErr("openBackend raised: " & e.msg)
      return
  if backendRes.isErr:
    arg.recordErr("openBackend: " & backendRes.error.msg)
    return
  backend = backendRes.get()

  let regRes =
    try:
      registerProviders(backend, arg)
    except CatchableError as e:
      arg.recordErr("registerProviders raised: " & e.msg)
      return
  if regRes.isErr:
    arg.recordErr(regRes.error)
    return
  persistListening = true

  arg.readyFlag.store(int(ReadyState.Ready), moRelease)

  try:
    waitFor arg.stopSignal.wait()
  except CatchableError as e:
    error "storage thread loop crashed", err = e.msg

  # `wait` registered the fd of the signal in the selector of this thread, and
  # `closeThreadDispatcher` needs that selector empty. Only `close` on this
  # thread unregisters the fd. The lock keeps a late `fireSync` of the owner
  # away from the closed signal.
  withLock arg.stopLock:
    arg.stopSignal.close().isOkOr:
      error "Failed to close the stop signal of the storage thread", err = error
    arg.stopSignal = nil

# ── lifecycle ───────────────────────────────────────────────────────────

type JobRuntime* = ref object
  ## Opaque per-job runtime owned by `persistency.nim`. Holds the typed
  ## Thread handle + shared arg pointer so closeJob can shut the worker
  ## down. Created by `startStorageThread` and torn down by
  ## `stopStorageThread`.
  arg*: ptr StorageThreadArg
  thread*: StorageThread

proc startStorageThread*(
    ctx: BrokerContext, dbPath: string
): Result[JobRuntime, PersistencyError] =
  ## Spawn a storage worker for one job. Blocks until the worker either
  ## signals ready (returns the runtime) or signals error (joins, frees,
  ## returns peBackend with the worker's error message).
  let arg = allocArg(ctx, dbPath)
  arg.stopSignal = ThreadSignalPtr.new().valueOr:
    freeArg(arg)
    return err(persistencyErr(peBackend, "ThreadSignalPtr.new: " & error))
  arg.readyFlag.store(int(ReadyState.Pending), moRelease)

  var rt = JobRuntime(arg: arg)
  try:
    createThread(rt.thread, storageThreadMain, arg)
  except ResourceExhaustedError as e:
    discard arg.stopSignal.close()
    freeArg(arg)
    return err(persistencyErr(peBackend, "createThread: " & e.msg))

  # Spin-wait for ready or error. The thread does its setup synchronously
  # before signaling, so this is bounded by SQLite open time.
  while true:
    let s = arg.readyFlag.load(moAcquire)
    if s == int(ReadyState.Ready):
      return ok(rt)
    if s == int(ReadyState.Error):
      let msg = errMsg(arg)
      joinThread(rt.thread)
      discard arg.stopSignal.close()
      freeArg(arg)
      return err(persistencyErr(peBackend, msg))
    sleep(1)

proc stopStorageThread*(rt: JobRuntime) =
  ## Signal shutdown, join the worker, free the shared arg. Idempotent in
  ## the sense that it tolerates a nil arg (already stopped).
  if rt == nil or rt.arg == nil:
    return
  withLock rt.arg.stopLock:
    if not rt.arg.stopSignal.isNil():
      rt.arg.stopSignal.fireSync().isOkOr:
        error "Failed to signal the storage thread to stop", err = error
  joinThread(rt.thread)
  freeArg(rt.arg)
  rt.arg = nil
