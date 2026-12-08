## The kernel config: the network, the protocols this node runs and its own
## settings.

{.push raises: [].}

import results
import ./[network_conf, protocols_conf, node_conf]

export network_conf, protocols_conf, node_conf

type KernelConf* = object
  network*: NetworkConf
  protocols*: ProtocolsConf
  node*: NodeConf

func validate*(conf: KernelConf): Result[void, string] =
  ## Checks what each part alone cannot.
  let sharding = conf.network.sharding
  if sharding.kind == AutoSharding:
    for shard in conf.node.subscriptions.shards:
      if shard notin sharding.shards:
        return err("subscribed shard is not a shard of the network: " & $shard)
  if conf.node.transport.nat == NatExtIp and conf.node.transport.natExtIp.isNone():
    return err("NAT strategy extip needs natExtIp")
  if conf.protocols.store.sync.enabled and not conf.protocols.store.enabled:
    return err("store sync needs store")
  return ok()

func init*(
    T: type KernelConf, network: NetworkConf, protocols: ProtocolsConf, node: NodeConf
): Result[KernelConf, string] =
  let conf = KernelConf(network: network, protocols: protocols, node: node)
  conf.validate().isOkOr:
    return err("invalid kernel config: " & error)
  return ok(conf)

{.pop.}
