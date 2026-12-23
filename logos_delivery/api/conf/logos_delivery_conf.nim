{.push raises: [].}

import results

import logos_delivery/api/conf/modes
import logos_delivery/api/conf/messaging_conf
import logos_delivery/conf/kernel_conf as layer_kernel_conf
import tools/confutils/kernel_conf_from_cli

export modes, messaging_conf, layer_kernel_conf, kernel_conf_from_cli

type LogosDeliveryConf* = object
  ## Aggregates the per-layer config objects. A layer is mounted iff its config
  ## is present.
  kernelConf*: KernelConf
  messagingConf*: Opt[MessagingClientConf]

proc init*(T: type LogosDeliveryConf, kernelConf: KernelConf): LogosDeliveryConf =
  return LogosDeliveryConf(kernelConf: kernelConf)

proc init*(
    T: type LogosDeliveryConf, cli: NodeCliConf
): Result[LogosDeliveryConf, string] =
  return ok(LogosDeliveryConf.init(?KernelConf.init(cli)))

proc init*(
    T: type LogosDeliveryConf, cli: NodeCliConf, messagingConf: MessagingClientConf
): Result[LogosDeliveryConf, string] =
  ## A node with the Messaging API. An anonymity level above `None` mounts mix,
  ## because the send path can use only a mix that the node mounts. Without a
  ## level the node takes `presetAnonymityLevel(preset)`, unless it sets
  ## `mix=false`: then the level is `None`.
  var kernel = cli
  if messagingConf.mix.isSome():
    kernel.mix = messagingConf.mix
  var messaging = messagingConf
  let anonymityLevel =
    if messagingConf.anonymityLevel.isSome():
      messagingConf.anonymityLevel.get()
    elif kernel.mix == Opt.some(false):
      AnonymityLevel.None
    else:
      presetAnonymityLevel(kernel.preset)
  messaging.anonymityLevel = Opt.some(anonymityLevel)
  if anonymityLevel != AnonymityLevel.None:
    if kernel.mix == Opt.some(false):
      return
        err("anonymityLevel=" & $anonymityLevel & " needs mix, but mix=false was set")
    kernel.mix = Opt.some(true)
  if messagingConf.mixKey.isSome():
    kernel.mixkey = messagingConf.mixKey
  if messagingConf.mixNodes.isSome():
    kernel.mixnodes = messagingConf.mixNodes.get()
  if messagingConf.mixRlnRegistryId.isSome():
    kernel.mixRlnRegistryId = messagingConf.mixRlnRegistryId.get()
  if messagingConf.mixRlnIdentifierHex.isSome():
    kernel.mixRlnIdentifierHex = messagingConf.mixRlnIdentifierHex.get()
  if messagingConf.mixRlnMetadataTopic.isSome():
    kernel.mixRlnMetadataTopic = messagingConf.mixRlnMetadataTopic.get()
  if messagingConf.mixAllowAllAddresses.isSome():
    kernel.mixAllowAllAddresses = messagingConf.mixAllowAllAddresses.get()
  if messagingConf.mixKeyRotation.isSome():
    kernel.mixKeyRotation = messagingConf.mixKeyRotation
  return ok(
    LogosDeliveryConf(
      kernelConf: ?KernelConf.init(kernel), messagingConf: Opt.some(messaging)
    )
  )

proc init*(
    T: type LogosDeliveryConf,
    mode: LogosDeliveryMode,
    preset = "",
    messagingOverrides = MessagingClientConf(),
): Result[LogosDeliveryConf, string] =
  ## Structured (preset + overrides) entry for kernel + messaging: `mode` and
  ## `preset` shape the kernel conf. `init(cli)` is the raw, kernel-only
  ## entry that takes a caller's config as-is.
  let kernelConf = ?toWakuNodeConf(messagingOverrides, mode, preset)
  return LogosDeliveryConf.init(kernelConf, messagingOverrides)

{.pop.}
