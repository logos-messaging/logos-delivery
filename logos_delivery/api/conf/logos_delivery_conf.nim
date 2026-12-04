{.push raises: [].}

import std/net
import results

import logos_delivery/api/conf/modes
import logos_delivery/api/conf/messaging_conf
import logos_delivery/api/conf/channels_conf

export modes, messaging_conf, channels_conf

type LogosDeliveryConf* = object
  ## Aggregates the per-layer config objects. A layer is mounted iff its config
  ## is present.
  kernelConf*: KernelConf
  messagingConf*: Opt[MessagingClientConf]
  channelsConf*: Opt[ReliableChannelManagerConf]

proc init*(T: type LogosDeliveryConf, kernelConf: KernelConf): LogosDeliveryConf =
  return LogosDeliveryConf(kernelConf: kernelConf)

proc init*(
    T: type LogosDeliveryConf,
    kernelConf: KernelConf,
    messagingConf: MessagingClientConf,
    channelsConf: Opt[ReliableChannelManagerConf],
): ConfResult[LogosDeliveryConf] =
  ## A node with the Messaging API. An anonymity level above `None` mounts mix,
  ## because the send path can use only a mix that the node mounts. Without a
  ## level the node takes `presetAnonymityLevel(preset)`, unless it sets
  ## `mix=false`: then the level is `None`.
  var kernel = WakuNodeConf(kernelConf)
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
  return ok(
    LogosDeliveryConf(
      kernelConf: KernelConf(kernel),
      messagingConf: Opt.some(messaging),
      channelsConf: channelsConf,
    )
  )

proc libraryKernelConf*(): ConfResult[WakuNodeConf] =
  ## The kernel defaults of a library node: protocol flags unset, so that a mode
  ## can set them, ports auto-allocated, QUIC on and websocket off.
  var conf = ?defaultKernelConf(modeFlags = ModeProtocolFlags())
  conf.tcpPort = Port(0)
  conf.discv5UdpPort = Port(0)
  conf.websocketPort = Port(0)
  conf.websocketSupport = false
  conf.quicSupport = true
  return ok(conf)

proc init*(
    T: type LogosDeliveryConf,
    entryLayer: EntryLayer = EntryLayer.channels,
    mode: LogosDeliveryMode,
    preset: string,
    messagingOverrides: MessagingClientConf,
    channelsOverrides: ReliableChannelManagerConf,
    kernelConfArg: Opt[KernelConf] = Opt.none(KernelConf),
): ConfResult[LogosDeliveryConf] =
  ## Structured (preset + overrides) entry: `mode` and `preset` shape the kernel
  ## conf for every layer, `kernel` included - it just yields no upper layers.
  ## Fields set in `kernelConfArg` win over `mode` and `preset`.
  ## `init(kernelConf)` is the raw entry that takes a caller's config as-is.
  var kernelConf =
    if kernelConfArg.isSome():
      WakuNodeConf(kernelConfArg.get())
    else:
      ?libraryKernelConf()
  # Before the mode, so that the mode sees the preset.
  if preset.len > 0:
    kernelConf.preset = preset
  applyMode(kernelConf, mode)
  let effectivePreset = kernelConf.preset
  # The plugin-hosted kademlia and the in-process one are two hosts of one
  # protocol, and the node refuses to run both. Choosing the plugin turns the
  # in-process one off, explicitly, so that a preset enabling it cannot put it
  # back: `checkSetPresetValueToField` leaves an already-set field alone.
  if kernelConf.pluginKadDiscovery == Opt.some(true):
    kernelConf.enableKadDiscovery = Opt.some(false)
  applyModeFlags(kernelConf, DefaultKernelModeFlags)

  if entryLayer == EntryLayer.kernel:
    return ok(LogosDeliveryConf.init(KernelConf(kernelConf)))
  return LogosDeliveryConf.init(
    KernelConf(kernelConf),
    merge(?resolvePreset(effectivePreset), messagingOverrides),
    if entryLayer == EntryLayer.channels:
      Opt.some(channelsOverrides)
    else:
      Opt.none(ReliableChannelManagerConf),
  )

{.pop.}
