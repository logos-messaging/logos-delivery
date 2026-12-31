{.used.}

## The backfill of a timestamp that has more messages than one Store page.

import std/[algorithm, importutils, sequtils, tables]
import chronos, results, testutils/unittests
import stew/byteutils

import logos_delivery/messaging/delivery_service/recv_service/backfill {.all.}
import logos_delivery/messaging/delivery_service/recv_service/recv_service {.all.}
import logos_delivery/conf/messaging_conf
import logos_delivery/waku/[waku_core, waku_store/common]

# The worker test calls `backfillFetchTopic` on a service that has no node.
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
    check (await fetchAll(query)) == Result[int, string].ok(4)
    check got == stored.payloads()
    # A query with a cursor asks for the timestamp of the cursor only.
    # The query after it starts 1 ns later, with no cursor.
    check seen ==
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
      check (await fetchAll(noCursorPage)) == Result[int, string].ok(2)
      check got == rows.payloads()
      check seen == @[(t0, t1, NoCursor), (t0 + 1, t1, NoCursor)]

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
    check (await fetchAll(sameAgain)) == Result[int, string].ok(3)
    check got == (two & two).payloads()
    check seen ==
      @[
        (t0, t1, NoCursor),
        (t0, t0 + 1, Opt.some(two[1].messageHash)),
        (t0 + 1, t1, NoCursor),
      ]

    # The worker keeps the cursor in the topic record between two queries.
    # The gap ended two hours ago, so the worker does not wait for the archive.
    let start = getNowInNanosecondTime() - 2 * Hour
    let rows = toSeq(1 .. 3).mapIt(rowAt(start, it)).sortedByHash()
    let gap = TopicRecord.init(start, TopicRecordState.Offline)
    let afterTimestamp = TopicRecord.init(start + 1, TopicRecordState.Offline)
    var service: RecvService
    proc newService() =
      service = RecvService(backfill: BackfillState.init(MessagingConf()).get())
      service.backfill.live = true
      service.backfill.liveSince = start + Hour
      service.backfill.subscribedSince[TestTopic] = start
      service.backfill.records[TestTopic] = gap

    var cursorFails = false
    var beforeCursorAnswer: proc() {.gcsafe, raises: [].}
    let workerQuery: BackfillQuery = proc(
        request: StoreQueryRequest
    ): Future[Result[StoreQueryResponse, string]] {.async.} =
      let queryStart = request.startTime.get()
      seen.add((queryStart, request.endTime.get(), request.paginationCursor))
      if queryStart > start:
        return page(@[])
      if request.paginationCursor.isSome():
        if not beforeCursorAnswer.isNil():
          beforeCursorAnswer()
        if cursorFails:
          return err("cursor not found")
      return pageAfter(rows, request.paginationCursor, 2)
    proc fetch(): Future[Result[BackfillFetchOutcome, string]] =
      service.backfillFetchTopic(TestTopic, workerQuery, collect)

    proc cursors(): seq[Opt[WakuMessageHash]] =
      return seen.mapIt(it[2])

    let secondRow = Opt.some(rows[1].messageHash)
    let lastPayload = rows[2 .. 2].payloads()[0]

    newService()
    seen = @[]
    got = @[]
    let first = await fetch()
    check first.isOk() and first.get().more
    check service.backfill.records[TestTopic].cursor == rows[1].messageHash
    let second = await fetch()
    check second.isOk() and second.get().more
    check service.backfill.records[TestTopic] == afterTimestamp
    check (await fetch()).isOk()
    check got == rows.payloads()
    check cursors() == @[NoCursor, secondRow, NoCursor]
    check (seen[1][0], seen[1][1]) == (start, start + 1)
    check seen[2][0] == start + 1
    check service.backfill.records[TestTopic].state == TopicRecordState.Online
    # A failed query with a cursor makes the worker step 1 ns.
    # The app does not get the last row.
    newService()
    seen = @[]
    got = @[]
    cursorFails = true
    check (await fetch()).isOk()
    let stepped = await fetch()
    check stepped.isOk() and stepped.get().more
    check service.backfill.records[TestTopic] == afterTimestamp
    check cursors() == @[NoCursor, secondRow]
    check lastPayload notin got
    # A failed query with no cursor leaves the record as it is.
    let down: BackfillQuery = proc(
        request: StoreQueryRequest
    ): Future[Result[StoreQueryResponse, string]] {.async.} =
      return err("peer gone")
    newService()
    check (await service.backfillFetchTopic(TestTopic, down, collect)).isErr()
    check service.backfill.records[TestTopic] == gap
    # A failed query with a cursor does not write the record of a topic that changed.
    for event in 0 .. 1:
      newService()
      check (await fetch()).isOk()
      let before = service.backfill.records[TestTopic]
      beforeCursorAnswer = proc() {.gcsafe, raises: [].} =
        if event == 0:
          service.backfill.records.del(TestTopic)
        else:
          service.stopping = true
      check (await fetch()).isOk()
      if event == 0:
        check TestTopic notin service.backfill.records
      else:
        check service.backfill.records[TestTopic] == before
    # An outage keeps the cursor of an `Offline` record.
    var inPage = gap
    inPage.cursor = rows[1].messageHash
    check inPage.inOutage(start + Hour) == inPage
    # The stored record has no cursor and starts 1 ns later.
    # So a restart delivers no page of this timestamp again.
    check decodeTopicRecord(encodeTopicRecord(TestTopic, inPage)) ==
      Result[(BackfillTopic, TopicRecord), string].ok((TestTopic, afterTimestamp))
    check decodeTopicRecord(encodeTopicRecord(TestTopic, gap)) ==
      Result[(BackfillTopic, TopicRecord), string].ok((TestTopic, gap))
