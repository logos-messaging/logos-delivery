## Which protocols a node runs, each with its own settings. The clients are
## always mounted, so only the services have a switch.

{.push raises: [].}

import ./[lightpush_conf, filter_conf, store_conf, mix_conf]

export lightpush_conf, filter_conf, store_conf, mix_conf

type ProtocolsConf* = object
  relay*: bool
  lightpush*: LightpushConf
  filter*: FilterConf
  store*: StoreConf
  mix*: MixConf ## `enabled`: Mix is mounted; on a relay node, a Mix hop too.

func lightpushService*(self: ProtocolsConf): bool =
  ## Lightpush is served over relay.
  return self.lightpush.enabled and self.relay

{.pop.}
