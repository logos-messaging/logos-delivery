## Store sync: how often this node reconciles its store with its peers.

{.push raises: [].}

type StoreSyncConf* = object
  rangeSec*: uint32 = 3600
  intervalSec*: uint32 = 300
  relayJitterSec*: uint32 = 20

{.pop.}
