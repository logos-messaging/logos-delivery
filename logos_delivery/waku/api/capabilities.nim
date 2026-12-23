## Waku layer API - what the kernel mounted, for the layers above it.
{.push raises: [].}

import logos_delivery/conf/protocols/protocols_conf
import logos_delivery/waku/waku
import logos_delivery/waku/node/waku_node

type KernelCapability* {.pure.} = enum
  ## The optional protocols that the messaging layer uses. The lightpush, filter
  ## and store clients are always mounted, so they are not listed. Node services
  ## and RLN are not listed either.
  Relay ## Publishes and receives through the gossipsub mesh.
  Mix ## Mix is mounted. `mixUnusable` tells whether it can carry a message now.

func capabilities*(conf: ProtocolsConf): set[KernelCapability] =
  ## The protocols a node built from `conf` mounts.
  var caps: set[KernelCapability]
  if conf.relay:
    caps.incl(KernelCapability.Relay)
  if conf.mix.enabled:
    caps.incl(KernelCapability.Mix)
  return caps

func capabilities*(self: Waku): set[KernelCapability] =
  ## The capabilities whose protocol the node mounted.
  var caps: set[KernelCapability]
  if not self.node.wakuRelay.isNil():
    caps.incl(KernelCapability.Relay)
  if not self.node.wakuMix.isNil():
    caps.incl(KernelCapability.Mix)
  return caps

type ReceivePath* {.pure.} = enum
  Relay ## The node's own relay mesh.
  Filter ## Filter service peers, on a node without relay.

func receivePath*(self: set[KernelCapability]): ReceivePath =
  ## The path the node receives through: relay when it relays, else filter.
  if KernelCapability.Relay in self:
    return ReceivePath.Relay
  return ReceivePath.Filter

{.pop.}
