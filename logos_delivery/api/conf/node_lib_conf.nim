## The kernel options of the `create_node` JSON, and their translation to the
## per-layer configs. `NodeCliConf` has the ones of the node app.

import results, chronos, confutils, confutils/defs, confutils/std/net
import
  logos_delivery/waku/common/logging,
  logos_delivery/waku/waku_mix,
  logos_delivery/api/conf/
    [kernel_options, kernel_conf_from_options, logos_delivery_conf, modes]

export kernel_options, kernel_conf_from_options, logos_delivery_conf

type NodeLibConf* = object of KernelOptions

proc defaultNodeLibConf*(): Result[NodeLibConf, string] =
  ## The defaults of a kernel-only node. The protocol flags stay unset.
  try:
    let conf = NodeLibConf.load(version = "", cmdLine = @[])
    return ok(conf)
  except CatchableError:
    return err("could not load the library defaults: " & getCurrentExceptionMsg())

proc defaultMessagingLibConf*(): Result[NodeLibConf, string] =
  ## The defaults of a node with the Messaging API: ephemeral ports, and no
  ## protocol flag, so that the mode sets them.
  var conf = defaultNodeLibConf().valueOr:
    return err("could not load the kernel defaults: " & error)
  conf.tcpPort = Port(0)
  conf.discv5UdpPort = Port(0)
  conf.websocketPort = Port(0)
  return ok(conf)

proc init*(
    T: type LogosDeliveryConf, conf: NodeLibConf
): Result[LogosDeliveryConf, string] =
  ## A kernel-only node, from `conf` as-is.
  let kernel = KernelConf.init(conf).valueOr:
    return err("invalid kernel-only config: " & error)
  return ok(LogosDeliveryConf(kernelConf: kernel))

proc init*(
    T: type LogosDeliveryConf,
    conf: NodeLibConf,
    mode: LogosDeliveryMode,
    messaging = Opt.none(MessagingConf),
): Result[LogosDeliveryConf, string] =
  ## A node with the Messaging API: `mode` shapes the protocol flags of `conf`.
  ## Without `messaging` the node takes `MessagingConf()`.
  var expanded = conf
  applyMode(expanded, mode)
  let kernel = KernelConf.init(expanded).valueOr:
    return err("invalid kernel config of a messaging node: " & error)
  return ok(
    LogosDeliveryConf(
      kernelConf: kernel, messagingConf: Opt.some(messaging.get(MessagingConf()))
    )
  )
