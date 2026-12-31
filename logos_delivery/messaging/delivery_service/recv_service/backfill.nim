## The backfill of the messages that the node missed on its subscribed topics.
##
## Each subscribed (shard, content topic) has one `TopicRecord`. An outage of
## live delivery (relay, or the filter subscriptions on Edge), or a restart,
## makes the record `Offline`. The backfill worker makes it `Online` after Store
## gives the messages up to the time when live delivery covered the topic again.
## An unsubscribe deletes the record.
{.push raises: [].}

import std/[algorithm, sets]
import chronos, chronicles, results
import
  logos_delivery/api/types,
  logos_delivery/waku/[waku_core, waku_store/common],
  logos_delivery/waku/common/protobuf,
  logos_delivery/waku/persistency/persistency,
  logos_delivery/messaging/delivery_service/store_page
from logos_delivery/waku/waku_archive/archive import MaxMessageTimestampVariance

logScope:
  topics = "recv backfill"

const
  BackfillCategory* = "recv.backfill.v1"
    ## the receive service's category in the messaging layer's Persistency job
  LastOnlineKey* = key("last-online")
    ## the time of the last received message, written while the backfill
    ## state is on disk
  TopicKeyTag = "topic"
  TopicKeyPrefix = key(TopicKeyTag)
  ArchiveTime* = chronos.seconds(20).nanos
    ## A message is in the archive at most this long after its publication.
  DelayExtra* = chronos.seconds(5).nanos
    ## Live delivery can need this long after a subscribe or a reconnection
    ## before it delivers a topic, for the filter loop on Edge or the mesh on
    ## Core.
  OutageWindow* = chronos.minutes(5).nanos
    ## An outage that the node detects now started at most this long before. It
    ## covers the lag of the health signal and the variance of the timestamps.

type
  BackfillTopic* = tuple[pubsubTopic: PubsubTopic, contentTopic: ContentTopic]

  BackfillQuery* = proc(
    request: StoreQueryRequest
  ): Future[Result[StoreQueryResponse, string]] {.gcsafe, raises: [].}
    ## A Store query that ends at its own timeout.
  BackfillDeliver* =
    proc(pubsubTopic: PubsubTopic, message: WakuMessage): bool {.gcsafe, raises: [].}
    ## True accepts the message, duplicates included. False fails the page.

  TopicRecordState* {.pure.} = enum
    Online ## live delivery covers the topic from the record timestamp
    Offline ## the app lacks the messages of the topic from the record timestamp

  TopicRecord* = object
    ## The backfill state of one (shard, content topic) that the app
    ## subscribed. With `state` `Online`, live delivery covers the topic from
    ## `timestamp`. With `state` `Offline`, the app lacks the messages of the
    ## topic from `timestamp`, and Store has them.
    timestamp*: Timestamp
    state*: TopicRecordState
    cursor*: WakuMessageHash
      ## The hash of the last message of a page that had only messages of `timestamp`.
      ## The next query asks for the messages of `timestamp` after that message.
      ## The stored record has no `cursor`, and it has the timestamp 1 ns later.

  PageStart* = object ## The start of one Store query of a topic.
    timestamp*: Timestamp
    cursor*: WakuMessageHash
      ## With a hash, the query asks only for the messages of `timestamp` after it.

func init*(
    T: typedesc[TopicRecord], timestamp: Timestamp, state: TopicRecordState
): TopicRecord =
  TopicRecord(timestamp: timestamp, state: state)

func pageStart*(record: TopicRecord): PageStart =
  PageStart(timestamp: record.timestamp, cursor: record.cursor)

func backfillTopics*(
    subscriptions: seq[(PubsubTopic, HashSet[ContentTopic])]
): seq[BackfillTopic] =
  ## The subscribed (shard, content topic) pairs, sorted.
  var topics: seq[BackfillTopic]
  for (pubsubTopic, contentTopics) in subscriptions:
    for contentTopic in contentTopics:
      topics.add((pubsubTopic, contentTopic))
  topics.sort()
  return topics

func newRecord*(
    at: Timestamp,
    live: bool,
    liveSince: Timestamp,
    variance = MaxMessageTimestampVariance,
): TopicRecord =
  ## The record of a topic subscribed at `at`. When live delivery is ready now
  ## and did not change after the subscribe, it covers the topic from the
  ## subscribe, and the topic gets no history. Otherwise the record is
  ## `Offline` from the subscribe. The archive accepts a timestamp `variance`
  ## away from its clock, so the bound is `variance` below the subscribe.
  if live and liveSince <= at:
    return TopicRecord.init(at - variance, TopicRecordState.Online)
  return TopicRecord.init(at - variance, TopicRecordState.Offline)

func inOutage*(record: TopicRecord, detectedAt: Timestamp): TopicRecord =
  ## The record after an outage of live delivery that the node detects at
  ## `detectedAt`. The outage started at most `OutageWindow` before. An
  ## `Offline` record keeps its bound.
  if record.state == TopicRecordState.Offline:
    return record
  return TopicRecord.init(
    max(record.timestamp, detectedAt - OutageWindow), TopicRecordState.Offline
  )

func atStart*(record: TopicRecord, lastReceivedAt: Opt[Timestamp]): TopicRecord =
  ## The record at a service start. A restart is an outage that the node
  ## detects at the time of the last received message. With no such time, the
  ## record is `Offline` from its own timestamp.
  if record.state == TopicRecordState.Offline:
    return record
  if lastReceivedAt.isNone():
    return TopicRecord.init(record.timestamp, TopicRecordState.Offline)
  return record.inOutage(lastReceivedAt.get())

func coveredFrom*(
    liveSince, subscribedSince: Timestamp,
    delayExtra = DelayExtra,
    variance = MaxMessageTimestampVariance,
): Timestamp =
  ## The time from which live delivery covers a topic. It is the later of the
  ## last recovery and the subscribe, plus `delayExtra` and `variance`. The
  ## gap of a topic ends here. `variance` is for a sender whose clock is
  ## ahead. Its message can have a timestamp after the recovery when the
  ## sender sent it before the recovery, and then live delivery did not give
  ## it.
  return max(liveSince, subscribedSince) + delayExtra + variance

func archivedBefore*(
    now: Timestamp, archiveTime = ArchiveTime, variance = MaxMessageTimestampVariance
): Timestamp =
  ## The archive has every message with a timestamp before this time.
  return now - variance - archiveTime

func lastPartFrom*(
    liveSince, subscribedSince: Timestamp,
    archiveTime = ArchiveTime,
    variance = MaxMessageTimestampVariance,
): Timestamp =
  ## The time from which the last part of the gap of a topic starts. The
  ## archive has every message with a timestamp before this time at the
  ## later of the last recovery and the subscribe.
  return archivedBefore(max(liveSince, subscribedSince), archiveTime, variance)

type LastReceivedRow {.proto3.} = object ## The stored last received time.
  at {.fieldNumber: 1, pint.}: Timestamp

protobufCodec(LastReceivedRow)

proc encodeTimestamp(at: Timestamp): seq[byte] =
  LastReceivedRow(at: at).encode()

proc decodeTimestamp(bytes: seq[byte]): Result[Timestamp, string] =
  let row = LastReceivedRow.decode(bytes).valueOr:
    return err("timestamp: " & $error)
  if row.at <= 0:
    return err("timestamp is missing or out of range")
  return ok(row.at)

func topicKey(topic: BackfillTopic): Opt[Key] =
  ## None when a name is too long for a key.
  if topic.pubsubTopic.len > StringLenMax or topic.contentTopic.len > StringLenMax:
    return Opt.none(Key)
  return Opt.some(key(TopicKeyTag, topic.pubsubTopic, topic.contentTopic))

type TopicRecordRow {.proto3.} = object
  ## The stored row of a topic. It carries the topic, so a read of the rows
  ## needs no decode of the keys. Each field keeps its presence, so a row has
  ## the bytes that the `minprotobuf` codec wrote.
  timestamp {.fieldNumber: 1, pint.}: Opt[uint64]
  state {.fieldNumber: 2, pint.}: Opt[uint64]
  pubsubTopic {.fieldNumber: 3.}: Opt[string]
  contentTopic {.fieldNumber: 4.}: Opt[string]

protobufCodec(TopicRecordRow)

proc encodeTopicRecord(topic: BackfillTopic, record: TopicRecord): seq[byte] =
  # A record with a cursor is past the first page of its timestamp.
  # The stored row has the timestamp 1 ns later, so a restart repeats no page.
  let timestamp =
    if record.cursor == EmptyWakuMessageHash:
      record.timestamp
    else:
      record.timestamp + 1
  TopicRecordRow(
    timestamp: Opt.some(uint64(timestamp)),
    state: Opt.some(uint64(ord(record.state))),
    pubsubTopic: Opt.some(topic.pubsubTopic),
    contentTopic: Opt.some(topic.contentTopic),
  ).encode()

proc decodeTopicRecord(bytes: seq[byte]): Result[(BackfillTopic, TopicRecord), string] =
  let row = TopicRecordRow.decode(bytes).valueOr:
    return err("topic record: " & $error)
  if row.timestamp.isNone() or row.state.isNone() or row.pubsubTopic.isNone() or
      row.contentTopic.isNone():
    return err("topic record is incomplete")
  let timestamp = row.timestamp.get()
  if timestamp == 0 or timestamp > uint64(int64.high):
    return err("topic record timestamp is out of range")
  let state = row.state.get()
  if state > uint64(ord(TopicRecordState.high)):
    return err("topic record state is out of range")
  let record = TopicRecord.init(Timestamp(timestamp), TopicRecordState(state))
  return ok(((row.pubsubTopic.get(), row.contentTopic.get()), record))

proc topicRecordPersistenceOp*(topic: BackfillTopic, record: TopicRecord): seq[TxOp] =
  ## The write of a topic record. Empty for a topic whose names are too long
  ## for a key. Such a topic has no record, so it is new at each start.
  let recordKey = topicKey(topic).valueOr:
    return @[]
  return @[
    TxOp(
      category: BackfillCategory,
      key: recordKey,
      kind: txPut,
      payload: encodeTopicRecord(topic, record),
    )
  ]

func deleteTopicRecordPersistenceOp*(topic: BackfillTopic): seq[TxOp] =
  ## The delete of a topic record. Empty for a topic that has no key.
  let recordKey = topicKey(topic).valueOr:
    return @[]
  return @[TxOp(category: BackfillCategory, key: recordKey, kind: txDelete)]

proc readLastReceivedAt*(
    job: persistency.Job
): Future[Result[Opt[Timestamp], string]] {.async: (raises: [CancelledError]).} =
  ## The stored time of the last received message. An unreadable record
  ## logs a warning and reads as none.
  if job.isNil() or not job.running:
    return err("backfill persistency job is closed")
  let stored =
    try:
      (await job.get(BackfillCategory, LastOnlineKey)).valueOr:
        return err("read the last received time: " & $error)
    except CancelledError as e:
      raise e
    except CatchableError as e:
      return err("read of the last received time raised: " & e.msg)
  if stored.isNone():
    return ok(Opt.none(Timestamp))
  let at = decodeTimestamp(stored.get()).valueOr:
    warn "Failed to decode the last received time of the backfill", error
    return ok(Opt.none(Timestamp))
  return ok(Opt.some(at))

proc writeLastReceivedAt*(
    job: persistency.Job, at: Timestamp
) {.async: (raises: [CancelledError]).} =
  ## Fire-and-forget, as the Persistency write API is. A lost write costs
  ## extra history at the next start.
  try:
    await job.persistPut(BackfillCategory, LastOnlineKey, encodeTimestamp(at))
  except CancelledError as e:
    raise e
  except CatchableError as e:
    warn "Failed to write the last received time of the backfill", error = e.msg

proc readTopicRecords*(
    job: persistency.Job
): Future[Result[seq[(BackfillTopic, TopicRecord)], string]] {.
    async: (raises: [CancelledError])
.} =
  ## The stored topic records. A record that does not decode logs a warning
  ## and is left out, so its topic is new at its next subscribe.
  if job.isNil() or not job.running:
    return err("backfill persistency job is closed")
  let rows =
    try:
      (await job.scanPrefix(BackfillCategory, TopicKeyPrefix)).valueOr:
        return err("read topic records: " & $error)
    except CancelledError as e:
      raise e
    except CatchableError as e:
      return err("read of the topic records raised: " & e.msg)
  var records: seq[(BackfillTopic, TopicRecord)]
  for row in rows:
    let decoded = decodeTopicRecord(row.payload).valueOr:
      warn "Failed to decode a backfill topic record", error
      continue
    records.add(decoded)
  return ok(records)

proc writeTopicRecords*(
    job: persistency.Job, ops: seq[TxOp]
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Writes the changes as one transaction. The writes of a job apply in order.
  if ops.len == 0:
    return ok()
  try:
    await job.persist(ops)
  except CancelledError as e:
    raise e
  except CatchableError as e:
    return err("write of the topic records raised: " & e.msg)
  return ok()

proc clearBackfillState*(job: persistency.Job) {.async: (raises: [CancelledError]).} =
  ## Deletes the topic records and the last received time. A start with the
  ## restart backfill off resets its state, so a later start with it on
  ## starts clean.
  if job.isNil() or not job.running:
    return
  try:
    await job.persist(
      @[
        TxOp(category: BackfillCategory, key: TopicKeyPrefix, kind: txDeletePrefix),
        TxOp(category: BackfillCategory, key: LastOnlineKey, kind: txDelete),
      ]
    )
  except CancelledError as e:
    raise e
  except CatchableError as e:
    warn "Failed to clear the backfill state", error = e.msg

proc queryPage(
    query: BackfillQuery, request: StoreQueryRequest
): Future[Result[StoreQueryResponse, string]] {.async: (raises: [CancelledError]).} =
  try:
    return await query(request)
  except CancelledError as e:
    raise e
  except CatchableError as e:
    return err("store query: " & e.msg)

proc acceptPage(
    topic: BackfillTopic,
    start: PageStart,
    queryStop: Timestamp,
    response: StoreQueryResponse,
    deliver: BackfillDeliver,
): Result[Opt[PageStart], string] =
  ## Delivers one page in order.
  ## Returns the start of the next query, or none when the range has no more rows.
  ## A bad row fails the page, and the rows before it stay delivered.
  let timeRange = TimeRange(startTime: start.timestamp, endTime: queryStop)
  var last = start
  # The Store cursor is the hash of a message.
  # The Store gives the messages of one timestamp in the order of their hashes.
  # So a page gives a cursor only if each row has its own hash, in that order.
  var cursorUsable = true
  for row in response.messages:
    let message = ?checkStoreRow(row, timeRange, last.timestamp)
    if not deliver(topic.pubsubTopic, message):
      return err("delivery declined")
    if message.timestamp == start.timestamp and (
      cmp(row.messageHash, last.cursor) <= 0 or
      computeMessageHash(topic.pubsubTopic, message) != row.messageHash
    ):
      cursorUsable = false
    last = PageStart(timestamp: message.timestamp, cursor: row.messageHash)
  if response.paginationCursor.isNone():
    return ok(Opt.none(PageStart)) # the range is exhausted
  ?checkStorePage(response)
  if last.timestamp > start.timestamp:
    return ok(Opt.some(PageStart(timestamp: last.timestamp)))
  # Every message in the page shares the query start.
  # A query from that instant with no cursor returns this same page.
  if cursorUsable:
    return ok(Opt.some(last))
  # The page gives no cursor.
  # Step past the instant.
  # The backfill does not deliver the messages at that instant beyond this page.
  debug "Backfill steps past a timestamp that fills a page",
    pubsubTopic = topic.pubsubTopic,
    contentTopic = topic.contentTopic,
    timestamp = last.timestamp
  return ok(Opt.some(PageStart(timestamp: start.timestamp + 1)))

proc fetchPage*(
    topic: BackfillTopic,
    start: PageStart,
    stop: Timestamp,
    query: BackfillQuery,
    deliver: BackfillDeliver,
): Future[Result[PageStart, string]] {.async: (raises: [CancelledError]).} =
  ## One Store query for `topic` from `start`, in a window no longer than
  ## the Store's `MaxQueryTimeRange` and not past `stop`. Delivers the page
  ## and returns the next start. The next start is the timestamp of the last
  ## message, or the end of the window when the window has no more rows.
  ## A page with more rows that all have the start timestamp is a special case.
  ## The next start then has a cursor, or it is 1 ns later.
  ## A query with a cursor asks only for the other messages of that timestamp.
  let cursor =
    if start.cursor == EmptyWakuMessageHash:
      Opt.none(WakuMessageHash)
    else:
      Opt.some(start.cursor)
  let windowStop =
    if cursor.isSome():
      min(stop, start.timestamp + 1)
    else:
      min(stop, start.timestamp + MaxQueryTimeRange)
  let request = storePageRequest(
    topic.pubsubTopic,
    topic.contentTopic,
    TimeRange(startTime: start.timestamp, endTime: windowStop),
    cursor,
    MaxPageSize,
  )
  let response = ?await queryPage(query, request)
  let next = ?acceptPage(topic, start, windowStop, response, deliver)
  return ok(next.get(PageStart(timestamp: windowStop)))

{.pop.}
