## How many peers this node keeps, and of which kind.

{.push raises: [].}

type PeerManagerConf* = object
  maxConnections*: int = 150
  relayServiceRatio*: string = "50:50"
  colocationLimit*: int = 5
  relayShardedPeerManagement*: bool
  peerPersistence*: bool

{.pop.}
