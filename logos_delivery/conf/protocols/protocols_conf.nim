## Which protocols a node runs, each with its own settings. The clients are
## always mounted, so only the services have a switch.

{.push raises: [].}

import results
from logos_delivery/api/conf/modes import LogosDeliveryMode, protocolFlags
import ./[lightpush_conf, filter_conf, store_conf, mix_conf]

export lightpush_conf, filter_conf, store_conf, mix_conf, LogosDeliveryMode

type ProtocolsConf* = object
  relay*: bool
  lightpush*: LightpushConf
  filter*: FilterConf
  store*: StoreConf
  mix*: MixConf ## `enabled`: Mix is mounted; on a relay node, a Mix hop too.

func lightpushService*(self: ProtocolsConf): bool =
  ## Lightpush is served over relay.
  return self.lightpush.enabled and self.relay

func init*(T: typedesc[ProtocolsConf], mode: LogosDeliveryMode): ProtocolsConf =
  ## The protocols `mode` runs, from the same flags the mode sets on the CLI
  ## config (`protocolFlags`). Peer exchange and discv5 live in
  ## `DiscoveryNodeConf` and `DiscoveryNetworkConf`, both on by default.
  let flags = protocolFlags(mode)
  return ProtocolsConf(
    relay: flags.relay.get(false),
    lightpush: LightpushConf(enabled: flags.lightpush.get(false)),
    filter: FilterConf(enabled: flags.filter.get(false)),
    store: StoreConf(enabled: flags.store.get(false)),
  )

func edge*(T: typedesc[ProtocolsConf]): ProtocolsConf =
  ## Serves none of these protocols and uses the clients. The node still serves
  ## peer exchange unless `DiscoveryNodeConf.peerExchange` is false.
  return ProtocolsConf.init(LogosDeliveryMode.Edge)

func core*(T: typedesc[ProtocolsConf]): ProtocolsConf =
  ## A service node: relay, and lightpush and filter for edge nodes.
  return ProtocolsConf.init(LogosDeliveryMode.Core)

func storeNode*(T: typedesc[ProtocolsConf]): ProtocolsConf =
  ## A core node that also serves store and syncs it with its peers. (`store`
  ## would clash with the field.) Store sync requires at least one shard: use a
  ## preset or auto-sharding in `NetworkConf`, or set `SubscriptionsConf.shards`.
  var protocols = ProtocolsConf.core()
  protocols.store.enabled = true
  protocols.store.sync = Opt.some(StoreSyncConf())
  return protocols

func all*(T: typedesc[ProtocolsConf]): ProtocolsConf =
  ## Every service: a store node that is a mix node too. Like `storeNode()`,
  ## store sync requires at least one shard.
  var protocols = ProtocolsConf.storeNode()
  protocols.mix.enabled = true
  return protocols

{.pop.}
