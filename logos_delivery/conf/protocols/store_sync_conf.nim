## Store sync: how often this node reconciles its store with its peers.

{.push raises: [].}

type StoreSyncConf* {.requiresInit.} = object
  rangeSec*: uint32
  intervalSec*: uint32
  relayJitterSec*: uint32

{.pop.}
