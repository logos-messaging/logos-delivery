## Filter: whether this node serves it, and the peer it subscribes to.

{.push raises: [].}

type FilterConf* = object
  enabled*: bool
  filterNode*: string ## The peer to subscribe to, instead of a chosen one.

{.pop.}
