## Public facade and main driver types for the persistency library.
##
## ``Persistency`` is the per-root coordinator; one instance owns one
## directory and any number of named jobs. ``Job`` is the per-job handle:
## one tenant, one DB file, one worker thread, one BrokerContext.
##
## ## Two ways to drive a job
##
## **By Job ref** — capture the handle from `openJob` and call methods on
## it. Cheapest, no map lookup per call:
##
## ```nim
## let p = Persistency.new("/var/lib/wakustore").get()
## let j = p.openJob("alpha").get()
## await j.persistPut("msg", k, payload)
## let v = await j.get("msg", k)
## ```
##
## **By job id string** — useful when the caller doesn't want to thread
## the ``Job`` ref around (config-driven services, RPC dispatchers). The
## Job must still have been opened previously; the string-form procs look
## it up in `Persistency.jobs`:
##
## ```nim
## discard p.openJob("alpha")
## await p.persistPut("alpha", "msg", k, payload)   # logs and resolves if not open
## let v = await p.get("alpha", "msg", k)           # Result, peJobNotFound if missing
## ```
##
## ## Drain semantics
##
## Writes return a ``Future[void]`` that resolves once the PersistEvent
## has been pushed onto the worker thread's channel — **not** once the
## SQL has run. The listener is still fire-and-forget on the SQL side, so
## a read issued immediately after an awaited write is still racy by
## design in v1. To bridge the race:
##   * write with ``putAcked`` or ``deleteAcked``, which resolve only after
##     the storage thread has applied the write, or
##   * poll ``exists`` until it returns true, or
##   * yield with ``await sleepAsync(...)``.

{.push raises: [].}

import std/[atomics, os, sequtils, strutils, tables]
import chronos, chronicles, results
import brokers/[event_broker, request_broker, broker_context]
import ./[types, keys, payload, backend_comm, backend_thread]

export types, keys, payload

logScope:
  topics = "persistency"

const DefaultStoragePath* = "./data"

const InMemoryStoragePath* = ":memory:"
  ## Pass as ``rootDir`` to keep every job in a private in-memory SQLite
  ## database (one per job worker; nothing touches the filesystem).
  ## State is lost when the job closes. Intended for tests.

# ── Driver types ────────────────────────────────────────────────────────

type
  Job* = ref object
    ## Per-job handle. Owns its BrokerContext and the worker thread that
    ## services it. Created and torn down via `Persistency.openJob` /
    ## `Persistency.closeJob`.
    id*: string
    context*: BrokerContext
    runtime: JobRuntime ## internal — managed by openJob/closeJob
    running*: bool
    nextFlushSeq: uint64
    emittedWrites: uint64
    flushLock: AsyncLock

  Persistency* = ref object
    ## Per-root coordinator. One Persistency instance manages a directory
    ## of per-job SQLite files at ``rootDir/<jobId>.db``.
    ##
    ## ``GetPersistency`` RequestBroker will give access to the active
    ## instance of the current node.
    ## Owner must close it properly (``Persistency.close``) to stop all jobs and
    ## free the threads.
    rootDir*: string
    jobs*: Table[string, Job]

# ── Instance access broker ──────────────────────────────────────────────
#
# The owner of a Persistency instance (the Waku node) provides it under
# its BrokerContext; consumers on the same context (e.g. the messaging
# layer) resolve it without holding a reference to the owner. Sync and
# same-thread: the provider returns the ref directly, no copies or
# marshalling. One instance per owner — nothing is process-global.

RequestBroker(sync):
  proc GetPersistency(): Result[Persistency, string]

# ── Lifecycle ───────────────────────────────────────────────────────────

proc dbPathFor(p: Persistency, jobId: string): string =
  if p.rootDir == InMemoryStoragePath:
    return InMemoryStoragePath
  p.rootDir / (jobId & ".db")

proc new*(T: type Persistency, rootDir: string): Result[T, PersistencyError] =
  ## Build a Persistency instance for ``rootDir``. Validates ``rootDir``
  ## but does **not** create it — directory materialisation is deferred
  ## to the first ``openJob`` call. Semantics:
  ##
  ## * If ``rootDir`` is empty, returns ``peInvalidArgument``.
  ## * If ``rootDir`` exists and is a directory, accept it.
  ## * If ``rootDir`` exists but is not a directory, returns
  ##   ``peInvalidArgument``.
  ## * If ``rootDir`` does not exist, walk up the parent chain: the first
  ##   existing ancestor must be a directory; otherwise returns
  ##   ``peInvalidArgument``. This catches "obviously broken" paths early
  ##   without actually touching the filesystem.
  if rootDir == InMemoryStoragePath:
    return ok(T(rootDir: rootDir, jobs: initTable[string, Job]()))
  if rootDir.len == 0:
    return err(persistencyErr(peInvalidArgument, "rootDir is empty"))
  if fileExists(rootDir) and not dirExists(rootDir):
    return err(
      persistencyErr(
        peInvalidArgument, "rootDir exists and is not a directory: " & rootDir
      )
    )
  if not dirExists(rootDir):
    var parent = parentDir(rootDir)
    while parent.len > 0 and not dirExists(parent):
      if fileExists(parent):
        return err(
          persistencyErr(
            peInvalidArgument,
            "rootDir ancestor exists and is not a directory: " & parent,
          )
        )
      parent = parentDir(parent)
  return ok(T(rootDir: rootDir, jobs: initTable[string, Job]()))

proc ensureRootDir(p: Persistency): Result[void, PersistencyError] =
  ## Materialise ``rootDir`` on demand. Idempotent; called from
  ## ``openJob`` so an unused Persistency leaves no directory behind.
  if p.rootDir == InMemoryStoragePath:
    return ok()
  if dirExists(p.rootDir):
    return ok()
  try:
    createDir(p.rootDir)
  except OSError, IOError:
    return
      err(persistencyErr(peBackend, "createDir failed: " & getCurrentExceptionMsg()))
  return ok()

proc openJob*(p: Persistency, jobId: string): Result[Job, PersistencyError] =
  ## Open-or-create a job under this Persistency.
  ##
  ## * If the job is already open in this process, the existing ``Job``
  ##   ref is returned (idempotent).
  ## * Otherwise ``rootDir`` is materialised on demand (created with
  ##   missing parents on first use; no-op on subsequent calls), a worker
  ##   thread is spawned, and the SQLite file at
  ##   ``<rootDir>/<jobId>.db`` is opened. If the file does not exist it
  ##   is created and the schema initialised; if it already exists it is
  ##   reopened in place and its data is preserved.
  let existing = p.jobs.getOrDefault(jobId, nil)
  if existing != nil:
    return ok(existing)

  ?p.ensureRootDir()

  let ctx = NewBrokerContext()
  let rt = ?startStorageThread(ctx, dbPathFor(p, jobId))
  let job =
    Job(id: jobId, context: ctx, runtime: rt, running: true, flushLock: newAsyncLock())
  p.jobs[jobId] = job
  return ok(job)

proc closeJob*(p: Persistency, jobId: string) =
  ## Stop the worker, join its thread, and forget the job. No-op if the
  ## job isn't open.
  let job = p.jobs.getOrDefault(jobId, nil)
  if job == nil:
    return
  stopStorageThread(job.runtime)
  job.runtime = nil
  job.running = false
  p.jobs.del(jobId)

proc close*(p: Persistency) =
  ## Close every open job. Idempotent.
  var ids: seq[string]
  for id in p.jobs.keys:
    ids.add(id)
  for id in ids:
    p.closeJob(id)

proc dropJob*(p: Persistency, jobId: string) =
  ## Close the job if open, then delete its DB file (plus -wal / -shm
  ## sidecars). Best-effort: a missing file is not an error.
  p.closeJob(jobId)
  if p.rootDir == InMemoryStoragePath:
    return
  let path = dbPathFor(p, jobId)
  for suffix in ["", "-wal", "-shm"]:
    try:
      removeFile(path & suffix)
    except OSError, IOError:
      discard

# ── String lookup ───────────────────────────────────────────────────────

proc job*(p: Persistency, jobId: string): Result[Job, PersistencyError] =
  ## Look up an already-open job. Returns ``peJobNotFound`` if no such
  ## job has been opened (``openJob`` first).
  let j = p.jobs.getOrDefault(jobId, nil)
  if j != nil:
    return ok(j)
  else:
    return err(persistencyErr(peJobNotFound, "no open job with id: " & jobId))

proc `[]`*(p: Persistency, jobId: string): Job {.raises: [KeyError].} =
  ## Subscript sugar for `job` — raises ``KeyError`` if the job isn't
  ## open. Prefer `job(p, id)` when you want a typed error.
  p.jobs[jobId]

proc hasJob*(p: Persistency, jobId: string): bool {.inline.} =
  p.jobs.hasKey(jobId)

# ── Writes (fire-and-forget) — Job form ─────────────────────────────────

proc persist*(t: Job, ops: seq[TxOp]): Future[void] {.async.} =
  ## Emit a batched persist event. The handler treats >1 ops as a single
  ## BEGIN IMMEDIATE/COMMIT transaction (see backend_sqlite.applyOps).
  if ops.len > 0:
    t.emittedWrites.inc()
  PersistEvent.emit(t.context, PersistEvent(ops: ops))

proc persist*(t: Job, op: TxOp): Future[void] {.async.} =
  await persist(t, @[op])

proc persistPut*(
    t: Job, category: string, key: Key, payload: seq[byte]
): Future[void] {.async.} =
  await persist(t, TxOp(category: category, key: key, kind: txPut, payload: payload))

proc persistDelete*(t: Job, category: string, key: Key): Future[void] {.async.} =
  await persist(t, TxOp(category: category, key: key, kind: txDelete))

proc persistDeletePrefix*(
    t: Job, category: string, prefix: Key
): Future[void] {.async.} =
  await persist(t, TxOp(category: category, key: prefix, kind: txDeletePrefix))

proc persistEncoded*[T](
    t: Job, category: string, key: Key, value: T
): Future[void] {.async.} =
  ## Convenience: encode `value` via `toPayload` and put it. Use the raw
  ## `persistPut(..., seq[byte])` form when you already have bytes
  ## (e.g. an externally-produced CBOR blob).
  await persistPut(t, category, key, toPayload(value))

# ── Writes (fire-and-forget) — string-lookup form ───────────────────────
#
# These look up the Job by id and dispatch. If the job isn't open we log
# a warning and drop the write — consistent with the fire-and-forget
# contract; the caller has no return channel to inspect.

proc jobOrWarn(p: Persistency, jobId: string): Job =
  ## Lookup helper for the fire-and-forget write paths. Returns nil and
  ## logs a warning if the job isn't open. Isolated as a non-generic proc
  ## so chronicles' `warn` macro expands cleanly (it doesn't, when called
  ## from inside a generic proc's body).
  let job = p.jobs.getOrDefault(jobId, nil)
  if job.isNil():
    warn "persistency: write dropped, job not open", jobId
  return job

template withJobOrWarn(p: Persistency, jobId: string, j, body: untyped) =
  let `j` = p.jobOrWarn(jobId)
  if not `j`.isNil():
    body

proc persist*(p: Persistency, jobId: string, ops: seq[TxOp]): Future[void] {.async.} =
  let j = p.jobOrWarn(jobId)
  if not j.isNil():
    await j.persist(ops)

proc persist*(p: Persistency, jobId: string, op: TxOp): Future[void] {.async.} =
  await p.persist(jobId, @[op])

proc persistPut*(
    p: Persistency, jobId: string, category: string, key: Key, payload: seq[byte]
): Future[void] {.async.} =
  let j = p.jobOrWarn(jobId)
  if not j.isNil():
    await j.persistPut(category, key, payload)

proc persistDelete*(
    p: Persistency, jobId: string, category: string, key: Key
): Future[void] {.async.} =
  let j = p.jobOrWarn(jobId)
  if not j.isNil():
    await j.persistDelete(category, key)

proc persistDeletePrefix*(
    p: Persistency, jobId: string, category: string, prefix: Key
): Future[void] {.async.} =
  let j = p.jobOrWarn(jobId)
  if not j.isNil():
    await j.persistDeletePrefix(category, prefix)

proc persistEncoded*[T](
    p: Persistency, jobId: string, category: string, key: Key, value: T
): Future[void] {.async.} =
  let j = p.jobOrWarn(jobId)
  if not j.isNil():
    await j.persistEncoded(category, key, value)

# ── Reads (async, typed errors) — Job form ──────────────────────────────

template liftErr(s: string): PersistencyError =
  decodeErr(s)

proc get*(
    t: Job, category: string, key: Key
): Future[Result[Opt[seq[byte]], PersistencyError]] {.async.} =
  let r = (await KvGet.request(t.context, category, key)).valueOr:
    return err(liftErr(error))
  return ok(r.value)

proc exists*(
    t: Job, category: string, key: Key
): Future[Result[bool, PersistencyError]] {.async.} =
  let r = (await KvExists.request(t.context, category, key)).valueOr:
    return err(liftErr(error))
  return ok(r.value)

proc scan*(
    t: Job, category: string, range: KeyRange, reverse = false
): Future[Result[seq[KvRow], PersistencyError]] {.async.} =
  let r = (await KvScan.request(t.context, category, range, reverse)).valueOr:
    return err(liftErr(error))
  return ok(r.rows)

proc scanPrefix*(
    t: Job, category: string, prefix: Key, reverse = false
): Future[Result[seq[KvRow], PersistencyError]] {.async.} =
  let rng = prefixRange(prefix)
  let r = (await KvScan.request(t.context, category, rng, reverse)).valueOr:
    return err(liftErr(error))
  return ok(r.rows)

proc count*(
    t: Job, category: string, range: KeyRange
): Future[Result[int, PersistencyError]] {.async.} =
  let r = (await KvCount.request(t.context, category, range)).valueOr:
    return err(liftErr(error))
  return ok(r.n)

proc deleteAcked*(
    t: Job, category: string, key: Key
): Future[Result[bool, PersistencyError]] {.async.} =
  ## Goes through the read path so the caller learns whether a row was
  ## actually removed.
  let r = (await KvDelete.request(t.context, category, key)).valueOr:
    return err(liftErr(error))
  return ok(r.existed)

proc putAcked*(
    t: Job, category: string, key: Key, payload: seq[byte]
): Future[Result[bool, PersistencyError]] {.async.} =
  ## Writes the row and resolves once the storage thread has committed it,
  ## so a read issued afterwards sees it. Returns true if a row with the same
  ## key was replaced.
  let r = (await KvPut.request(t.context, category, key, payload)).valueOr:
    return err(liftErr(error))
  return ok(r.replaced)

proc flush*(t: Job): Future[Result[void, PersistencyError]] {.async.} =
  ## Waits until every prior PersistEvent on this job commits and checkpoints WAL.
  if t.isNil() or not t.running or t.runtime.isNil() or t.runtime.arg.isNil():
    return ok()
  await t.flushLock.acquire()
  defer:
    t.flushLock.release2()
  if not t.running or t.runtime.isNil() or t.runtime.arg.isNil():
    return err(persistencyErr(peClosed, "job is closed"))
  t.nextFlushSeq.inc()
  let targetSeq = t.nextFlushSeq
  let expectedWrites = t.emittedWrites
  let sentinel = PersistEvent(flushSeq: targetSeq, expectedWrites: expectedWrites)
  PersistEvent.emit(t.context, sentinel)
  let deadline = Moment.now() + chronos.seconds(5)
  var nextEmit = Moment.now() + chronos.milliseconds(200)
  while true:
    if not t.running or t.runtime.isNil() or t.runtime.arg.isNil():
      return err(persistencyErr(peClosed, "job is closed"))
    if t.runtime.arg.flushedSeq.load(moAcquire) >= targetSeq:
      return ok()
    if t.runtime.arg.flushFailedSeq.load(moAcquire) >= targetSeq:
      if t.runtime.arg.flushWriteFailed.load(moAcquire):
        return err(persistencyErr(peBackend, "queued persistence write failed"))
      return err(persistencyErr(peBackend, "WAL checkpoint failed"))
    let now = Moment.now()
    if now >= deadline:
      return err(persistencyErr(peTimeout, "flush timed out"))
    if now >= nextEmit:
      # Re-emit in case a momentary MT ring burst dropped the flush sentinel.
      PersistEvent.emit(t.context, sentinel)
      nextEmit = now + chronos.milliseconds(200)
    await sleepAsync(chronos.milliseconds(1))

proc flush*(p: Persistency): Future[Result[void, PersistencyError]] {.async.} =
  ## Flushes every currently open job in parallel so no SQLite writes stay queued.
  if p.isNil():
    return ok()
  let openJobs = toSeq(p.jobs.values)
  if openJobs.len == 0:
    return ok()
  var futs = newSeqOfCap[Future[Result[void, PersistencyError]]](openJobs.len)
  for j in openJobs:
    futs.add(j.flush())
  try:
    await allFutures(futs)
  except CancelledError as exc:
    for fut in futs:
      if not fut.finished():
        fut.cancelSoon()
    await noCancel allFutures(futs)
    raise exc
  var errors: seq[string]
  for i, fut in futs:
    if fut.failed():
      errors.add(openJobs[i].id & ": " & fut.error.msg)
    elif fut.cancelled():
      errors.add(openJobs[i].id & ": flush cancelled")
    else:
      let r = fut.read()
      if r.isErr():
        errors.add(openJobs[i].id & ": " & r.error().msg)
  if errors.len > 0:
    return err(persistencyErr(peBackend, errors.join("; ")))
  return ok()

# ── Reads (async, typed errors) — string-lookup form ────────────────────

proc get*(
    p: Persistency, jobId: string, category: string, key: Key
): Future[Result[Opt[seq[byte]], PersistencyError]] {.async.} =
  let j = ?p.job(jobId)
  return await j.get(category, key)

proc exists*(
    p: Persistency, jobId: string, category: string, key: Key
): Future[Result[bool, PersistencyError]] {.async.} =
  let j = ?p.job(jobId)
  return await j.exists(category, key)

proc scan*(
    p: Persistency, jobId: string, category: string, range: KeyRange, reverse = false
): Future[Result[seq[KvRow], PersistencyError]] {.async.} =
  let j = ?p.job(jobId)
  return await j.scan(category, range, reverse)

proc scanPrefix*(
    p: Persistency, jobId: string, category: string, prefix: Key, reverse = false
): Future[Result[seq[KvRow], PersistencyError]] {.async.} =
  let j = ?p.job(jobId)
  return await j.scanPrefix(category, prefix, reverse)

proc count*(
    p: Persistency, jobId: string, category: string, range: KeyRange
): Future[Result[int, PersistencyError]] {.async.} =
  let j = ?p.job(jobId)
  return await j.count(category, range)

proc deleteAcked*(
    p: Persistency, jobId: string, category: string, key: Key
): Future[Result[bool, PersistencyError]] {.async.} =
  let j = ?p.job(jobId)
  return await j.deleteAcked(category, key)

proc putAcked*(
    p: Persistency, jobId: string, category: string, key: Key, payload: seq[byte]
): Future[Result[bool, PersistencyError]] {.async.} =
  let j = ?p.job(jobId)
  return await j.putAcked(category, key, payload)

{.pop.}
