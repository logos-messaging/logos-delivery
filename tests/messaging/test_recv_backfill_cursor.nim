{.used.}

## The backfill of a timestamp that has more messages than one Store page.

import std/[algorithm, importutils, sequtils, tables]
import chronos, results, testutils/unittests, stew/byteutils

import
  logos_delivery/messaging/delivery_service/recv_service/backfill {.all.},
  logos_delivery/messaging/delivery_service/recv_service/recv_service {.all.},
  logos_delivery/conf/messaging_conf,
  logos_delivery/waku/[waku_core, waku_store/common]

# The worker tests call `backfillFetchTopic` on a service that has no node.
privateAccess(RecvService)
privateAccess(BackfillState)
privateAccess(BackfillFetchOutcome)

const
  Base = 1_700_000_000_000_000_000'i64 ## 2023-11-14
  Hour = chronos.hours(1).nanos
  TestTopic: BackfillTopic = ("/waku/2/rs/3/0", "/backfill/1/cursor/proto")
  NoCursor = Opt.none(WakuMessageHash)

proc rowAt(timestamp: Timestamp, index: int): WakuMessageKeyValue =
  let message = WakuMessage(
    payload: ("msg-" & $index).toBytes(),
    contentTopic: TestTopic.contentTopic,
    timestamp: timestamp,
  )
  return WakuMessageKeyValue(
    messageHash: computeMessageHash(TestTopic.pubsubTopic, message),
    message: Opt.some(message),
    pubsubTopic: Opt.some(TestTopic.pubsubTopic),
  )

proc sortedByHash(rows: seq[WakuMessageKeyValue]): seq[WakuMessageKeyValue] =
  ## A Store gives the messages of one timestamp in the order of their hashes.
  return rows.sorted do(a, b: WakuMessageKeyValue) -> int:
    cmp(a.messageHash, b.messageHash)

proc payloads(rows: seq[WakuMessageKeyValue]): seq[string] =
  return rows.mapIt(string.fromBytes(it.message.get().payload))

proc page(
    rows: seq[WakuMessageKeyValue], hasMore = false
): Result[StoreQueryResponse, string] =
  let cursor =
    if hasMore and rows.len > 0:
      Opt.some(rows[^1].messageHash)
    else:
      Opt.none(WakuMessageHash)
  return
    ok(StoreQueryResponse(statusCode: 200, messages: rows, paginationCursor: cursor))

proc pageAfter(
    rows: seq[WakuMessageKeyValue], cursor: Opt[WakuMessageHash], pageSize: int
): Result[StoreQueryResponse, string] =
  ## One page of `rows`, from the row after the row that has the hash `cursor`.
  let first =
    if cursor.isSome():
      rows.mapIt(it.messageHash).find(cursor.get()) + 1
    else:
      0
  let last = min(first + pageSize, rows.len)
  return page(rows[first ..< last], hasMore = last < rows.len)

proc newWorkerService(
    start: Timestamp, liveSince: Timestamp, subscribedSince: Timestamp
): RecvService =
  let service = RecvService(backfill: BackfillState.init(MessagingConf()).get())
  service.backfill.live = true
  service.backfill.liveSince = liveSince
  service.backfill.subscribedSince[TestTopic] = subscribedSince
  service.backfill.records[TestTopic] =
    TopicRecord.init(start, TopicRecordState.Offline)
  return service

suite "Receive backfill cursor":
  asyncTest "backfill fetches a timestamp that has more messages than one page":
    let t0 = Base
    let t1 = Base + Hour
    var got: seq[string]
    let collect: BackfillDeliver = proc(
        pubsubTopic: PubsubTopic, message: WakuMessage
    ): bool =
      got.add(string.fromBytes(message.payload))
      return true
    proc fetchAll(query: BackfillQuery): Future[Result[int, string]] {.async.} =
      ## Fetches `[t0, t1)` page by page, and gives the number of queries.
      var next = PageStart(timestamp: t0)
      var queries = 0
      while next.timestamp < t1 and queries < 10:
        next = ?await fetchPage(TestTopic, next, t1, query, collect)
        inc queries
      return ok(queries)

    # Five messages have the timestamp `t0`, and two messages are later.
    # The Store gives two rows for each page.
    let five = toSeq(1 .. 5).mapIt(rowAt(t0, it)).sortedByHash()
    let later = @[rowAt(t0 + 1000, 6), rowAt(t0 + 2000, 7)]
    let stored = five & later
    var seen: seq[(Timestamp, Timestamp, Opt[WakuMessageHash])]
    let query: BackfillQuery = proc(
        request: StoreQueryRequest
    ): Future[Result[StoreQueryResponse, string]] {.async.} =
      let (start, stop) = (request.startTime.get(), request.endTime.get())
      seen.add((start, stop, request.paginationCursor))
      let inRange = stored.filterIt(
        it.message.get().timestamp >= start and it.message.get().timestamp < stop
      )
      return pageAfter(inRange, request.paginationCursor, 2)
    let allCount = await fetchAll(query)
    check:
      allCount == Result[int, string].ok(4)
      got == stored.payloads()
      # A query with a cursor asks for the timestamp of the cursor only.
      # The query after it starts 1 ns later, with no cursor.
      seen ==
        @[
          (t0, t1, NoCursor),
          (t0, t0 + 1, Opt.some(five[1].messageHash)),
          (t0, t0 + 1, Opt.some(five[3].messageHash)),
          (t0 + 1, t1, NoCursor),
        ]

    # A page gives no cursor if its rows are not in the order of the hashes.
    # It also gives no cursor if a row has a hash that is not the hash of its message.
    # The backfill delivers the page, and the next query starts 1 ns later.
    let two = @[rowAt(t0, 8), rowAt(t0, 9)].sortedByHash()
    var noHash = two
    noHash[1].messageHash = EmptyWakuMessageHash
    var wrongHash = two
    for b in wrongHash[1].messageHash.mitems:
      b = 0xff'u8
    # The first row has a hash that is below the hash of the second row.
    var wrongFirst = two
    wrongFirst[0].messageHash = default(WakuMessageHash)
    wrongFirst[0].messageHash[^1] = 1'u8
    for noCursorRows in [
      @[two[1], two[0]], @[two[0], two[0]], noHash, wrongHash, wrongFirst
    ]:
      let rows = noCursorRows
      got = @[]
      seen = @[]
      let noCursorPage: BackfillQuery = proc(
          request: StoreQueryRequest
      ): Future[Result[StoreQueryResponse, string]] {.async.} =
        seen.add(
          (request.startTime.get(), request.endTime.get(), request.paginationCursor)
        )
        if seen.len == 1:
          return ok(
            StoreQueryResponse(
              statusCode: 200,
              messages: rows,
              paginationCursor: Opt.some(two[1].messageHash),
            )
          )
        return page(@[])
      let noCursorCount = await fetchAll(noCursorPage)
      check:
        noCursorCount == Result[int, string].ok(2)
        got == rows.payloads()
        seen == @[(t0, t1, NoCursor), (t0 + 1, t1, NoCursor)]

    # A Store that does not read the cursor gives the first page again.
    # The rows are not after the cursor, so the page gives no cursor.
    got = @[]
    seen = @[]
    let sameAgain: BackfillQuery = proc(
        request: StoreQueryRequest
    ): Future[Result[StoreQueryResponse, string]] {.async.} =
      let start = request.startTime.get()
      seen.add((start, request.endTime.get(), request.paginationCursor))
      if start > t0:
        return page(@[])
      return page(two, hasMore = true)
    let sameAgainCount = await fetchAll(sameAgain)
    check:
      sameAgainCount == Result[int, string].ok(3)
      got == (two & two).payloads()
      seen ==
        @[
          (t0, t1, NoCursor),
          (t0, t0 + 1, Opt.some(two[1].messageHash)),
          (t0 + 1, t1, NoCursor),
        ]

  asyncTest "worker keeps cursor on transient errors and steps on permanent errors":
    # The gap ended two hours ago, so the worker does not wait for the archive.
    let start = getNowInNanosecondTime() - 2 * Hour
    let liveSince = start + Hour
    let rows = toSeq(1 .. 3).mapIt(rowAt(start, it)).sortedByHash()
    let gap = TopicRecord.init(start, TopicRecordState.Offline)
    let afterTimestamp = TopicRecord.init(start + 1, TopicRecordState.Offline)
    let withCursor = TopicRecord(
      timestamp: start, state: TopicRecordState.Offline, cursor: rows[1].messageHash
    )
    let secondRow = Opt.some(rows[1].messageHash)
    let lastPayload = rows[2 .. 2].payloads()[0]

    proc runQuery(
        seen: ref seq[(Timestamp, Timestamp, Opt[WakuMessageHash])],
        cursorErr = Opt.none(string),
        onCursor: proc() {.gcsafe, raises: [].} = nil,
    ): BackfillQuery =
      return proc(
          request: StoreQueryRequest
      ): Future[Result[StoreQueryResponse, string]] {.async.} =
        let queryStart = request.startTime.get()
        seen[].add((queryStart, request.endTime.get(), request.paginationCursor))
        if queryStart > start:
          return page(@[])
        if request.paginationCursor.isSome():
          if not onCursor.isNil():
            onCursor()
          if cursorErr.isSome():
            return err(cursorErr.get())
        return pageAfter(rows, request.paginationCursor, 2)

    # Normal cursor completion across pages reaches Online.
    block:
      var got: seq[string]
      let collect: BackfillDeliver = proc(
          pubsubTopic: PubsubTopic, message: WakuMessage
      ): bool =
        got.add(string.fromBytes(message.payload))
        return true
      let service = newWorkerService(start, liveSince, start)
      let seen = new seq[(Timestamp, Timestamp, Opt[WakuMessageHash])]
      let query = runQuery(seen)
      let stop = coveredFrom(
        liveSince, start, service.backfill.delayExtra.nanos,
        service.backfill.timestampVariance.nanos,
      )
      let first = await service.backfillFetchTopic(TestTopic, query, collect)
      check:
        first ==
          Result[BackfillFetchOutcome, string].ok(BackfillFetchOutcome(more: true))
        service.backfill.records.getOrDefault(TestTopic) == withCursor
      let second = await service.backfillFetchTopic(TestTopic, query, collect)
      check:
        second ==
          Result[BackfillFetchOutcome, string].ok(BackfillFetchOutcome(more: true))
        service.backfill.records.getOrDefault(TestTopic) == afterTimestamp
      let third = await service.backfillFetchTopic(TestTopic, query, collect)
      check:
        third == Result[BackfillFetchOutcome, string].ok(BackfillFetchOutcome())
        got == rows.payloads()
        seen[] ==
          @[
            (start, stop, NoCursor),
            (start, start + 1, secondRow),
            (start + 1, stop, NoCursor),
          ]
        service.backfill.records.getOrDefault(TestTopic).state == TopicRecordState.Online

    # Permanent error on a cursor query makes the worker step 1 ns.
    block:
      var got: seq[string]
      let collect: BackfillDeliver = proc(
          pubsubTopic: PubsubTopic, message: WakuMessage
      ): bool =
        got.add(string.fromBytes(message.payload))
        return true
      let service = newWorkerService(start, liveSince, start)
      let seen = new seq[(Timestamp, Timestamp, Opt[WakuMessageHash])]
      let query = runQuery(
        seen,
        cursorErr =
          Opt.some("BAD_RESPONSE: archive error: DRIVER_ERROR: cursor not found"),
      )
      let first = await service.backfillFetchTopic(TestTopic, query, collect)
      let stepped = await service.backfillFetchTopic(TestTopic, query, collect)
      check:
        first.isOk()
        stepped ==
          Result[BackfillFetchOutcome, string].ok(BackfillFetchOutcome(more: true))
        service.backfill.records.getOrDefault(TestTopic) == afterTimestamp
        seen[].mapIt(it[2]) == @[NoCursor, secondRow]
        lastPayload notin got

    # Transient errors on a cursor query keep the cursor for the next pass.
    for transientErr in [
      "STREAM_FAILURE: reset", "TOO_MANY_REQUESTS", "SERVICE_UNAVAILABLE",
      "PEER_DIAL_FAILURE: 127.0.0.1", "BAD_RESPONSE: store query timed out",
      "BAD_RESPONSE: no service store peer connected",
    ]:
      let service = newWorkerService(start, liveSince, start)
      let seen = new seq[(Timestamp, Timestamp, Opt[WakuMessageHash])]
      let query = runQuery(seen, cursorErr = Opt.some(transientErr))
      let acceptAll: BackfillDeliver = proc(
          pubsubTopic: PubsubTopic, message: WakuMessage
      ): bool =
        true
      let first = await service.backfillFetchTopic(TestTopic, query, acceptAll)
      let second = await service.backfillFetchTopic(TestTopic, query, acceptAll)
      check:
        first.isOk()
        second.isErr()
        service.backfill.records.getOrDefault(TestTopic) == withCursor

    # Delivery declined on a cursor query keeps the cursor for the next pass.
    block:
      let service = newWorkerService(start, liveSince, start)
      let seen = new seq[(Timestamp, Timestamp, Opt[WakuMessageHash])]
      let query = runQuery(seen)
      var allowDelivery = true
      let deliver: BackfillDeliver = proc(
          pubsubTopic: PubsubTopic, message: WakuMessage
      ): bool =
        allowDelivery
      let first = await service.backfillFetchTopic(TestTopic, query, deliver)
      allowDelivery = false
      let second = await service.backfillFetchTopic(TestTopic, query, deliver)
      check:
        first.isOk()
        second.isErr()
        second.errorOr("") == "delivery declined"
        service.backfill.records.getOrDefault(TestTopic) == withCursor

    # Going offline during a cursor query keeps the cursor even on a permanent error.
    block:
      let service = newWorkerService(start, liveSince, start)
      let seen = new seq[(Timestamp, Timestamp, Opt[WakuMessageHash])]
      let query = runQuery(
        seen,
        cursorErr =
          Opt.some("BAD_RESPONSE: archive error: DRIVER_ERROR: cursor not found"),
        onCursor = proc() {.gcsafe, raises: [].} =
          service.backfill.live = false,
      )
      let acceptAll: BackfillDeliver = proc(
          pubsubTopic: PubsubTopic, message: WakuMessage
      ): bool =
        true
      let first = await service.backfillFetchTopic(TestTopic, query, acceptAll)
      let second = await service.backfillFetchTopic(TestTopic, query, acceptAll)
      check:
        first.isOk()
        second.isErr()
        service.backfill.records.getOrDefault(TestTopic) == withCursor

    # A failed query with no cursor leaves the record as it is.
    block:
      let down: BackfillQuery = proc(
          request: StoreQueryRequest
      ): Future[Result[StoreQueryResponse, string]] {.async.} =
        return err("BAD_RESPONSE: archive error: DRIVER_ERROR: cursor not found")
      let acceptAll: BackfillDeliver = proc(
          pubsubTopic: PubsubTopic, message: WakuMessage
      ): bool =
        true
      let service = newWorkerService(start, liveSince, start)
      let res = await service.backfillFetchTopic(TestTopic, down, acceptAll)
      check:
        res.isErr()
        service.backfill.records.getOrDefault(TestTopic) == gap

    # A failed query with a cursor does not write the record of a topic that changed.
    for event in 0 .. 1:
      let service = newWorkerService(start, liveSince, start)
      let seen = new seq[(Timestamp, Timestamp, Opt[WakuMessageHash])]
      let query = runQuery(
        seen,
        cursorErr =
          Opt.some("BAD_RESPONSE: archive error: DRIVER_ERROR: cursor not found"),
        onCursor = proc() {.gcsafe, raises: [].} =
          if event == 0:
            service.backfill.records.del(TestTopic)
          else:
            service.stopping = true,
      )
      let acceptAll: BackfillDeliver = proc(
          pubsubTopic: PubsubTopic, message: WakuMessage
      ): bool =
        true
      let first = await service.backfillFetchTopic(TestTopic, query, acceptAll)
      let before = service.backfill.records.getOrDefault(TestTopic)
      let second = await service.backfillFetchTopic(TestTopic, query, acceptAll)
      check:
        first.isOk()
        second.isOk()
      if event == 0:
        check TestTopic notin service.backfill.records
      else:
        check service.backfill.records.getOrDefault(TestTopic) == before

  asyncTest "worker handles boundary timestamps and record persistence with a cursor":
    let acceptAll: BackfillDeliver = proc(
        pubsubTopic: PubsubTopic, message: WakuMessage
    ): bool =
      true
    let permanentErr: BackfillQuery = proc(
        request: StoreQueryRequest
    ): Future[Result[StoreQueryResponse, string]] {.async.} =
      return err("BAD_RESPONSE: archive error: DRIVER_ERROR: cursor not found")

    # Stepping 1 ns from `stop - 1` reaches `stop` and transitions to Online.
    block:
      let liveSince = getNowInNanosecondTime() - Hour
      let subscribedSince = liveSince - Hour
      let service = newWorkerService(subscribedSince, liveSince, subscribedSince)
      let stop = coveredFrom(
        liveSince, subscribedSince, service.backfill.delayExtra.nanos,
        service.backfill.timestampVariance.nanos,
      )
      let row = rowAt(stop - 1, 1)
      service.backfill.records[TestTopic] = TopicRecord(
        timestamp: stop - 1, state: TopicRecordState.Offline, cursor: row.messageHash
      )
      let res = await service.backfillFetchTopic(TestTopic, permanentErr, acceptAll)
      check:
        res == Result[BackfillFetchOutcome, string].ok(BackfillFetchOutcome())
        service.backfill.records.getOrDefault(TestTopic) ==
          TopicRecord.init(stop, TopicRecordState.Online)

    # Stepping 1 ns from `lastPartStart - 1` while the archive lags sets `readyAt`.
    block:
      let now = getNowInNanosecondTime()
      let liveSince = now
      let subscribedSince = now - Hour
      let service = newWorkerService(subscribedSince, liveSince, subscribedSince)
      let stop = coveredFrom(
        liveSince, subscribedSince, service.backfill.delayExtra.nanos,
        service.backfill.timestampVariance.nanos,
      )
      let restArchivedAt =
        stop + service.backfill.timestampVariance.nanos +
        service.backfill.archiveTime.nanos
      let lastPartStart = lastPartFrom(
        liveSince, subscribedSince, service.backfill.archiveTime.nanos,
        service.backfill.timestampVariance.nanos,
      )
      let row = rowAt(lastPartStart - 1, 2)
      service.backfill.records[TestTopic] = TopicRecord(
        timestamp: lastPartStart - 1,
        state: TopicRecordState.Offline,
        cursor: row.messageHash,
      )
      let res = await service.backfillFetchTopic(TestTopic, permanentErr, acceptAll)
      check:
        res ==
          Result[BackfillFetchOutcome, string].ok(
            BackfillFetchOutcome(readyAt: Opt.some(restArchivedAt))
          )
        service.backfill.records.getOrDefault(TestTopic) ==
          TopicRecord.init(lastPartStart, TopicRecordState.Offline)

    # An outage keeps the cursor of an `Offline` record, and disk storage steps 1 ns.
    let gap = TopicRecord.init(Base, TopicRecordState.Offline)
    let afterTimestamp = TopicRecord.init(Base + 1, TopicRecordState.Offline)
    let row = rowAt(Base, 3)
    var inPage = gap
    inPage.cursor = row.messageHash
    check:
      inPage.inOutage(Base + Hour) == inPage
      decodeTopicRecord(encodeTopicRecord(TestTopic, inPage)) ==
        Result[(BackfillTopic, TopicRecord), string].ok((TestTopic, afterTimestamp))
      decodeTopicRecord(encodeTopicRecord(TestTopic, gap)) ==
        Result[(BackfillTopic, TopicRecord), string].ok((TestTopic, gap))
