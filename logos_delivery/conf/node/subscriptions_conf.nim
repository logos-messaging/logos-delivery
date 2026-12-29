## The shards and content topics this node subscribes to.

{.push raises: [].}

type SubscriptionsConf* = object
  shards*: seq[uint16]
    ## Empty: every shard with auto-sharding, no shard with static sharding.
  contentTopics*: seq[string]

{.pop.}
