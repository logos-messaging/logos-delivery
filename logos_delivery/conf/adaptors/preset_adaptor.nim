## Network presets as `NetworkConf` values.

{.push raises: [].}

import results, chronicles
import
  logos_delivery/waku/factory/preset_registry,
  logos_delivery/waku/common/utils/parse_size_units,
  logos_delivery/waku/waku_mix/protocol,
  tools/confutils/entry_nodes,
  ../network_conf

logScope:
  topics = "conf preset"

proc entryStaticNodes*(entryNodes: seq[string]): seq[string] =
  ## The multiaddrs that `entryNodes` dials, the ones of its ENRs included. A
  ## preset's entry nodes are checked when it is registered.
  let processed = processEntryNodes(entryNodes).valueOr:
    return @[]
  return processed[2]

proc presetMixNodes*(p: NetworkPresetConf, keyRotation: bool): seq[MixNodePubInfo] =
  ## A node that rotates its mix key takes mix keys from discovery only.
  if keyRotation:
    return @[]
  var mixNodes: seq[MixNodePubInfo]
  for entry in p.mixnodes:
    let mixNode = parseMixNode(entry).valueOr:
      # A preset entry is compiled in: a malformed one is the node's own fault.
      error "Skipping a malformed mix node in the network conf",
        entry = entry, error = error
      continue
    mixNodes.add(mixNode)
  return mixNodes

proc toNetworkConf*(p: NetworkPresetConf): Result[NetworkConf, string] =
  let maxMessageSizeBytes = parseMsgSize(p.maxMessageSize).valueOr:
    return err("invalid max message size in preset: " & error)

  var kadBootstrapNodes = p.kadBootstrapNodes
  # Kademlia also bootstraps from the entry nodes, so that a preset whose entry
  # nodes are plain multiaddrs does not start with empty buckets.
  if p.enableKadDiscovery:
    kadBootstrapNodes.add(entryStaticNodes(p.entryNodes))

  return ok(
    NetworkConf(
      clusterId: p.clusterId,
      sharding: p.shardingConf,
      maxMessageSizeBytes: maxMessageSizeBytes,
      extraListenShards: p.extraListenShards,
      entryNodes: p.entryNodes,
      storeNodes: p.storeNodes,
      discovery: DiscoveryNetworkConf(
        discv5: p.discv5Discovery,
        kademlia: p.enableKadDiscovery,
        rendezvous: p.rendezvous,
        kadBootstrapNodes: kadBootstrapNodes,
        discv5BootstrapNodes: p.discv5BootstrapNodes,
      ),
      rln:
        if p.rlnRelay:
          RlnNetworkConf(
            required: true,
            validation: not p.rlnDisableValidation,
            ethContractAddress: p.rlnRelayEthContractAddress,
            chainId: p.rlnRelayChainId,
            dynamic: p.rlnRelayDynamic,
            epochSizeSec: p.rlnEpochSizeSec,
            userMessageLimit: p.rlnRelayUserMessageLimit,
          )
        else:
          RlnNetworkConf(validation: not p.rlnDisableValidation),
      mix: MixNetworkConf(
        enabled: p.mix,
        nodes: p.presetMixNodes(p.mixKeyRotation),
        keyRotation: p.mixKeyRotation,
      ),
    )
  )

proc preset*(T: type NetworkConf, name: string): Result[NetworkConf, string] =
  ## The network of the preset `name`, built-in or registered.
  let presetConf = (?lookupPreset(name)).valueOr:
    return err("unknown network preset: " & name)
  return presetConf.toNetworkConf()

{.pop.}
