## Tells, per shard, how many content topics have all, some or none of their
## messages with an RLN proof, between two flushes.
##
## The table holds one entry per content topic, keyed by a hash of its name, so
## the size of an entry does not depend on the name. No name is kept.

{.push raises: [].}

import std/tables, stew/endians2, nimcrypto/sha2

const DefaultMaxTopics* = 40_000
  ## An entry takes a `Table` slot of 24 bytes. One shard with every entry
  ## takes 65536 slots, about 1.5 MB.

type
  ProofSeen {.pure.} = enum
    WithProof
    WithoutProof

  Migrated* {.pure.} = enum
    None = "none" ## no message of the content topic has a proof
    Partial = "partial"
    Full = "full" ## every message of the content topic has a proof

  ContentTopicMigration* = object
    ## The content topics of each shard since the last flush, with whether
    ## their messages had a proof.
    maxTopics: int
    tracked: int
    shards: Table[string, Table[uint64, set[ProofSeen]]]

func topicKey(contentTopic: string): uint64 =
  ## A peer cannot pick two names with the same key, as it can for `hash`.
  let digest = sha256.digest(contentTopic)
  return uint64.fromBytesLE(digest.data.toOpenArray(0, 7))

func init*(T: type ContentTopicMigration, maxTopics = DefaultMaxTopics): T =
  return ContentTopicMigration(maxTopics: maxTopics)

func migration(seen: set[ProofSeen]): Migrated =
  if ProofSeen.WithoutProof notin seen:
    return Migrated.Full
  if ProofSeen.WithProof notin seen:
    return Migrated.None
  return Migrated.Partial

func observe*(
    t: var ContentTopicMigration, shard: string, contentTopic: string, hasProof: bool
) =
  ## Records one message. `shard` must come from a fixed set of values.
  let
    key = topicKey(contentTopic)
    seen = if hasProof: ProofSeen.WithProof else: ProofSeen.WithoutProof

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
