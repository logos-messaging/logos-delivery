## This node's RLN membership: credentials and the chain it reads.

{.push raises: [].}

import results

type RlnConf* = object
  userMessageLimit*: Opt[uint64] ## Unset: the network's.
  credPath*: string
  credPassword*: string
  credIndex*: Opt[uint]
  ethClientUrls*: seq[string]

{.pop.}
