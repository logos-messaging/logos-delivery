## Store: whether this node serves it, its sync, and the peers it queries.

{.push raises: [].}

import results
import ./store_sync_conf

export store_sync_conf

type StoreConf* = object
  enabled*: bool
  configuredStoreNodesOnly*: bool
    ## Query only the network's store nodes and `storeNode`, never a discovered one.
  sync*: Opt[StoreSyncConf] ## Unset: no store sync.
  storeNode*: string ## The peer to query, instead of a chosen one.

{.pop.}
