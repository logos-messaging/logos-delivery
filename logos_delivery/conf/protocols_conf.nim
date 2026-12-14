## Which protocols a node runs, each with its own settings. The clients are
## always mounted, so only the services have a switch.

{.push raises: [].}

import results
from logos_delivery/waku/factory/waku_conf import StoreSyncConf
export StoreSyncConf

type
  LightpushConf* = object
    enabled*: bool
    lightpushNode*: string ## The peer to push through, instead of a chosen one.

  FilterConf* = object
    enabled*: bool
    filterNode*: string ## The peer to subscribe to, instead of a chosen one.

  StoreConf* = object
    enabled*: bool
    configuredStoreNodesOnly*: bool
      ## Query only the network's store nodes, never a discovered one.
    sync*: Opt[StoreSyncConf] ## Unset: no store sync.
    storeNode*: string ## The peer to query, instead of a chosen one.

  MixConf* = object
    enabled*: bool
    mixKey*: Opt[string] ## Hex mix private key. Unset: a new one.
    allowAllAddresses*: bool
    rlnRegistryId*: string ## Mix RLN off when empty.

  ProtocolsConf* = object
    relay*: bool
    lightpush*: LightpushConf
    filter*: FilterConf
    store*: StoreConf
    mix*: MixConf ## `enabled`: Mix is mounted; on a relay node, a Mix hop too.

{.pop.}
