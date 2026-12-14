## Tells, per shard, how many content topics have which percent of their
## messages with an RLN proof, over the last 24 hours.
##
## The table holds one entry per content topic, keyed by a hash of its name, so
## the size of an entry does not depend on the name. No name is kept.

{.push raises: [].}

import std/tables, stew/endians2, nimcrypto/sha2
import ../waku_core/time

const
  WindowHours* = 24
  MinMessages* = 10
    ## Below this number of messages in the window, a percent tells nothing.
  DefaultMaxTopics* = 40_000
    ## An entry takes a `Table` slot of 112 bytes. One shard with every entry
    ## takes 65536 slots, about 7 MB.
  NanosPerHour = 3_600_000_000_000'i64

type
  ProofPercent* = enum
    TooFewMessages = "too_few_messages"
    Percent0 = "0" ## no message has a proof
    Percent1To49 = "1-49"
    Percent50To89 = "50-89"
    Percent90To99 = "90-99"
    Percent100 = "100" ## every message has a proof

  TopicWindow = object
    ## Message counts of one content topic, one bucket per hour of the day.
    ## A bucket stops at 65535 messages, which keeps its percent.
    withProof: array[WindowHours, uint16]
    total: array[WindowHours, uint16]

  ShardTopics = object
    topics: Table[uint64, TopicWindow]
    counts: array[ProofPercent, int] ## the number of topics per percent range

  Changed* = enum
    NoChange
    ThisShard ## the counts of the shard of the message changed
    AllShards ## the window moved by an hour or more

  Observed* = object
    tracked*: bool ## false if the table is full and the content topic is new
    changed*: Changed

  ContentTopicProofs* = object
    maxTopics: int
    hour: int64 ## hours since the Unix epoch of the newest bucket
    tracked: int
    shards: Table[string, ShardTopics]

func init*(T: type ContentTopicProofs, maxTopics = DefaultMaxTopics): T =
  return ContentTopicProofs(maxTopics: maxTopics)

func topicKey(contentTopic: string): uint64 =
  ## A peer cannot pick two names with the same key, as it can for `hash`.
  let digest = sha256.digest(contentTopic)
  return uint64.fromBytesLE(digest.data.toOpenArray(0, 7))

func proofPercent(window: TopicWindow): ProofPercent =
  var total, withProof: uint32
  for bucket in 0 ..< WindowHours:
    total += window.total[bucket]
    withProof += window.withProof[bucket]

  if total < uint32(MinMessages):
    return TooFewMessages
  if withProof == 0:
    return Percent0
  if withProof == total:
    return Percent100
  # Rounded down, and never to 0: 0.5% is in `1-49` and 99.5% in `90-99`.
  let percent = withProof * 100 div total
  if percent < 50:
    return Percent1To49
  if percent < 90:
    return Percent50To89
  return Percent90To99

proc advance(t: var ContentTopicProofs, hour: int64): bool =
  ## Empties the buckets of the hours that passed and drops the content topics
  ## with no message left. A clock that goes back does not move the window.
  if hour <= t.hour:
    return false

  let elapsed = min(hour - t.hour, WindowHours)
  for shard in t.shards.mvalues:
    # `Table` keeps its slots when entries are deleted, so the entries that
    # stay move to a new table: the memory follows the number of entries.
    var kept: Table[uint64, TopicWindow]
    shard.counts.reset()
    for key, window in shard.topics.mpairs:
      for i in 1 .. elapsed:
        let bucket = int((t.hour + i) mod WindowHours)
        window.total[bucket] = 0
        window.withProof[bucket] = 0
      if window.total != default(array[WindowHours, uint16]):
        kept[key] = window
        shard.counts[window.proofPercent()].inc()
    t.tracked -= shard.topics.len - kept.len
    shard.topics = move(kept)

  t.hour = hour
  return true

proc observe*(
    t: var ContentTopicProofs,
    shard: string,
    contentTopic: string,
    hasProof: bool,
    now: Timestamp,
): Observed =
  ## Counts one message. `shard` must come from a fixed set of values.
  let moved = t.advance(now div NanosPerHour)
  let changedBefore = if moved: AllShards else: NoChange

  let
    key = topicKey(contentTopic)
    bucket = int(t.hour mod WindowHours)
    isFull = t.tracked >= t.maxTopics
  var isNew = false

  t.shards.withValue(shard, shardTopics):
    isNew = key notin shardTopics.topics
  do:
    isNew = true
    t.shards[shard] = ShardTopics()

  if isNew and isFull:
    return Observed(tracked: false, changed: changedBefore)

  var changed = isNew
  t.shards.withValue(shard, shardTopics):
    if isNew:
      t.tracked.inc()
      shardTopics.counts[TooFewMessages].inc()
      shardTopics.topics[key] = TopicWindow()

    shardTopics.topics.withValue(key, window):
      let before = window[].proofPercent()
      if window.total[bucket] < high(uint16):
        window.total[bucket].inc()
        if hasProof:
          window.withProof[bucket].inc()
      let after = window[].proofPercent()

      if before != after:
        shardTopics.counts[before].dec()
        shardTopics.counts[after].inc()
        changed = true

  if moved:
    return Observed(tracked: true, changed: AllShards)
  return Observed(tracked: true, changed: if changed: ThisShard else: NoChange)

func topicCounts*(t: ContentTopicProofs, shard: string): array[ProofPercent, int] =
  ## The number of content topics of `shard` per percent range.
  t.shards.withValue(shard, shardTopics):
    return shardTopics.counts
  return default(array[ProofPercent, int])

func trackedTopics*(t: ContentTopicProofs): int =
  return t.tracked

iterator shards*(t: ContentTopicProofs): string =
  for shard in t.shards.keys:
    yield shard

type
  ProofSeen = enum
    WithProof
    WithoutProof

  Migrated* = enum
    MigratedNone = "none" ## no message of the content topic has a proof
    MigratedPartial = "partial"
    MigratedFull = "full" ## every message of the content topic has a proof

  ContentTopicMigration* = object
    ## The content topics of each shard since the last flush, with whether
    ## their messages had a proof.
    maxTopics: int
    tracked: int
    shards: Table[string, Table[uint64, set[ProofSeen]]]

func init*(T: type ContentTopicMigration, maxTopics = DefaultMaxTopics): T =
  return ContentTopicMigration(maxTopics: maxTopics)

func migration(seen: set[ProofSeen]): Migrated =
  if WithoutProof notin seen:
    return MigratedFull
  if WithProof notin seen:
    return MigratedNone
  return MigratedPartial

func observe*(
    t: var ContentTopicMigration, shard: string, contentTopic: string, hasProof: bool
) =
  ## Records one message. `shard` must come from a fixed set of values.
  let
    key = topicKey(contentTopic)
    seen = if hasProof: WithProof else: WithoutProof

  t.shards.withValue(shard, topics):
    topics[].withValue(key, flags):
      flags[].incl(seen)
      return

  if t.tracked >= t.maxTopics:
    return
  t.shards.mgetOrPut(shard, default(Table[uint64, set[ProofSeen]]))[key] = {seen}
  t.tracked.inc()

func flush*(t: var ContentTopicMigration): Table[string, array[Migrated, int]] =
  ## Counts the content topics of each shard by `Migrated` and empties the table.
  var counts: Table[string, array[Migrated, int]]
  for shard, topics in t.shards:
    var shardCounts: array[Migrated, int]
    for seen in topics.values:
      shardCounts[migration(seen)].inc()
    counts[shard] = shardCounts

  # `clear` keeps the slots of the tables. `reset` frees them.
  t.shards.reset()
  t.tracked = 0
  return counts

{.pop.}
