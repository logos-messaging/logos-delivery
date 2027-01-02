## Messaging layer API: history query operations.
{.push raises: [].}

import
  std/[algorithm, sets, unicode],
  chronos,
  chronicles,
  results,
  stew/[byteutils, endians2]
import
  logos_delivery/api/types,
  logos_delivery/messaging/messaging_client,
  logos_delivery/waku/[waku_core, common/paging, waku_store/common],
  logos_delivery/waku/api/[store, subscriptions]

logScope:
  topics = "messaging history"

type ShardPage = tuple[rows: seq[HistoryMessage], hasMore: bool]

const
  HistoryPageSize*: uint64 = DefaultPageSize
  MaxQueryMessageHashes* = int(MaxPageSize)
  MaxHistoryQueryHours = MaxQueryTimeRange div chronos.hours(1).nanos
  PositionSize = sizeof(uint64) + sizeof(WakuMessageHash) + 1

func cmpRow(
    tsA: Timestamp, hashA: WakuMessageHash, tsB: Timestamp, hashB: WakuMessageHash
): int =
  if tsA < tsB:
    return -1
  if tsA > tsB:
    return 1
  return cmp(hashA, hashB)

func cmpRow(a, b: HistoryMessage): int =
  return cmpRow(a.message.timestamp, a.messageHash, b.message.timestamp, b.messageHash)

func isPastCursor(ts: Timestamp, hash: WakuMessageHash, cursor: HistoryPosition): bool =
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
  # Overflow-safe check for `endTime - startTime > MaxQueryTimeRange`.
  if timeRange.startTime <= Timestamp.high - MaxQueryTimeRange and
      timeRange.endTime > timeRange.startTime + MaxQueryTimeRange:
    return err("time range exceeds the maximum hours: " & $MaxHistoryQueryHours)
  if cursor.isSome():
    var anyPosition = false
    var anyPending = false
    for position in cursor.get().positions:
      if position.timestamp < 0:
        return err("cursor timestamp must not be negative")
      if position.messageHash != EmptyWakuMessageHash:
        anyPosition = true
      elif position.timestamp != 0:
        return err("cursor position has a time and no message hash")
      if position.done:
        anyPosition = true
      else:
        anyPending = true
    if not anyPosition:
      return err("cursor must not be empty")
    if not anyPending:
      return err("cursor has no remaining shards")
  return ok()

func to0xHex*(cursor: HistoryCursor): string =
  ## The text form of `cursor`, for an API that passes the cursor as a string.
  var bytes = newSeqOfCap[byte](cursor.positions.len * PositionSize)
  for position in cursor.positions:
    bytes.add(toBytesBE(cast[uint64](position.timestamp)))
    bytes.add(position.messageHash)
    bytes.add(if position.done: 1'u8 else: 0'u8)
  return byteutils.to0xHex(bytes)

func hexToHistoryCursor*(text: string): Result[HistoryCursor, string] =
  ## Reads the text that `to0xHex` gives.
  let bytes =
    try:
      hexToSeqByte(text)
    except ValueError:
      return err("cursor is not hex")
  if bytes.len == 0 or bytes.len mod PositionSize != 0:
    return err("cursor has a wrong length")
  var cursor: HistoryCursor
  for first in countup(0, bytes.len - 1, PositionSize):
    var position: HistoryPosition
    position.timestamp = cast[Timestamp](uint64.fromBytesBE(
      bytes.toOpenArray(first, first + sizeof(uint64) - 1)
    ))
    position.messageHash =
      fromBytes(bytes.toOpenArray(first + sizeof(uint64), first + PositionSize - 2))
    case bytes[first + PositionSize - 1]
    of 0'u8:
      position.done = false
    of 1'u8:
      position.done = true
    else:
      return err("cursor has an invalid done flag")
    cursor.positions.add(position)
  return ok(cursor)

func validateHistoryWindowRows(
    pubsubTopic: PubsubTopic,
    contentTopic: ContentTopic,
    windowStart, windowEnd: Timestamp,
    stepCursor: Opt[HistoryPosition],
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
      return err("store row message hash mismatch at timestamp: " & $msg.timestamp)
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

proc queryHistoryShardWindow(
    self: MessagingClient,
    pubsubTopic: PubsubTopic,
    contentTopic: ContentTopic,
    timeRange: TimeRange,
    position: HistoryPosition,
    stopEpoch: uint64,
): Future[Result[ShardPage, string]] {.async.} =
  ## One Store query for one shard, for the rows after `position`.
  let wireCursor =
    if position.messageHash == EmptyWakuMessageHash:
      Opt.none(WakuMessageHash)
    else:
      Opt.some(position.messageHash)
  let req = StoreQueryRequest(
    includeData: true,
    pubsubTopic: Opt.some(pubsubTopic),
    contentTopics: @[contentTopic],
    startTime: Opt.some(timeRange.startTime),
    endTime: Opt.some(timeRange.endTime),
    paginationCursor: wireCursor,
    paginationForward: PagingDirection.FORWARD,
    paginationLimit: Opt.some(HistoryPageSize),
  )
  let resp = ?await self.runTrackedStoreQuery(req, stopEpoch, @[pubsubTopic])
  let stepCursor =
    if wireCursor.isSome():
      Opt.some(position)
    else:
      Opt.none(HistoryPosition)
  let rows = ?validateHistoryWindowRows(
    pubsubTopic,
    contentTopic,
    timeRange.startTime,
    timeRange.endTime,
    stepCursor,
    wireCursor,
    int(HistoryPageSize),
    resp,
  )
  return ok((rows: rows, hasMore: resp.paginationCursor.isSome()))

proc queryHistoryWindow(
    self: MessagingClient,
    shards: seq[PubsubTopic],
    contentTopic: ContentTopic,
    timeRange: TimeRange,
    positions: seq[HistoryPosition],
    stopEpoch: uint64,
): Future[Result[HistoryPage, string]] {.async.} =
  ## One Store query for each remaining shard, and one page from all of them.
  # The queries start together, so the call ends after one query timeout at most.
  var queriedShards = newSeqOfCap[int](shards.len)
  var queries = newSeqOfCap[Future[Result[ShardPage, string]]](shards.len)
  for i, shard in shards:
    if positions[i].done:
      continue
    queriedShards.add(i)
    queries.add(
      self.queryHistoryShardWindow(
        shard, contentTopic, timeRange, positions[i], stopEpoch
      )
    )
  try:
    await allFutures(queries)
  finally:
    # `allFutures` leaves its futures in progress when it gets a cancel.
    await noCancel cancelAndWait(queries)

  # Each row has the index of its shard.
  var merged: seq[(HistoryMessage, int)]
  # The page ends at the last row of each shard that has more rows.
  # A row after that limit can be after a row that this call did not get.
  var limit = Opt.none(HistoryMessage)
  var shardReturned = newSeq[int](shards.len)
  var shardHasMore = newSeq[bool](shards.len)
  for qIdx, query in queries:
    let shardIdx = queriedShards[qIdx]
    let page = ?query.read()
    shardReturned[shardIdx] = page.rows.len
    shardHasMore[shardIdx] = page.hasMore
    # `validateHistoryWindowRows` refuses an answer that has more rows and gives none.
    if page.hasMore and (limit.isNone() or cmpRow(page.rows[^1], limit.get()) < 0):
      limit = Opt.some(page.rows[^1])
    for row in page.rows:
      merged.add((row, shardIdx))
  merged.sort do(a, b: (HistoryMessage, int)) -> int:
    cmpRow(a[0], b[0])
  var kept = merged.len
  if limit.isSome():
    kept = 0
    while kept < merged.len and cmpRow(merged[kept][0], limit.get()) <= 0:
      inc kept
  kept = min(kept, int(HistoryPageSize))
  let hasMore = limit.isSome() or kept < merged.len
  merged.setLen(kept)

  var messages = newSeqOfCap[HistoryMessage](merged.len)
  var next = positions
  var shardKept = newSeq[int](shards.len)
  for (row, i) in merged:
    messages.add(row)
    shardKept[i].inc()
    next[i] =
      HistoryPosition(timestamp: row.message.timestamp, messageHash: row.messageHash)
  for i in 0 ..< shards.len:
    if positions[i].done or (not shardHasMore[i] and shardKept[i] == shardReturned[i]):
      next[i].done = true
  if not hasMore:
    return ok(HistoryPage(messages: messages, cursor: Opt.none(HistoryCursor)))
  return ok(
    HistoryPage(messages: messages, cursor: Opt.some(HistoryCursor(positions: next)))
  )

proc queryHistory*(
    self: MessagingClient,
    contentTopic: ContentTopic,
    timeRange: TimeRange,
    cursor = Opt.none(HistoryCursor),
): Future[Result[HistoryPage, string]] {.async.} =
  ## Fetches one oldest-first page of up to `HistoryPageSize` messages.
  ## `timeRange` is at most `MaxQueryTimeRange` long, the limit of one Store query.
  ## Starts past `cursor` (`none` by default) when resuming a previous page.
  ## Queries Store directly without Mix and requires no active subscription.
  ?self.checkApiAvailability()
  validateHistoryQuery(contentTopic, timeRange, cursor).isOkOr:
    return err("invalid history query: " & error)

  let shards = self.waku.resolveContentTopicShards(contentTopic).valueOr:
    return err("could not resolve the shards of the content topic: " & error)
  let positions =
    if cursor.isSome():
      cursor.get().positions
    else:
      newSeq[HistoryPosition](shards.len)
  if positions.len != shards.len:
    return
      err("invalid history query: cursor is not for the shards of the content topic")
  debug "Querying history",
    contentTopic, startTime = timeRange.startTime, endTime = timeRange.endTime, shards

  let page = (
    await self.queryHistoryWindow(
      shards, contentTopic, timeRange, positions, self.historyStopEpoch
    )
  ).valueOr:
    debug "History query failed", contentTopic, error
    return err("could not query history window: " & error)
  return ok(page)

func validateQueryMessageHashes(
    messageHashes: openArray[WakuMessageHash], contentTopic: Opt[ContentTopic]
): Result[
    tuple[unique: seq[WakuMessageHash], requested: HashSet[WakuMessageHash]], string
] =
  if messageHashes.len == 0:
    return err("messageHashes must not be empty")
  if messageHashes.len > MaxQueryMessageHashes:
    return err("messageHashes exceeds the maximum: " & $MaxQueryMessageHashes)
  if contentTopic.isSome():
    let topic = contentTopic.get()
    if topic.len == 0:
      return err("contentTopic must not be empty")
    if validateUtf8(topic) != -1:
      return err("contentTopic is not valid UTF-8")

  var unique = newSeqOfCap[WakuMessageHash](messageHashes.len)
  var requested = initHashSet[WakuMessageHash]()
  for msgHash in messageHashes:
    if msgHash == EmptyWakuMessageHash:
      return err("messageHash must not be empty")
    if msgHash notin requested:
      requested.incl(msgHash)
      unique.add(msgHash)
  return ok((unique: unique, requested: requested))

func validateQueriedMessages(
    requested: HashSet[WakuMessageHash], resp: StoreQueryResponse
): Result[seq[HistoryMessage], string] =
  if resp.messages.len > requested.len:
    return err("store returned more messages than requested")

  var found = newSeqOfCap[HistoryMessage](resp.messages.len)
  var seen = initHashSet[WakuMessageHash]()
  for item in resp.messages:
    if item.messageHash notin requested:
      return err("store row message hash not requested")
    if item.messageHash in seen:
      return err("store returned duplicate message hash")
    let pubsubTopic = item.pubsubTopic.valueOr:
      return err("store row without a pubsub topic")
    let msg = item.message.valueOr:
      return err("store row without a message")
    if computeMessageHash(pubsubTopic, msg) != item.messageHash:
      return err("store row message hash mismatch")
    seen.incl(item.messageHash)
    found.add(HistoryMessage(messageHash: item.messageHash, message: msg))

  if resp.paginationCursor.isSome() and found.len < requested.len:
    return err("store truncated message hash query")
  return ok(found)

proc checkRowShards(
    self: MessagingClient, resp: StoreQueryResponse, allowedShards: seq[PubsubTopic]
): Result[void, string] =
  ## Checks that each row is on one of `allowedShards`, or any network shard if empty.
  # The hash of a message does not show where its pubsub topic ends.
  for item in resp.messages:
    let topic = item.pubsubTopic.get(PubsubTopic(""))
    if allowedShards.len > 0:
      if topic notin allowedShards:
        return err("store row pubsub topic is not a shard of the content topic")
    elif not self.waku.isNetworkShard(topic):
      return err("store row pubsub topic is not a shard of the network")
  return ok()

proc queryMessagesOnce(
    self: MessagingClient,
    hashes: seq[WakuMessageHash],
    requested: HashSet[WakuMessageHash],
    peerShards: seq[PubsubTopic],
    allowedShards: seq[PubsubTopic],
    stopEpoch: uint64,
): Future[Result[seq[HistoryMessage], string]] {.async.} =
  let req = StoreQueryRequest(
    includeData: true,
    messageHashes: hashes,
    paginationLimit: Opt.some(uint64(hashes.len)),
  )

  let resp = ?await self.runTrackedStoreQuery(req, stopEpoch, peerShards)
  let rows = ?validateQueriedMessages(requested, resp)
  ?self.checkRowShards(resp, allowedShards)
  return ok(rows)

proc queryMessages*(
    self: MessagingClient,
    messageHashes: seq[WakuMessageHash],
    contentTopic = Opt.none(ContentTopic),
): Future[Result[seq[HistoryMessage], string]] {.async.} =
  ## Fetches up to `MaxQueryMessageHashes` messages by message hash.
  ## Pass `contentTopic` for shard-scoped peer selection (`none` by default).
  ## Queries Store directly without Mix and requires no active subscription.
  ## Missing hashes are omitted and result order is not guaranteed.
  ## Fails if a row is outside the network shards or the shards of `contentTopic`.
  ?self.checkApiAvailability()
  let (unique, requested) = validateQueryMessageHashes(messageHashes, contentTopic).valueOr:
    return err("invalid message query: " & error)
  let stopEpoch = self.historyStopEpoch

  if contentTopic.isNone():
    debug "Querying messages", hashes = unique.len
    let rows = (await self.queryMessagesOnce(unique, requested, @[], @[], stopEpoch)).valueOr:
      debug "Message query failed", hashes = unique.len, error
      return err("could not query messages: " & error)
    return ok(rows)

  let topic = contentTopic.get()
  let shards = self.waku.resolveContentTopicShards(topic).valueOr:
    return err("could not resolve the shards of the content topic: " & error)
  debug "Querying messages", contentTopic = topic, hashes = unique.len, shards
  var pending = unique
  var pendingSet = requested
  var found = newSeqOfCap[HistoryMessage](unique.len)

  for shard in shards:
    let rows = (
      await self.queryMessagesOnce(pending, pendingSet, @[shard], shards, stopEpoch)
    ).valueOr:
      debug "Message query failed", contentTopic = topic, shard, error
      return err("could not query messages: " & error)
    for row in rows:
      pendingSet.excl(row.messageHash)
      found.add(row)
    if pendingSet.len == 0:
      break
    if pendingSet.len < pending.len:
      var remaining = newSeqOfCap[WakuMessageHash](pendingSet.len)
      for msgHash in pending:
        if msgHash in pendingSet:
          remaining.add(msgHash)
      pending = remaining

  return ok(found)

proc queryMessage*(
    self: MessagingClient,
    messageHash: WakuMessageHash,
    contentTopic = Opt.none(ContentTopic),
): Future[Result[Opt[WakuMessage], string]] {.async.} =
  ## Fetches a single message by message hash, returning `none` if absent.
  ## Pass `contentTopic` for shard-scoped peer selection (`none` by default).
  let rows = ?await self.queryMessages(@[messageHash], contentTopic)
  if rows.len == 0:
    return ok(Opt.none(WakuMessage))
  return ok(Opt.some(rows[0].message))
