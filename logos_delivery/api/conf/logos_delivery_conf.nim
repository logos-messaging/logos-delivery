{.push raises: [].}

import results

import logos_delivery/api/conf/modes
import logos_delivery/conf/kernel_conf as layer_kernel_conf
import logos_delivery/conf/messaging_conf as layer_messaging_conf

export modes, layer_kernel_conf, layer_messaging_conf

type LogosDeliveryConf* = object
  ## Aggregates the per-layer config objects. A layer is mounted iff its config
  ## is present.
  kernelConf*: KernelConf
  messagingConf*: Opt[MessagingConf]

{.pop.}
