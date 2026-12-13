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
  ## Checks what each part alone cannot. The values are checked one by one when
  ## the kernel reads them.
  let sharding = conf.networkConf.sharding
  if sharding.kind == AutoSharding:
    if sharding.shards.hasDuplicates():
      return err("the network repeats a shard: " & $sharding.shards)
    for shard in conf.nodeConf.subscriptions.shards:
      if shard notin sharding.shards:
        return err("subscribed shard is not a shard of the network: " & $shard)
  if conf.nodeConf.transport.nat == NatExtIp and
      conf.nodeConf.transport.natExtIp.isNone():
    return err("NAT strategy extip needs natExtIp")
  if conf.nodeConf.discovery.kademliaInPlugin and not conf.networkConf.discovery.kademlia:
    return err("Kademlia in a plugin needs the network to run Kademlia")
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
