{.used.}

import results, std/[sequtils, tables], testutils/unittests

import logos_delivery/waku/waku_core/topics, ../../testlib/[wakucore, tables, testutils]

const GenerationZeroShardsCount = 8
const ClusterId = 1

suite "Autosharding":
  const
    pubsubTopic13 = "/waku/2/rs/1/3"
    contentTopicShort = "/toychat/2/huilong/proto"
    contentTopicFull = "/0/toychat/2/huilong/proto"
    contentTopicShort2 = "/toychat2/2/huilong/proto"
    contentTopicFull2 = "/0/toychat2/2/huilong/proto"
    contentTopicShort3 = "/toychat/2/huilong/proto2"
    contentTopicFull3 = "/0/toychat/2/huilong/proto2"
    contentTopicFull4 = "/0/toychat/4/huilong/proto2"
    contentTopicFull5 = "/1/toychat/2/huilong/proto"
    contentTopicInvalid = "/1/toychat/2/huilong/proto"

  suite "getGenZeroShard":
    test "Generate Gen0 Shard":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)

      # Given two valid topics
      let
        nsContentTopic1 = NsContentTopic.parse(contentTopicShort).value()
        nsContentTopic2 = NsContentTopic.parse(contentTopicFull).value()
        nsContentTopic3 = NsContentTopic.parse(contentTopicShort2).value()
        nsContentTopic4 = NsContentTopic.parse(contentTopicFull2).value()
        nsContentTopic5 = NsContentTopic.parse(contentTopicShort3).value()
        nsContentTopic6 = NsContentTopic.parse(contentTopicFull3).value()
        nsContentTopic7 = NsContentTopic.parse(contentTopicShort3).value()
        nsContentTopic8 = NsContentTopic.parse(contentTopicFull3).value()
        nsContentTopic9 = NsContentTopic.parse(contentTopicFull4).value()
        nsContentTopic10 = NsContentTopic.parse(contentTopicFull5).value()

      # When we generate a gen0 shard from them
      let
        shard1 = sharding.getGenZeroShard(nsContentTopic1)
        shard2 = sharding.getGenZeroShard(nsContentTopic2)
        shard3 = sharding.getGenZeroShard(nsContentTopic3)
        shard4 = sharding.getGenZeroShard(nsContentTopic4)
        shard5 = sharding.getGenZeroShard(nsContentTopic5)
        shard6 = sharding.getGenZeroShard(nsContentTopic6)
        shard7 = sharding.getGenZeroShard(nsContentTopic7)
        shard8 = sharding.getGenZeroShard(nsContentTopic8)
        shard9 = sharding.getGenZeroShard(nsContentTopic9)
        shard10 = sharding.getGenZeroShard(nsContentTopic10)

      # Then the generated shards are valid
      check:
        shard1 == RelayShard(clusterId: ClusterId, shardId: 3)
        shard2 == RelayShard(clusterId: ClusterId, shardId: 3)
        shard3 == RelayShard(clusterId: ClusterId, shardId: 6)
        shard4 == RelayShard(clusterId: ClusterId, shardId: 6)
        shard5 == RelayShard(clusterId: ClusterId, shardId: 3)
        shard6 == RelayShard(clusterId: ClusterId, shardId: 3)
        shard7 == RelayShard(clusterId: ClusterId, shardId: 3)
        shard8 == RelayShard(clusterId: ClusterId, shardId: 3)
        shard9 == RelayShard(clusterId: ClusterId, shardId: 7)
        shard10 == RelayShard(clusterId: ClusterId, shardId: 3)

    test "Generate Gen0 Shard with explicit shards":
      # Given a sharding over explicit shard ids
      let sharding = Sharding.init(ClusterId, @[10'u16, 11, 12, 13, 14, 15, 16, 17])

      let
        nsContentTopic1 = NsContentTopic.parse(contentTopicShort).value()
          # hashes to index 3
        nsContentTopic3 = NsContentTopic.parse(contentTopicShort2).value()
          # hashes to index 6
        nsContentTopic9 = NsContentTopic.parse(contentTopicFull4).value()
          # hashes to index 7

      # When we generate gen0 shards from them
      let
        shard1 = sharding.getGenZeroShard(nsContentTopic1)
        shard3 = sharding.getGenZeroShard(nsContentTopic3)
        shard9 = sharding.getGenZeroShard(nsContentTopic9)

      # Then the computed index selects the shard id
      check:
        shard1 == RelayShard(clusterId: ClusterId, shardId: 13)
        shard3 == RelayShard(clusterId: ClusterId, shardId: 16)
        shard9 == RelayShard(clusterId: ClusterId, shardId: 17)

    test "A single-shard cluster lands on its shard":
      let sharding = Sharding.init(16, @[32'u16])

      check:
        sharding.getShard(contentTopicShort).value() ==
          RelayShard(clusterId: 16, shardId: 32)

  suite "getShard from NsContentTopic":
    test "Generate Gen0 Shard with topic.generation==none":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)

      # When we get a shard from a topic without generation
      let shard = sharding.getShard(NsContentTopic.parse(contentTopicShort).value())

      # Then the generated shard is valid
      check:
        shard.value() == RelayShard(clusterId: ClusterId, shardId: 3)

    test "Generate Gen0 Shard with topic.generation==0":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When we get a shard from a gen0 topic
      let shard = sharding.getShard(NsContentTopic.parse(contentTopicFull).value())

      # Then the generated shard is valid
      check:
        shard.value() == RelayShard(clusterId: ClusterId, shardId: 3)

    test "Generate Gen0 Shard with topic.generation==other":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When we get a shard from ain invalid content topic
      let shard = sharding.getShard(NsContentTopic.parse(contentTopicInvalid).value())

      # Then the generated shard is valid
      check:
        shard.error() == "Generation > 0 are not supported yet"

  suite "getShard from ContentTopic":
    test "Generate Gen0 Shard with topic.generation==none":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When we get a shard from it
      let shard = sharding.getShard(contentTopicShort)

      # Then the generated shard is valid
      check:
        shard.value() == RelayShard(clusterId: ClusterId, shardId: 3)

    test "Generate Gen0 Shard with topic.generation==0":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When we get a shard from it
      let shard = sharding.getShard(contentTopicFull)

      # Then the generated shard is valid
      check:
        shard.value() == RelayShard(clusterId: ClusterId, shardId: 3)

    test "Generate Gen0 Shard with topic.generation==other":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When we get a shard from it
      let shard = sharding.getShard(contentTopicInvalid)

      # Then the generated shard is valid
      check:
        shard.error() == "Generation > 0 are not supported yet"

    test "Generate Gen0 Shard invalid topic":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When we get a shard from it
      let shard = sharding.getShard("invalid")

      # Then the generated shard is valid
      check:
        shard.error() == "invalid format: content-topic 'invalid' must start with slash"

  suite "getShardsFromContentTopics":
    test "contentTopics is ContentTopic":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When calling with contentTopic as string
      let topicMap = sharding.getShardsFromContentTopics(contentTopicShort)

      # Then the topicMap is valid
      check:
        topicMap.value() == {pubsubTopic13: @[contentTopicShort]}

    test "contentTopics is seq[ContentTopic]":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When calling with contentTopic as string seq
      let topicMap =
        sharding.getShardsFromContentTopics(@[contentTopicShort, contentTopicShort3])

      # Then the topicMap is valid
      check:
        topicMap.value() == {pubsubTopic13: @[contentTopicShort, contentTopicShort3]}

    test "content parse error":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When calling with an invalid content topic
      let topicMap = sharding.getShardsFromContentTopics("invalid")

      # Then the topicMap is valid
      check:
        topicMap.error() ==
          "Cannot parse content topic: invalid format: content-topic 'invalid' must start with slash"

    test "shard deduction error":
      let sharding = Sharding.init(ClusterId, GenerationZeroShardsCount)
      # When calling with a content topic that cannot be autosharded
      let topicMap = sharding.getShardsFromContentTopics(contentTopicInvalid)

      # Then the topicMap is valid
      check:
        topicMap.error() ==
          "Cannot deduce shard from content topic: Generation > 0 are not supported yet"

    xtest "catchable error on add to topicMap":
      # TODO: Trigger a CatchableError or mock
      discard

  suite "getShard with no shards":
    test "returns an error instead of dividing by zero":
      let sharding = Sharding.init(ClusterId, 0'u32)

      check:
        sharding.getShard(contentTopicShort).isErr()
        sharding.getShard(contentTopicFull).isErr()
        sharding.getShardsFromContentTopics(contentTopicShort).isErr()

suite "ShardIds":
  test "a range keeps its count and gives each id in order":
    let shards = ShardIds.init(4'u32)

    check:
      shards.len == 4
      shards[0] == 0
      shards[3] == 3
      3'u16 in shards
      4'u16 notin shards
      toSeq(shards) == @[0'u16, 1, 2, 3]
      not shards.hasDuplicates()

  test "the list [0..n-1] becomes the range of count n":
    check:
      ShardIds.init(@[0'u16, 1, 2]) == ShardIds.init(3'u32)
      ShardIds.init(newSeq[uint16]()) == ShardIds()

  test "a list keeps its ids in their order":
    let shards = ShardIds.init(@[32'u16, 64, 7])

    check:
      shards.len == 3
      shards[0] == 32
      shards[2] == 7
      64'u16 in shards
      0'u16 notin shards
      toSeq(shards) == @[32'u16, 64, 7]
      ShardIds.init(@[1'u16, 0]) != ShardIds.init(2'u32)

  test "a list with a repeated id has duplicates":
    check:
      ShardIds.init(@[32'u16, 32]).hasDuplicates()
      not ShardIds.init(@[32'u16, 64]).hasDuplicates()

  test "text of a range is short and text of a list gives each id":
    check:
      $ShardIds() == "[]"
      $ShardIds.init(1'u32) == "[0]"
      $ShardIds.init(8'u32) == "[0..7]"
      $ShardIds.init(MaxShardIdCount) == "[0..65535]"
      $ShardIds.init(@[32'u16]) == "[32]"
      $ShardIds.init(@[32'u16, 64]) == "[32, 64]"

  test "all the uint16 shard ids are a range with a short text":
    let sharding = Sharding.init(ClusterId, MaxShardIdCount)

    check:
      sharding.shards.len == 65536
      sharding.shards[65535] == 65535
      65535'u16 in sharding.shards
      $sharding.shards == "[0..65535]"
      sharding.getShard("/myapp/1/latest/proto").value() ==
        RelayShard(clusterId: ClusterId, shardId: 18728)
