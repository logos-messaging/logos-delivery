{.used.}

import std/tables, testutils/unittests
import
  logos_delivery/waku/waku_core/time,
  logos_delivery/waku/waku_relay/content_topic_proofs_metrics

const
  NanosPerHour = 3_600_000_000_000'i64
  FirstHour = 1000 ## any hour after the Unix epoch
  Shard = "/waku/2/rs/0/0"
  OtherShard = "/waku/2/rs/0/1"

proc atHour(hour: int): Timestamp =
  return Timestamp(FirstHour + hour) * NanosPerHour

proc send(
    t: var ContentTopicProofs,
    contentTopic: string,
    withProof = 0,
    withoutProof = 0,
    hour = 0,
    shard = Shard,
) =
  for _ in 0 ..< withProof:
    discard t.observe(shard, contentTopic, true, atHour(hour))
  for _ in 0 ..< withoutProof:
    discard t.observe(shard, contentTopic, false, atHour(hour))

proc topics(t: ContentTopicProofs, percent: ProofPercent, shard = Shard): int =
  return t.topicCounts(shard)[percent]

suite "Content topics by percent of messages with an RLN proof":
  test "a content topic below the minimum of messages has no percent":
    var proofs = ContentTopicProofs.init()

    proofs.send("/app/1/a/proto", withProof = MinMessages - 1)
    check:
      proofs.topics(TooFewMessages) == 1
      proofs.topics(Percent100) == 0

    proofs.send("/app/1/a/proto", withProof = 1)
    check:
      proofs.topics(TooFewMessages) == 0
      proofs.topics(Percent100) == 1

  test "a content topic is counted in the range of its percent":
    var proofs = ContentTopicProofs.init()

    proofs.send("/app/1/none/proto", withoutProof = 10)
    # 0.5% is not 0
    proofs.send("/app/1/half-percent/proto", withProof = 1, withoutProof = 199)
    proofs.send("/app/1/49/proto", withProof = 49, withoutProof = 51)
    proofs.send("/app/1/50/proto", withProof = 50, withoutProof = 50)
    proofs.send("/app/1/89/proto", withProof = 89, withoutProof = 11)
    proofs.send("/app/1/90/proto", withProof = 90, withoutProof = 10)
    # 99.5% is not 100
    proofs.send("/app/1/almost-all/proto", withProof = 199, withoutProof = 1)
    proofs.send("/app/1/all/proto", withProof = 10)

    check:
      proofs.topics(Percent0) == 1
      proofs.topics(Percent1To49) == 2
      proofs.topics(Percent50To89) == 2
      proofs.topics(Percent90To99) == 2
      proofs.topics(Percent100) == 1
      proofs.topics(TooFewMessages) == 0
      proofs.trackedTopics() == 8

  test "the percent covers the messages of the last 24 hours only":
    var proofs = ContentTopicProofs.init()

    # Given a content topic with half of its messages with a proof
    proofs.send("/app/1/a/proto", withoutProof = 10, hour = 0)
    proofs.send("/app/1/a/proto", withProof = 10, hour = WindowHours - 1)
    check proofs.topics(Percent50To89) == 1

    # When a message arrives one hour later
    let observed = proofs.observe(Shard, "/app/1/b/proto", false, atHour(WindowHours))

    # Then the messages of the first hour do not count any more
    check:
      observed == Observed(tracked: true, changed: AllShards)
      proofs.topics(Percent50To89) == 0
      proofs.topics(Percent100) == 1

  test "a content topic with no message in the last 24 hours is dropped":
    var proofs = ContentTopicProofs.init()
    proofs.send("/app/1/a/proto", withoutProof = 10, hour = 0)
    proofs.send("/app/1/b/proto", withoutProof = 10, hour = 1)
    check proofs.trackedTopics() == 2

    proofs.send("/app/1/c/proto", withProof = 10, hour = WindowHours)
    check:
      proofs.trackedTopics() == 2
      proofs.topics(Percent0) == 1
      proofs.topics(Percent100) == 1

    # A gap longer than the window drops every content topic
    proofs.send("/app/1/d/proto", withProof = 1, hour = 10 * WindowHours)
    check:
      proofs.trackedTopics() == 1
      proofs.topics(Percent0) == 0
      proofs.topics(Percent100) == 0
      proofs.topics(TooFewMessages) == 1

  test "a new content topic is left out while the table is full":
    var proofs = ContentTopicProofs.init(maxTopics = 2)
    proofs.send("/app/1/a/proto", withProof = 10)
    proofs.send("/app/1/b/proto", withProof = 10)

    # When the table is full, a new content topic is not tracked
    let leftOut = proofs.observe(Shard, "/app/1/c/proto", true, atHour(0))
    check:
      leftOut == Observed(tracked: false, changed: NoChange)
      proofs.trackedTopics() == 2
      proofs.topics(TooFewMessages) == 0

    # And a tracked content topic still is
    check proofs.observe(Shard, "/app/1/a/proto", true, atHour(0)).tracked

    # When the tracked content topics are dropped, the new one is tracked
    check proofs.observe(Shard, "/app/1/c/proto", true, atHour(WindowHours)).tracked
    check proofs.trackedTopics() == 1

  test "the content topics of each shard are counted apart":
    var proofs = ContentTopicProofs.init()
    proofs.send("/app/1/a/proto", withProof = 10)
    proofs.send("/app/1/a/proto", withoutProof = 10, shard = OtherShard)

    check:
      proofs.trackedTopics() == 2
      proofs.topics(Percent100) == 1
      proofs.topics(Percent0) == 0
      proofs.topics(Percent0, OtherShard) == 1
      proofs.topics(Percent100, OtherShard) == 0

  test "observe tells when the counts of the shard changed":
    var proofs = ContentTopicProofs.init()
    discard proofs.observe(Shard, "/app/1/a/proto", true, atHour(0))

    # A new content topic changes the counts
    check proofs.observe(OtherShard, "/app/1/a/proto", true, atHour(0)).changed ==
      ThisShard
    # A message that keeps the content topic in its range does not
    check proofs.observe(Shard, "/app/1/a/proto", true, atHour(0)).changed == NoChange

    proofs.send("/app/1/a/proto", withProof = MinMessages - 3)
    # The message that moves the content topic to another range does
    check proofs.observe(Shard, "/app/1/a/proto", true, atHour(0)).changed == ThisShard

  test "an hour that is full stops counting and keeps its percent":
    var proofs = ContentTopicProofs.init()
    proofs.send("/app/1/a/proto", withoutProof = int(high(uint16)))
    proofs.send("/app/1/a/proto", withProof = int(high(uint16)))
    check proofs.topics(Percent0) == 1

    # The next hour counts again
    proofs.send("/app/1/a/proto", withProof = int(high(uint16)), hour = 1)
    check proofs.topics(Percent50To89) == 1

suite "Content topics with and without an RLN proof, per hour":
  test "a content topic is full, partial or none by the proofs of its messages":
    var hourly = ContentTopicMigration.init()
    hourly.observe(Shard, "/app/1/full/proto", hasProof = true)
    hourly.observe(Shard, "/app/1/full/proto", hasProof = true)
    hourly.observe(Shard, "/app/1/partial/proto", hasProof = true)
    hourly.observe(Shard, "/app/1/partial/proto", hasProof = false)
    hourly.observe(Shard, "/app/1/none/proto", hasProof = false)

    check hourly.flush().getOrDefault(Shard) ==
      [MigratedNone: 1, MigratedPartial: 1, MigratedFull: 1]

  test "flush empties the table":
    var hourly = ContentTopicMigration.init()
    hourly.observe(Shard, "/app/1/a/proto", hasProof = true)
    discard hourly.flush()

    # Nothing is left to count
    check hourly.flush().len == 0

    # And a content topic starts again from its next message
    hourly.observe(Shard, "/app/1/a/proto", hasProof = false)
    check hourly.flush().getOrDefault(Shard) ==
      [MigratedNone: 1, MigratedPartial: 0, MigratedFull: 0]

  test "a new content topic is left out while the table is full":
    var hourly = ContentTopicMigration.init(maxTopics = 2)
    hourly.observe(Shard, "/app/1/a/proto", hasProof = true)
    hourly.observe(Shard, "/app/1/b/proto", hasProof = true)

    # When the table is full, a new content topic is not counted
    hourly.observe(Shard, "/app/1/c/proto", hasProof = false)
    # And a counted content topic still records its messages
    hourly.observe(Shard, "/app/1/a/proto", hasProof = false)
    check hourly.flush().getOrDefault(Shard) ==
      [MigratedNone: 0, MigratedPartial: 1, MigratedFull: 1]

    # After a flush, the new content topic is counted
    hourly.observe(Shard, "/app/1/c/proto", hasProof = false)
    check hourly.flush().getOrDefault(Shard) ==
      [MigratedNone: 1, MigratedPartial: 0, MigratedFull: 0]

  test "the content topics of each shard are counted apart":
    var hourly = ContentTopicMigration.init()
    hourly.observe(Shard, "/app/1/a/proto", hasProof = true)
    hourly.observe(OtherShard, "/app/1/a/proto", hasProof = false)

    let counts = hourly.flush()
    check:
      counts.len == 2
      counts.getOrDefault(Shard) ==
        [MigratedNone: 0, MigratedPartial: 0, MigratedFull: 1]
      counts.getOrDefault(OtherShard) ==
        [MigratedNone: 1, MigratedPartial: 0, MigratedFull: 0]
