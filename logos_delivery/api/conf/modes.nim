## Leaf module for the mode enum, the protocol flags a mode implies and the
## anonymity level.
##
## `logos_delivery/api/conf/option_values` uses the protocol flags and the anonymity level,
## so this module imports nothing from the config/api layers, to avoid a cycle.
## `logos_delivery_conf` re-exports it.

type LogosDeliveryMode* {.pure.} = enum
  ## Drives the kernel-internal protocol mountings. Only the library takes a
  ## mode; the node CLI sets each protocol flag instead.
  Edge # client-only node
  Core # full service node

type ModeProtocolFlags* = object ## The protocols whose default depends on the mode.
  relay*: bool
  filter*: bool
  lightpush*: bool

func protocolFlags*(mode: LogosDeliveryMode): ModeProtocolFlags =
  ## The single source of what each mode means.
  let isCore = mode == LogosDeliveryMode.Core
  return ModeProtocolFlags(relay: isCore, filter: isCore, lightpush: isCore)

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

const DefaultReliability* = false
  ## Whether a node with the Messaging API that sets no `reliability` confirms
  ## each send against a Store node.

const DefaultAnonymityLevel* = AnonymityLevel.None
  ## The level of a node with the Messaging API that sets none, on any preset
  ## and in both modes. A level above `None` needs a node that mounts Mix.
