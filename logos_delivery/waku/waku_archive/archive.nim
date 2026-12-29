{.push raises: [].}

import std/[times, sequtils, algorithm], chronicles, chronos, results, metrics
import
  ../common/paging,
  ./driver,
  ./retention_policy,
  ../waku_core,
  ../waku_core/message/digest,
  ./common,
  ./archive_metrics,
  logos_delivery/waku/waku_archive/retention_policy/retention_policy_time

logScope:
  topics = "waku archive"

const
  DefaultPageSize*: uint = 20
  MaxPageSize*: uint = 100
  MaxContentTopicsPerQuery*: int = 10

  # Retention policy
  WakuArchiveDefaultRetentionPolicyInterval* = chronos.minutes(30)
  WakuArchiveDefaultRetentionPolicyIntervalWhenError* = chronos.minutes(1)

  # Metrics reporting
  WakuArchiveDefaultMetricsReportInterval* = chronos.minutes(30)

  # Message validation
  # 20 seconds maximum allowable sender timestamp "drift"
  MaxMessageTimestampVariance* = getNanoSecondTime(20)

type MessageValidator* =
  proc(msg: WakuMessage): Result[void, string] {.closure, gcsafe, raises: [].}

## Archive

type WakuArchive* = ref object
  driver: ArchiveDriver

  validator: MessageValidator

  retentionPolicies: seq[RetentionPolicy]

  metricTopics*: TopicLabels ## the topics that may be metric labels

  retentionPolicyHandle: Future[void]
  metricsHandle: Future[void]

proc validate(msg: WakuMessage): Result[void, string] =
  let
    now = getNanosecondTime(getTime().toUnixFloat())
    lowerBound = now - MaxMessageTimestampVariance
    upperBound = now + MaxMessageTimestampVariance

  if msg.timestamp < lowerBound:
    debug "Rejecting message with old timestamp",
      msgTimestamp = msg.timestamp,
      lowerBound = lowerBound,
      now = now,
      drift = now div 1_000_000_000 - msg.timestamp div 1_000_000_000
    return err(invalidMessageOld)

  if upperBound < msg.timestamp:
    debug "Rejecting message with future timestamp",
      msgTimestamp = msg.timestamp,
      upperBound = upperBound,
      now = now,
      drift = msg.timestamp div 1_000_000_000 - now div 1_000_000_000
    return err(invalidMessageFuture)

  return ok()

proc new*(
    T: type WakuArchive,
    driver: ArchiveDriver,
    validator: MessageValidator = validate,
    retentionPolicies = @[RetentionPolicy(TimeRetentionPolicy.new(2.days.seconds))],
): Result[T, string] =
  if driver.isNil():
    return err("archive driver is Nil")

  let archive = WakuArchive(
    driver: driver, validator: validator, retentionPolicies: retentionPolicies
  )

  ## Publish both series right away, so that a node that has not written yet is
  ## reported as writing nothing instead of not being reported at all.
  logos_delivery_archive_inserts.inc(0, labelValues = [relayIngress])
  logos_delivery_archive_inserts.inc(0, labelValues = [syncIngress])
  logos_delivery_archive_duplicates.inc(0, labelValues = [relayIngress])
  logos_delivery_archive_duplicates.inc(0, labelValues = [syncIngress])

  return ok(archive)

func getShortestTimeRetention*(self: WakuArchive): Opt[chronos.Duration] =
  ## The shortest time retention among the archive's policies, if it has one.
  var shortest = Opt.none(chronos.Duration)
  for policy in self.retentionPolicies:
    if policy of TimeRetentionPolicy:
      let retention = TimeRetentionPolicy(policy).getRetentionTime()
      if shortest.isNone() or retention < shortest.get():
        shortest = Opt.some(retention)
  return shortest

proc handleMessage*(
    self: WakuArchive, pubsubTopic: PubsubTopic, msg: WakuMessage
): Future[Result[void, string]] {.async.} =
  ## Archives a relayed message. Succeeds when the archive holds the message after the
  ## call, a duplicate included, and fails when the message is refused or not written.
  if msg.ephemeral:
    return err("ephemeral message, will not store")

  let msgHash = computeMessageHash(pubsubTopic, msg)
  let msgHashHex = msgHash.to0xHex()

  trace "handling message",
    msg_hash = msgHashHex,
    pubsubTopic = pubsubTopic,
    contentTopic = msg.contentTopic,
    msgTimestamp = msg.timestamp

  self.validator(msg).isOkOr:
    logos_delivery_archive_errors.inc(labelValues = [validationFailure])
    trace "invalid message",
      msg_hash = msgHashHex,
      pubsubTopic = pubsubTopic,
      contentTopic = msg.contentTopic,
      timestamp = msg.timestamp,
      error = error
    return err("message validation failed: " & error)

  let insertStartTime = getTime().toUnixFloat()

  let written = (await self.driver.put(msgHash, pubsubTopic, msg)).valueOr:
    logos_delivery_archive_errors.inc(labelValues = [insertFailure])
    debug "failed to insert message",
      msg_hash = msgHashHex,
      pubsubTopic = pubsubTopic,
      contentTopic = msg.contentTopic,
      timestamp = msg.timestamp,
      error = error
    return err("could not insert message in the archive: " & error)

  if not written:
    logos_delivery_archive_duplicates.inc(labelValues = [relayIngress])
    trace "message already archived",
      msg_hash = msgHashHex,
      pubsubTopic = pubsubTopic,
      contentTopic = msg.contentTopic,
      timestamp = msg.timestamp
    return ok()

  let insertDuration = getTime().toUnixFloat() - insertStartTime
  logos_delivery_archive_insert_duration_seconds.observe(insertDuration)

  logos_delivery_archive_messages_per_shard.inc(
    labelValues = [self.metricTopics.shardLabel(pubsubTopic)]
  )
  logos_delivery_archive_inserts.inc(labelValues = [relayIngress])

  trace "message archived",
    msg_hash = msgHashHex,
    pubsubTopic = pubsubTopic,
    contentTopic = msg.contentTopic,
    timestamp = msg.timestamp,
    insertDuration = insertDuration

  return ok()

proc syncMessageIngress*(
    self: WakuArchive,
    msgHash: WakuMessageHash,
    pubsubTopic: PubsubTopic,
    msg: WakuMessage,
): Future[Result[void, string]] {.async.} =
  if msg.ephemeral:
    return err("ephemeral message, will not store")

  let msgHashHex = msgHash.to0xHex()

  trace "handling message in syncMessageIngress",
    msg_hash = msgHashHex,
    pubsubTopic = pubsubTopic,
    contentTopic = msg.contentTopic,
    timestamp = msg.timestamp

  let insertStartTime = getTime().toUnixFloat()
  let written = (await self.driver.put(msgHash, pubsubTopic, msg)).valueOr:
    logos_delivery_archive_errors.inc(labelValues = [insertFailure])
    debug "failed to insert message in in syncMessageIngress",
      msg_hash = msgHashHex,
      pubsubTopic = pubsubTopic,
      contentTopic = msg.contentTopic,
      timestamp = msg.timestamp,
      error = $error
    return err(error)

  if not written:
    logos_delivery_archive_duplicates.inc(labelValues = [syncIngress])
    trace "message already archived in syncMessageIngress", msg_hash = msgHashHex
    return ok()

  let insertDuration = getTime().toUnixFloat() - insertStartTime
  logos_delivery_archive_insert_duration_seconds.observe(insertDuration)
  logos_delivery_archive_inserts.inc(labelValues = [syncIngress])

  trace "message archived in syncMessageIngress",
    msg_hash = msgHashHex,
    pubsubTopic = pubsubTopic,
    contentTopic = msg.contentTopic,
    timestamp = msg.timestamp,
    insertDuration = insertDuration

  return ok()

proc findMessages*(
    self: WakuArchive, query: ArchiveQuery
): Future[ArchiveResult] {.async, gcsafe.} =
  ## Search the archive to return a single page of messages matching the query criteria

  if query.cursor.isSome():
    let cursor = query.cursor.get()

    if cursor.len != 32:
      return
        err(ArchiveError.invalidQuery("invalid cursor hash length: " & $cursor.len))

    if cursor == EmptyWakuMessageHash:
      return err(ArchiveError.invalidQuery("all zeroes cursor hash"))

    if query.contentTopics.len > MaxContentTopicsPerQuery:
      return err(ArchiveError.invalidQuery("too many content topics"))

  let maxPageSize =
    if query.pageSize <= 0:
      DefaultPageSize
    else:
      min(query.pageSize, MaxPageSize)

  let isAscendingOrder = query.direction.into()

  let queryStartTime = getTime().toUnixFloat()

  let rows = (
    await self.driver.getMessages(
      includeData = query.includeData,
      contentTopics = query.contentTopics,
      pubsubTopic = query.pubsubTopic,
      cursor = query.cursor,
      startTime = query.startTime,
      endTime = query.endTime,
      hashes = query.hashes,
      maxPageSize = maxPageSize + 1,
      ascendingOrder = isAscendingOrder,
      requestId = query.requestId,
    )
  ).valueOr:
    return err(ArchiveError(kind: ArchiveErrorKind.DRIVER_ERROR, cause: error))
  let queryDuration = getTime().toUnixFloat() - queryStartTime
  logos_delivery_archive_query_duration_seconds.observe(queryDuration)

  var hashes = newSeq[WakuMessageHash]()
  var messages = newSeq[WakuMessage]()
  var topics = newSeq[PubsubTopic]()
  var cursor = Opt.none(ArchiveCursor)

  if rows.len == 0:
    return ok(ArchiveResponse(hashes: hashes, messages: messages, cursor: cursor))

  let pageSize = min(rows.len, int(maxPageSize))

  hashes = rows[0 ..< pageSize].mapIt(it[0])

  if query.includeData:
    topics = rows[0 ..< pageSize].mapIt(it[1])
    messages = rows[0 ..< pageSize].mapIt(it[2])

  if rows.len > int(maxPageSize):
    ## Build last message cursor
    ## The cursor is built from the last message INCLUDED in the response
    ## (i.e. the second last message in the rows list)

    let (hash, _, _) = rows[^2]

    cursor = Opt.some(hash)

  # Messages MUST be returned in chronological order
  if not isAscendingOrder:
    reverse(hashes)
    reverse(topics)
    reverse(messages)

  return ok(
    ArchiveResponse(cursor: cursor, topics: topics, hashes: hashes, messages: messages)
  )

proc periodicRetentionPolicy(self: WakuArchive) {.async.} =
  while true:
    for policy in self.retentionPolicies:
      debug "Executing message retention policy", policy = $policy
      (await policy.execute(self.driver)).isOkOr:
        logos_delivery_archive_errors.inc(labelValues = [retPolicyFailure])
        error "failed execution of retention policy", policy = $policy, error = error
        await sleepAsync(WakuArchiveDefaultRetentionPolicyIntervalWhenError)
        ## in case of error, let's try again faster
        continue

    await sleepAsync(WakuArchiveDefaultRetentionPolicyInterval)

proc periodicMetricReport(self: WakuArchive) {.async.} =
  while true:
    let countRes = (await self.driver.getMessagesCount())
    if countRes.isErr():
      debug "Failed to get messages count for metric", error = countRes.error
    else:
      let count = countRes.get()
      logos_delivery_archive_messages.set(count, labelValues = ["stored"])

    await sleepAsync(WakuArchiveDefaultMetricsReportInterval)

proc start*(self: WakuArchive) =
  if self.retentionPolicies.len > 0 and
      (self.retentionPolicyHandle.isNil() or self.retentionPolicyHandle.finished()):
    self.retentionPolicyHandle = self.periodicRetentionPolicy()

  if self.metricsHandle.isNil() or self.metricsHandle.finished():
    self.metricsHandle = self.periodicMetricReport()

proc stopWait*(self: WakuArchive) {.async: (raises: []).} =
  var futures: seq[Future[void].Raising([])]

  if not self.retentionPolicyHandle.isNil():
    futures.add(self.retentionPolicyHandle.cancelAndWait())
    self.retentionPolicyHandle = nil

  if not self.metricsHandle.isNil():
    futures.add(self.metricsHandle.cancelAndWait())
    self.metricsHandle = nil

  await noCancel(allFutures(futures))
  self.retentionPolicyHandle = nil
  self.metricsHandle = nil

proc close*(self: WakuArchive): Future[Result[void, string]] {.async.} =
  ## Final teardown: closes the archive driver too (`stopWait` keeps it open so
  ## a stopped node can start again).
  await self.stopWait()
  return await self.driver.close()
