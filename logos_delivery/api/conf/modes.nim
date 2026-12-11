## Leaf module for the app-level mode / entry-layer enums.
##
## These appear on `LogosDeliveryNodeConf` (in the leaf `tools/confutils/cli_args`), so
## they must live in a module that `cli_args` can import without a cycle — i.e.
## a module that imports nothing from the config/api layers. `logos_delivery_conf`
## re-exports them so consumers still get them from there.

import results

type LogosDeliveryMode* {.pure.} = enum
  ## Drives the kernel-internal protocol mountings. The node CLI rejects a mode
  ## with `--entry-layer=kernel`.
  Edge # client-only node
  Core # full service node

type EntryLayer* {.pure.} = enum
  ## Selects which API layer `LogosDelivery` instantiates.
  kernel # transport kernel only; an explicit `mode` is rejected
  messaging # kernel + messaging client
  channels # kernel + messaging + reliable channels

type ModeProtocolFlags* = object
  ## The protocol flags a mode implies. An unset field means the mode has no
  ## value for that protocol.
  relay*: Opt[bool]
  filter*: Opt[bool]
  lightpush*: Opt[bool]
  store*: Opt[bool]
  discv5Discovery*: Opt[bool]
  peerExchange*: Opt[bool]
  rendezvous*: Opt[bool]
  mix*: Opt[bool]

const CoreModeMix* = Opt.none(bool)
  ## Whether Core mode turns Mix on by itself. Unset: Mix is off until a level
  ## above `None`, a preset or `mix=true` turns it on. `Opt.some(true)` makes
  ## every Core node a mix node, also at the kernel entry, which never reads an
  ## anonymity level.

proc protocolFlags*(mode: LogosDeliveryMode): ModeProtocolFlags =
  ## The single source of what each mode means.
  case mode
  of LogosDeliveryMode.Core:
    ModeProtocolFlags(
      relay: Opt.some(true),
      filter: Opt.some(true),
      lightpush: Opt.some(true),
      discv5Discovery: Opt.some(true),
      peerExchange: Opt.some(true),
      mix: CoreModeMix,
    )
  of LogosDeliveryMode.Edge:
    ModeProtocolFlags(
      peerExchange: Opt.some(true),
      relay: Opt.some(false),
      filter: Opt.some(false),
      lightpush: Opt.some(false),
      store: Opt.some(false),
    )

proc applyModeFlags*[T](conf: var T, flags: ModeProtocolFlags) =
  ## Applies `flags` to any config that has those fields. A tri-state (`Opt`)
  ## field can hold an explicit user value, so it is set only when it is unset;
  ## a plain field holds only defaults, so it is set whenever `flags` has a value.
  template apply(field, value: untyped) =
    when field is Opt[bool]:
      if field.isNone():
        field = value
    else:
      if value.isSome():
        field = value.get()

  apply(conf.relay, flags.relay)
  apply(conf.filter, flags.filter)
  apply(conf.lightpush, flags.lightpush)
  apply(conf.store, flags.store)
  # A network preset decides discv5 for a config that does not set it.
  if conf.preset.len == 0:
    apply(conf.discv5Discovery, flags.discv5Discovery)
  apply(conf.peerExchange, flags.peerExchange)
  apply(conf.rendezvous, flags.rendezvous)
  apply(conf.mix, flags.mix)

proc applyMode*[T](conf: var T, mode: LogosDeliveryMode) =
  ## Applies the mode's protocol flags (`protocolFlags`) to any config that
  ## has those fields.
  applyModeFlags(conf, protocolFlags(mode))

type AnonymityLevel* {.pure.} = enum
  None ## Never use Mix. Send over the plain path, relay then lightpush.
  Preferred
    ## Try Mix first. Take the plain path at once when Mix cannot attempt the
    ## send, or when the message does not fit in one Mix message. Take it after
    ## the Mix window when Mix gets no answer.
    ## After a plain path attempt that may have sent the message, never use Mix again.
  Required
    ## Use Mix only. Never use the plain path. When Mix cannot attempt the send,
    ## keep trying for a short grace (`MixUnusableGrace`), then fail.
    ## A message that does not fit in one Mix message fails at once.

const DefaultAnonymityLevel* = AnonymityLevel.None
  ## The level of a node with the Messaging API that sets none and whose network
  ## preset runs no Mix, in both modes. A level above `None` mounts Mix.

const DefaultP2pReliability* = true

const PresetMixAnonymityLevel* = AnonymityLevel.Preferred
  ## The level of a node that sets none on a network preset that runs Mix
  ## (`NetworkPresetConf.mix`, the `logos.dev` and `logos.test` presets).
  ## An explicit `mix=false` without a level means `None` on any preset.
