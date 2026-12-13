## Which protocols a node runs, each with its own settings. The clients are
## always mounted, so only the services have a switch.

{.push raises: [].}

import results
import logos_delivery/api/conf/modes

export modes

type
  LightpushConf* = object
    enabled*: bool
    lightpushNode*: string ## The peer to push through, instead of a chosen one.

  FilterConf* = object
    enabled*: bool
    subscriptionTimeoutSec*: uint16 = 300
    maxPeersToServe*: uint32 = 1000
    maxCriteria*: uint32 = 1000
    filterNode*: string ## The peer to subscribe to, instead of a chosen one.

  StoreSyncConf* = object
    enabled*: bool
    intervalSec*: uint32 = 300
    rangeSec*: uint32 = 3600
    relayJitterSec*: uint32 = 20

  StoreConf* = object
    enabled*: bool
    configuredStoreNodesOnly*: bool
      ## Query only the network's store nodes, never a discovered one.
    sync*: StoreSyncConf
    resume*: bool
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

func edge*(T: typedesc[ProtocolsConf]): T =
  ## Sends through lightpush and receives through filter, as a client of
  ## other nodes. It serves no other node and mounts no Mix.
  T(
    relay: false,
    lightpush: LightpushConf(enabled: false),
    filter: FilterConf(enabled: false),
    store: StoreConf(enabled: false),
    mix: MixConf(enabled: false),
  )

func core*(T: typedesc[ProtocolsConf]): T =
  ## Relays, and serves lightpush and filter to edge nodes.
  T(
    relay: true,
    lightpush: LightpushConf(enabled: true),
    filter: FilterConf(enabled: true),
    store: StoreConf(enabled: false),
    mix: MixConf(enabled: false),
  )

func storeNode*(T: typedesc[ProtocolsConf]): T =
  ## A core node that also stores messages and syncs them with other store
  ## nodes. Not `store`: `ProtocolsConf.store` is the type of the `store` field.
  T(
    relay: true,
    lightpush: LightpushConf(enabled: true),
    filter: FilterConf(enabled: true),
    store: StoreConf(enabled: true, sync: StoreSyncConf(enabled: true)),
    mix: MixConf(enabled: false),
  )

func all*(T: typedesc[ProtocolsConf]): T =
  ## Every service, a Mix hop included.
  T(
    relay: true,
    lightpush: LightpushConf(enabled: true),
    filter: FilterConf(enabled: true),
    store: StoreConf(enabled: true, sync: StoreSyncConf(enabled: true)),
    mix: MixConf(enabled: true),
  )

func init*(T: typedesc[ProtocolsConf], mode: LogosDeliveryMode): T =
  ## The protocols of `mode` only. The mode also serves peer exchange, which is
  ## `NodeConf.discovery.peerExchange`.
  case mode
  of LogosDeliveryMode.Edge:
    T.edge()
  of LogosDeliveryMode.Core:
    T.core()

{.pop.}
