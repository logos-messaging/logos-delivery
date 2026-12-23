## Mix: whether this node runs it, and with which key.

{.push raises: [].}

import results

type MixConf* = object
  enabled*: bool
  mixKey*: Opt[string] ## Hex mix private key. Unset: a new one.
  allowAllAddresses*: bool
  rlnRegistryId*: string ## Mix RLN off when empty.

{.pop.}
