## The network's RLN rules: what every relay node of it enforces.

{.push raises: [].}

import results, stint

type RlnNetworkConf* = object
  required*: bool
    ## The network's relay nodes run RLN: an unset `enabled` is then on for
    ## a relay node.
  enabled*: Opt[bool] ## Unset: on only when the host registers an RLN plugin.
  validation*: bool = true ## Check the proofs of received messages.
  ethContractAddress*: string
  chainId*: UInt256
  dynamic*: bool = true ## On-chain membership.
  epochSizeSec*: uint64 = 1
  userMessageLimit*: uint64 = 1

{.pop.}
