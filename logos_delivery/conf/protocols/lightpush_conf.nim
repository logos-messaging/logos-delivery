## Lightpush: whether this node serves it, and the peer it pushes through.

{.push raises: [].}

type LightpushConf* = object
  enabled*: bool
  lightpushNode*: string ## The peer to push through, instead of a chosen one.

{.pop.}
