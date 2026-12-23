{.push raises: [].}

import results

import logos_delivery/api/conf/modes
import logos_delivery/api/conf/flat_kernel_conf
import logos_delivery/conf/kernel_conf as layer_kernel_conf
import logos_delivery/conf/messaging_conf as layer_messaging_conf
import logos_delivery/api/conf/kernel_conf_from_flat

export
  modes, flat_kernel_conf, layer_kernel_conf, layer_messaging_conf,
  kernel_conf_from_flat

type LogosDeliveryConf* = object
  ## Aggregates the per-layer config objects. A layer is mounted iff its config
  ## is present.
  kernelConf*: KernelConf
  messagingConf*: Opt[MessagingConf]

proc init*(
    T: type LogosDeliveryConf, cli: FlatKernelConf
): Result[LogosDeliveryConf, string] =
  ## A kernel-only node, from `cli` as-is.
  let kernel = KernelConf.init(cli).valueOr:
    return err("invalid kernel-only config: " & error)
  return ok(LogosDeliveryConf(kernelConf: kernel))

proc init*(
    T: type LogosDeliveryConf, cli: FlatKernelConf, messagingConf: MessagingConf
): Result[LogosDeliveryConf, string] =
  ## A node with the Messaging API, from `cli` as-is: no mode is applied.
  let kernel = KernelConf.init(cli).valueOr:
    return err("invalid kernel config of a messaging node: " & error)
  return
    ok(LogosDeliveryConf(kernelConf: kernel, messagingConf: Opt.some(messagingConf)))

proc init*(
    T: type LogosDeliveryConf,
    cli: FlatKernelConf,
    mode: LogosDeliveryMode,
    messaging = Opt.none(MessagingConf),
): Result[LogosDeliveryConf, string] =
  ## A node with the Messaging API: `mode` shapes the protocol flags of `cli`.
  ## Without `messaging` the node takes `MessagingConf()`.
  var expanded = cli
  applyMode(expanded, mode)
  return LogosDeliveryConf.init(expanded, messaging.get(MessagingConf()))

{.pop.}
