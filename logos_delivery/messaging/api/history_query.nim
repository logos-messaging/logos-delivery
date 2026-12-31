## Messaging layer API: history query operations.
{.push raises: [].}

import std/[algorithm, unicode], chronos, results
import
  logos_delivery/api/types,
  logos_delivery/messaging/messaging_client,
  logos_delivery/waku/[waku_core, common/paging, waku_store/common],
  logos_delivery/waku/api/[store, subscriptions]

const
  HistoryPageSize*: uint64 = DefaultPageSize
  MaxHistoryQueryDays* = 30
  MaxHistoryQueryRange*: Timestamp = chronos.days(MaxHistoryQueryDays).nanos
  MaxStatelessScanPagesPerWindow = 16

func cmpRow(
    tsA: Timestamp, hashA: WakuMessageHash, tsB: Timestamp, hashB: WakuMessageHash
): int =
  if tsA < tsB:
    return -1
  if tsA > tsB:
    return 1
  return cmp(hashA, hashB)

func isPastCursor(ts: Timestamp, hash: WakuMessageHash, cursor: HistoryCursor): bool =
  return cmpRow(ts, hash, cursor.timestamp, cursor.messageHash) > 0

func validateHistoryQuery(
    contentTopic: ContentTopic, timeRange: TimeRange, cursor: Opt[HistoryCursor]
): Result[void, string] =
  if contentTopic.len == 0:
    return err("contentTopic must not be empty")
  if validateUtf8(contentTopic) != -1:
    return err("contentTopic is not valid UTF-8")
  if timeRange.startTime < 0:
    return err("startTime must not be negative")
  if timeRange.endTime <= timeRange.startTime:
    return err("endTime must be after startTime")
  # Overflow-safe check for `endTime - startTime > MaxHistoryQueryRange`.
  if timeRange.startTime <= Timestamp.high - MaxHistoryQueryRange and
      timeRange.endTime > timeRange.startTime + MaxHistoryQueryRange:
    return err("time range exceeds " & $MaxHistoryQueryDays & " days")
  if cursor.isSome():
    let c = cursor.get()
    if c.timestamp < 0:
      return err("cursor timestamp must not be negative")
    if c.messageHash == EmptyWakuMessageHash:
      return err("cursor messageHash must not be empty")
  return ok()

func validateHistoryWindowRows(
    pubsubTopic: PubsubTopic,
    contentTopic: ContentTopic,
    windowStart, windowEnd: Timestamp,
    stepCursor: Opt[HistoryCursor],
    wireCursor: Opt[WakuMessageHash],
    maxRows: int,
    resp: StoreQueryResponse,
): Result[seq[HistoryMessage], string] =
  if resp.messages.len > maxRows:
    return err("store returned more messages than requested")

  var rows = newSeqOfCap[HistoryMessage](resp.messages.len)
  var lastTs = windowStart
  var lastHash = EmptyWakuMessageHash
  for item in resp.messages:
    if item.messageHash == EmptyWakuMessageHash:
      return err("store row with empty message hash")
    if item.pubsubTopic != Opt.some(pubsubTopic):
      return err("store row pubsub topic mismatch")
    let msg = item.message.valueOr:
      return err("store row without a message")
    if msg.contentTopic != contentTopic:
      return err("store row content topic mismatch")
    if msg.timestamp < windowStart or msg.timestamp >= windowEnd:
      return err("store row outside requested time range")
    if computeMessageHash(pubsubTopic, msg) != item.messageHash:
      return err("store row message hash mismatch")
    if rows.len > 0 and cmpRow(msg.timestamp, item.messageHash, lastTs, lastHash) <= 0:
      return err("store rows out of order")
    if stepCursor.isSome() and
        not isPastCursor(msg.timestamp, item.messageHash, stepCursor.get()):
      return err("store row not past cursor")
    lastTs = msg.timestamp
    lastHash = item.messageHash
    rows.add(HistoryMessage(messageHash: item.messageHash, message: msg))

  if resp.paginationCursor.isSome():
    let nextHash = resp.paginationCursor.get()
    if rows.len == 0:
      return err("store page is empty but claims more")
    if nextHash == EmptyWakuMessageHash:
      return err("store returned empty cursor")
    if wireCursor.isSome() and nextHash == wireCursor.get():
      return err("store cursor did not advance")
    if resp.messages.len == maxRows and nextHash != rows[^1].messageHash:
      return err("store cursor does not match last row")
    for i in 0 ..< rows.len - 1:
      if rows[i].messageHash == nextHash:
        return err("store cursor points to earlier row")

  return ok(rows)

proc runTrackedStoreQuery(
    self: MessagingClient,
    req: StoreQueryRequest,
    stopEpoch: uint64,
    shards: seq[PubsubTopic],
): Future[Result[StoreQueryResponse, string]] {.async.} =
  ?self.checkApiAvailability()
  if self.historyStopEpoch != stopEpoch:
    return err("node is not started")

  let rpcFut = self.waku.storeQueryToAny(req, self.historyQueryTimeout, shards)
  self.activeHistoryQueries.add(rpcFut)
  defer:
    let idx = self.activeHistoryQueries.find(rpcFut)
    if idx >= 0:
      self.activeHistoryQueries.delete(idx)

  let respRes =
    try:
      await rpcFut
    except CancelledError as exc:
      if not rpcFut.finished():
        await noCancel rpcFut.cancelAndWait()
      if not self.started or self.historyStopEpoch != stopEpoch:
        return err("node is not started")
      raise exc

  ?self.checkApiAvailability()
  if self.historyStopEpoch != stopEpoch:
    return err("node is not started")
  let resp = respRes.valueOr:
    return err("store query failed: " & error)
  return ok(resp)

func nextScanBatchLimit(
    needed, replayedAtScanStart: uint64,
    hasScanCursor, hasWireCursor, prevShortPage, prevZeroProgress: bool,
): uint64 =
  # Escalate after a short or zero-progress page, and budget for replayed ties.
  if prevShortPage or prevZeroProgress:
    return MaxPageSize
  if hasScanCursor and not hasWireCursor:
    return min(MaxPageSize, needed + replayedAtScanStart)
  return needed

proc queryHistoryShardWindow(
    self: MessagingClient,
    pubsubTopic: PubsubTopic,
    contentTopic: ContentTopic,
    windowStart, windowEnd: Timestamp,
    activeCursor: Opt[HistoryCursor],
    remaining: uint64,
    stopEpoch: uint64,
): Future[Result[tuple[rows: seq[HistoryMessage], hasMore: bool], string]] {.async.} =
  var shardRows: seq[HistoryMessage]
  var scanStart = windowStart
  var scanCursor = activeCursor
  var stepCursor = Opt.none(HistoryCursor)
  var wireCursor = Opt.none(WakuMessageHash)
  var replayedAtScanStart = 1'u64
  var prevShortPage = false
  var prevZeroProgress = false
  var pages = 0

  while shardRows.len < int(remaining):
    if pages >= MaxStatelessScanPagesPerWindow:
      return err("store query exceeded stateless scan page limit")
    let needed = remaining - uint64(shardRows.len)
    let batchLimit = nextScanBatchLimit(
      needed,
      replayedAtScanStart,
      scanCursor.isSome(),
      wireCursor.isSome(),
      prevShortPage,
      prevZeroProgress,
    )
    let req = StoreQueryRequest(
      includeData: true,
      pubsubTopic: Opt.some(pubsubTopic),
      contentTopics: @[contentTopic],
      startTime: Opt.some(scanStart),
      endTime: Opt.some(windowEnd),
      paginationCursor: wireCursor,
      paginationForward: PagingDirection.FORWARD,
      paginationLimit: Opt.some(batchLimit),
    )

    let resp = ?await self.runTrackedStoreQuery(req, stopEpoch, @[pubsubTopic])
    let validatedRows = ?validateHistoryWindowRows(
      pubsubTopic,
      contentTopic,
      scanStart,
      windowEnd,
      stepCursor,
      wireCursor,
      int(batchLimit),
      resp,
    )
    inc pages

    var added = 0
    for i, row in validatedRows:
      if scanCursor.isNone() or
          isPastCursor(row.message.timestamp, row.messageHash, scanCursor.get()):
        shardRows.add(row)
        inc added
        if shardRows.len >= int(remaining):
          let hasMore = i + 1 < validatedRows.len or resp.paginationCursor.isSome()
          return ok((rows: shardRows, hasMore: hasMore))

    if resp.paginationCursor.isNone():
      break
    prevShortPage = validatedRows.len < int(batchLimit)
    prevZeroProgress = added == 0
    let edge = validatedRows[^1]
    let edgeCursor =
      HistoryCursor(timestamp: edge.message.timestamp, messageHash: edge.messageHash)
    if edge.message.timestamp > scanStart:
      # Re-anchor by startTime so peer shuffles stay stateless across timestamps.
      var ties = 0'u64
      for row in validatedRows:
        if row.message.timestamp == edge.message.timestamp:
          inc ties
      scanStart = edge.message.timestamp
      scanCursor = Opt.some(edgeCursor)
      replayedAtScanStart = max(1'u64, ties)
      stepCursor = Opt.none(HistoryCursor)
      wireCursor = Opt.none(WakuMessageHash)
    else:
      # Use wireCursor only while stepping through rows sharing scanStart.
      stepCursor = Opt.some(edgeCursor)
      wireCursor = Opt.some(edge.messageHash)

  return ok((rows: shardRows, hasMore: false))

proc queryHistoryWindow(
    self: MessagingClient,
    shards: seq[PubsubTopic],
    contentTopic: ContentTopic,
    windowStart, windowEnd: Timestamp,
    activeCursor: Opt[HistoryCursor],
    remaining: uint64,
    stopEpoch: uint64,
): Future[Result[tuple[rows: seq[HistoryMessage], hasMore: bool], string]] {.async.} =
  if shards.len == 1:
    return await self.queryHistoryShardWindow(
      shards[0],
      contentTopic,
      windowStart,
      windowEnd,
      activeCursor,
      remaining,
      stopEpoch,
    )

  var merged: seq[HistoryMessage]
  var anyShardHasMore = false
  for shard in shards:
    let page = ?await self.queryHistoryShardWindow(
      shard, contentTopic, windowStart, windowEnd, activeCursor, remaining, stopEpoch
    )
    merged.add(page.rows)
    anyShardHasMore = anyShardHasMore or page.hasMore

  merged.sort do(a, b: HistoryMessage) -> int:
    cmpRow(a.message.timestamp, a.messageHash, b.message.timestamp, b.messageHash)

  if merged.len > int(remaining):
    anyShardHasMore = true
    merged.setLen(int(remaining))
  return ok((rows: merged, hasMore: anyShardHasMore))

proc queryHistory*(
    self: MessagingClient,
    contentTopic: ContentTopic,
    timeRange: TimeRange,
    cursor = Opt.none(HistoryCursor),
): Future[Result[HistoryPage, string]] {.async.} =
  ## Fetches one oldest-first page of up to `HistoryPageSize` messages.
  ## Starts past `cursor` (`none` by default) when resuming a previous page.
  ## Queries Store directly without Mix and requires no active subscription.
  ?self.checkApiAvailability()
  ?validateHistoryQuery(contentTopic, timeRange, cursor)

  let shards = ?self.waku.resolveContentTopicShards(contentTopic)
  var rangeStart = timeRange.startTime
  var activeCursor = Opt.none(HistoryCursor)
  if cursor.isSome():
    let c = cursor.get()
    if c.timestamp >= timeRange.endTime:
      return ok(HistoryPage(messages: @[], cursor: Opt.none(HistoryCursor)))
    if c.timestamp >= timeRange.startTime:
      rangeStart = c.timestamp
      activeCursor = cursor

  let stopEpoch = self.historyStopEpoch
  var messages: seq[HistoryMessage]

  while rangeStart < timeRange.endTime and messages.len < int(HistoryPageSize):
    let windowEnd =
      if rangeStart <= Timestamp.high - MaxQueryTimeRange:
        min(timeRange.endTime, rangeStart + MaxQueryTimeRange)
      else:
        timeRange.endTime
    let remaining = HistoryPageSize - uint64(messages.len)
    let page = ?await self.queryHistoryWindow(
      shards, contentTopic, rangeStart, windowEnd, activeCursor, remaining, stopEpoch
    )
    messages.add(page.rows)
    if page.hasMore:
      let nextCursor = HistoryCursor(
        timestamp: messages[^1].message.timestamp, messageHash: messages[^1].messageHash
      )
      return ok(HistoryPage(messages: messages, cursor: Opt.some(nextCursor)))

    rangeStart = windowEnd
    activeCursor = Opt.none(HistoryCursor)

    if messages.len >= int(HistoryPageSize) and rangeStart < timeRange.endTime:
      let nextCursor = HistoryCursor(
        timestamp: messages[^1].message.timestamp, messageHash: messages[^1].messageHash
      )
      return ok(HistoryPage(messages: messages, cursor: Opt.some(nextCursor)))

  return ok(HistoryPage(messages: messages, cursor: Opt.none(HistoryCursor)))
