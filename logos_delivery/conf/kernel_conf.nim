## The kernel config: the network, the protocols this node runs and its own
## settings.

{.push raises: [].}

import results
import ./[network_conf, protocols_conf, node_conf]

export network_conf, protocols_conf, node_conf

type KernelConf* = object
  networkConf*: NetworkConf
  protocolsConf*: ProtocolsConf
  nodeConf*: NodeConf

func validate*(conf: KernelConf): Result[void, string] =
  ## Checks what each part alone cannot.
  let sharding = conf.networkConf.sharding
  if sharding.kind == AutoSharding:
    for shard in conf.nodeConf.subscriptions.shards:
      if shard notin sharding.shards:
        return err("subscribed shard is not a shard of the network: " & $shard)
  if conf.nodeConf.transport.nat == NatExtIp and
      conf.nodeConf.transport.natExtIp.isNone():
    return err("NAT strategy extip needs natExtIp")
  if conf.protocolsConf.store.sync.enabled and not conf.protocolsConf.store.enabled:
    return err("store sync needs store")
  return ok()

func init*(
    T: type KernelConf,
    networkConf: NetworkConf,
    protocolsConf: ProtocolsConf,
    nodeConf: NodeConf,
): Result[KernelConf, string] =
  let conf = KernelConf(
    networkConf: networkConf, protocolsConf: protocolsConf, nodeConf: nodeConf
  )
  conf.validate().isOkOr:
    return err("invalid kernel config: " & error)
  return ok(conf)

{.pop.}
