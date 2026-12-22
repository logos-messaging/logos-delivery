## The network's Mix settings.

{.push raises: [].}

import logos_delivery/waku/waku_mix/protocol

export MixNodePubInfo

const DefaultMixRlnIdentifierHex* =
  "6d69782d726c6e2d7370616d2d70726f74656374696f6e2f7631000000000000"
  ## "mix-rln-spam-protection/v1" in hex, zero-padded to 32 bytes. It tags the
  ## RLN proofs of Mix, so they never pass for another RLN application's.

type MixNetworkConf* = object
  enabled*: bool
    ## The network runs Mix. It mounts nothing by itself: the CLI and JSON mapping
    ## copies it to `ProtocolsConf.mix.enabled`, which mounts Mix, unless `mix` is
    ## set. The mount reads it only to choose NOTICE vs WARN without Mix RLN.
  nodes*: seq[MixNodePubInfo]
  keyRotation*: bool
    ## Every node of the network must do the same; `nodes` is then unused.
    ## See: https://lip.logos.co/anoncomms/raw/mix-key-rotation.html
  rlnIdentifierHex*: string = DefaultMixRlnIdentifierHex
  rlnMetadataTopic*: string

{.pop.}
