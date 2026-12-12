{.push raises: [].}

import results

import logos_delivery/api/conf/modes
import logos_delivery/api/conf/messaging_conf
import logos_delivery/api/conf/channels_conf
import logos_delivery/conf/kernel_conf as layer_kernel_conf
import logos_delivery/conf/messaging_conf as layer_messaging_conf
import
  logos_delivery/conf/adaptors/[node_conf_adaptor, waku_conf_adaptor, messaging_adaptor]

export
  modes, messaging_conf, channels_conf, layer_kernel_conf, layer_messaging_conf,
  node_conf_adaptor, waku_conf_adaptor, messaging_adaptor

type LogosDeliveryConf* = object
  ## Aggregates the per-layer config objects. A layer is mounted iff its config
  ## is present.
  kernelConf*: KernelConf
  messagingConf*: Opt[MessagingConf]
  channelsConf*: Opt[ReliableChannelManagerConf]

proc init*(T: type LogosDeliveryConf, kernelConf: KernelConf): LogosDeliveryConf =
  return LogosDeliveryConf(kernelConf: kernelConf)

proc init*(
    T: type LogosDeliveryConf, kernelConf: KernelConfCLI
): ConfResult[LogosDeliveryConf] =
  return ok(LogosDeliveryConf.init(?kernelConf.resolveKernelConf()))

proc init*(
    T: type LogosDeliveryConf,
    kernelConf: KernelConfCLI,
    messagingConf: MessagingClientConf,
    channelsConf: Opt[ReliableChannelManagerConf],
): ConfResult[LogosDeliveryConf] =
  ## A node with the Messaging API. An anonymity level above `None` mounts mix,
  ## because the send path can use only a mix that the node mounts. Without a
  ## level the node takes `presetAnonymityLevel(preset)`, unless it sets
  ## `mix=false`: then the level is `None`.
  var kernel = kernelConf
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
      kernelConf: ?kernel.resolveKernelConf(),
      messagingConf: Opt.some(messaging.toMessagingConf()),
      channelsConf: channelsConf,
    )
  )

proc init*(
    T: type LogosDeliveryConf,
    entryLayer: EntryLayer = EntryLayer.channels,
    mode: LogosDeliveryMode,
    preset: string,
    messagingOverrides: MessagingClientConf,
    channelsOverrides: ReliableChannelManagerConf,
): ConfResult[LogosDeliveryConf] =
  ## Structured (preset + overrides) entry: `mode` and `preset` shape the kernel
  ## conf for every layer, `kernel` included - it just yields no upper layers.
  ## `init(kernelConf)` is the raw entry that takes a caller's config as-is.
  let merged = merge(?resolvePreset(preset), messagingOverrides)
  let kernelConf = ?toWakuNodeConf(merged, mode, preset)
  if entryLayer == EntryLayer.kernel:
    return LogosDeliveryConf.init(kernelConf)
  return LogosDeliveryConf.init(
    kernelConf,
    merged,
    if entryLayer == EntryLayer.channels:
      Opt.some(channelsOverrides)
    else:
      Opt.none(ReliableChannelManagerConf),
  )

{.pop.}
