## What every node of a network shares. A preset is a `NetworkConf` value
## (`NetworkConf.preset`, in `adaptors/preset_adaptor`) that a caller may edit.

{.push raises: [].}

import results, stint
import
  logos_delivery/waku/factory/[networks_config, waku_conf],
  logos_delivery/waku/waku_core/message/default_values,
  logos_delivery/waku/waku_mix/protocol

export results, networks_config, ProtectedShard, MixNodePubInfo

const DefaultMixRlnIdentifierHex* =
  "6d69782d726c6e2d7370616d2d70726f74656374696f6e2f7631000000000000"
  ## "mix-rln-spam-protection/v1" in hex, zero-padded to 32 bytes. It tags the
  ## RLN proofs of Mix, so they never pass for another RLN application's.

type
  DiscoveryNetworkConf* = object
    discv5*: bool = true
    kademlia*: bool
    rendezvous*: Opt[bool] ## Unset: on for a relay node without Kademlia.
    kadBootstrapNodes*: seq[string]
      ## Kademlia hosts, on their own port and peer ids, so not entry nodes.
    discv5BootstrapNodes*: seq[string] ## ENRs, on top of those of the entry nodes.

  RlnNetworkConf* = object
    required*: bool
      ## The network's relay nodes run RLN: an unset `enabled` is then on for
      ## a relay node.
    enabled*: Opt[bool] ## Unset: on only when the host registers an RLN plugin.
    validation*: bool = true ## Check the proofs of received messages.
    ethContractAddress*: string
    chainId*: UInt256
    dynamic*: bool = true ## On-chain membership.
    epochSizeSec*: uint64 = 1
    userMessageLimit*: uint64 = 1

  MixNetworkConf* = object
    enabled*: bool ## The network runs Mix.
    nodes*: seq[MixNodePubInfo]
    keyRotation*: bool
      ## Every node of the network must do the same; `nodes` is then unused.
    rlnIdentifierHex*: string = DefaultMixRlnIdentifierHex
    rlnMetadataTopic*: string

  NetworkConf* = object
    clusterId*: uint16
    sharding*: ShardingConf = ShardingConf(kind: StaticSharding)
    maxMessageSizeBytes*: uint64 = DefaultMaxWakuMessageSize
    protectedShards*: seq[ProtectedShard] = @[]
    extraListenShards*: seq[uint16]
      ## Deprecated: removed once Status's shard migration ends.
    entryNodes*: seq[string] ## `enrtree:`, `enr:` or multiaddr entries.
    storeNodes*: seq[string]
    discovery*: DiscoveryNetworkConf
    rln*: RlnNetworkConf
    mix*: MixNetworkConf

{.pop.}
