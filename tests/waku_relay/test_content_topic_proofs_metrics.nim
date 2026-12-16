{.used.}

import std/tables, testutils/unittests
import logos_delivery/waku/waku_relay/content_topic_proofs_metrics

const
  Shard = "/waku/2/rs/0/0"
  OtherShard = "/waku/2/rs/0/1"

suite "Content topics with and without an RLN proof, between two flushes":
  test "a content topic is full, partial or none by the proofs of its messages":
    var topics = ContentTopicMigration.init()
    topics.observe(Shard, "/app/1/full/proto", hasProof = true)
    topics.observe(Shard, "/app/1/full/proto", hasProof = true)
    topics.observe(Shard, "/app/1/partial/proto", hasProof = true)
    topics.observe(Shard, "/app/1/partial/proto", hasProof = false)
    topics.observe(Shard, "/app/1/none/proto", hasProof = false)

    check topics.flush().getOrDefault(Shard) ==
      [Migrated.None: 1, Migrated.Partial: 1, Migrated.Full: 1]

  test "flush empties the table":
    var topics = ContentTopicMigration.init()
    topics.observe(Shard, "/app/1/a/proto", hasProof = true)
    discard topics.flush()

    # Nothing is left to count
    check topics.flush().len == 0

    # And a content topic starts again from its next message
    topics.observe(Shard, "/app/1/a/proto", hasProof = false)
    check topics.flush().getOrDefault(Shard) ==
      [Migrated.None: 1, Migrated.Partial: 0, Migrated.Full: 0]

  test "a new content topic is left out while the table is full":
    var topics = ContentTopicMigration.init(maxTopics = 2)
    topics.observe(Shard, "/app/1/a/proto", hasProof = true)
    topics.observe(Shard, "/app/1/b/proto", hasProof = true)

    # When the table is full, a new content topic is not counted
    topics.observe(Shard, "/app/1/c/proto", hasProof = false)
    # And a counted content topic still records its messages
    topics.observe(Shard, "/app/1/a/proto", hasProof = false)
    check topics.flush().getOrDefault(Shard) ==
      [Migrated.None: 0, Migrated.Partial: 1, Migrated.Full: 1]

    # After a flush, the new content topic is counted
    topics.observe(Shard, "/app/1/c/proto", hasProof = false)
    check topics.flush().getOrDefault(Shard) ==
      [Migrated.None: 1, Migrated.Partial: 0, Migrated.Full: 0]

  test "the content topics of each shard are counted apart":
    var topics = ContentTopicMigration.init()
    topics.observe(Shard, "/app/1/a/proto", hasProof = true)
    topics.observe(OtherShard, "/app/1/a/proto", hasProof = false)

    let counts = topics.flush()
    check:
      counts.len == 2
      counts.getOrDefault(Shard) ==
        [Migrated.None: 0, Migrated.Partial: 0, Migrated.Full: 1]
      counts.getOrDefault(OtherShard) ==
        [Migrated.None: 1, Migrated.Partial: 0, Migrated.Full: 0]
