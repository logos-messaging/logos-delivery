## The `NetworkConf` of a `KernelConfCLI`. The network preset is expanded here:
## a set flag wins, and the preset's lists follow the node's own.

{.push raises: [].}

import results, stint
import
  logos_delivery/waku/common/utils/parse_size_units,
  tools/confutils/cli_args,
  ../kernel_conf,
  ./[preset_adaptor]

proc rejectPresetRlnOverrides(
    n: KernelConfCLI, p: NetworkPresetConf, enabled: Opt[bool]
): Result[void, string] =
  ## A relay node keeps the RLN of a preset that mandates it.
  if not enabled.get(false):
    if p.rlnRelayEthContractAddress == "":
      return ok() # RLN on a host's plugin: a node without one relays without RLN.
    return
      err("network preset mandates RLN relay: cannot relay with rln-relay disabled")
  if n.rlnRelayEthContractAddress != "" and
      n.rlnRelayEthContractAddress != p.rlnRelayEthContractAddress:
    return err(
      "network preset mandates its RLN contract: cannot relay with a different rln-relay-eth-contract-address"
    )
  if n.rlnRelayChainId != 0 and n.rlnRelayChainId.u256 != p.rlnRelayChainId:
    return err(
      "network preset mandates its RLN chain id: cannot relay with a different rln-relay-chain-id"
    )
  if n.rlnRelayDynamic.isSome() and n.rlnRelayDynamic.get() != p.rlnRelayDynamic:
    return err(
      "network preset mandates its RLN membership mode: cannot relay with a different rln-relay-dynamic"
    )
  if n.rlnEpochSizeSec.isSome() and n.rlnEpochSizeSec.get() != p.rlnEpochSizeSec:
    return err(
      "network preset mandates its RLN epoch size: cannot relay with a different rln-relay-epoch-sec"
    )
  return ok()

proc toRlnNetworkConf(
    n: KernelConfCLI, preset: Opt[NetworkPresetConf]
): Result[RlnNetworkConf, string] =
  ## The preset's RLN applies to a relay node only.
  var rln = RlnNetworkConf(enabled: n.rlnRelay)
  if preset.isSome():
    let p = preset.get()
    rln.validation = not p.rlnDisableValidation
    if n.relay.get(false) and p.rlnRelay:
      if not (p.rlnRelayEthContractAddress == "" and n.rlnRelay == Opt.some(false)):
        rln.enabled = Opt.some(n.rlnRelay.get(true))
        rln.ethContractAddress = p.rlnRelayEthContractAddress
        rln.chainId = p.rlnRelayChainId
        rln.dynamic = p.rlnRelayDynamic
        rln.epochSizeSec = p.rlnEpochSizeSec
        rln.userMessageLimit = p.rlnRelayUserMessageLimit
      ?rejectPresetRlnOverrides(n, p, rln.enabled)
  if n.rlnRelayEthContractAddress != "":
    rln.ethContractAddress = n.rlnRelayEthContractAddress
  if n.rlnRelayChainId != 0:
    rln.chainId = n.rlnRelayChainId.u256
  if n.rlnEpochSizeSec.isSome():
    rln.epochSizeSec = n.rlnEpochSizeSec.get()
  if n.rlnRelayDynamic.isSome():
    rln.dynamic = n.rlnRelayDynamic.get()
  if n.rlnDisableValidation.isSome():
    rln.validation = not n.rlnDisableValidation.get()
  return ok(rln)

proc toShardingConf(
    n: KernelConfCLI, presetSharding: ShardingConf
): Result[ShardingConf, string] =
  if n.autoshardingShards.len > 0:
    let shards = n.autoshardingShards
    if n.numShardsInNetwork != 0 and n.numShardsInNetwork.int != shards.len:
      return err(
        "autosharding-shards must hold num-shards-in-network: (" & $n.numShardsInNetwork &
          ") values, got: " & $shards.len
      )
    if ShardIds.init(shards).hasDuplicates():
      return err("autosharding-shards must not repeat a shard: " & $shards)
    return ok(ShardingConf.autoSharding(shards))
  if n.numShardsInNetwork != 0:
    return ok(ShardingConf.autoSharding(numShards = n.numShardsInNetwork))
  return ok(presetSharding)

proc toNetworkConf*(
    n: KernelConfCLI, preset: Opt[NetworkPresetConf]
): Result[NetworkConf, string] =
  var net =
    if preset.isSome():
      ?preset.get().toNetworkConf()
    else:
      NetworkConf(discovery: DiscoveryNetworkConf(discv5: false))

  net.clusterId = n.clusterId.get(net.clusterId)
  net.sharding = ?n.toShardingConf(net.sharding)
  if n.maxMessageSize != "":
    net.maxMessageSizeBytes = parseMsgSize(n.maxMessageSize).valueOr:
      return err("invalid max message size: " & error)
  net.protectedShards = n.protectedShards
  if n.extraListenShards.len > 0:
    net.extraListenShards = n.extraListenShards

  net.entryNodes = n.entryNodes & net.entryNodes

  let plugin = n.pluginKadDiscovery.get(false)
  if plugin and n.enableKadDiscovery == Opt.some(true):
    return err(
      "In-process and plugin-hosted kademlia discovery are mutually exclusive: " &
        "pass enable-kad-discovery=false alongside plugin-kad-discovery"
    )
  var kadBootstrapNodes = n.kadBootstrapNodes & net.discovery.kadBootstrapNodes
  if plugin and preset.isSome() and not preset.get().enableKadDiscovery:
    kadBootstrapNodes.add(entryStaticNodes(preset.get().entryNodes))
  let kademlia =
    if plugin:
      true
    elif preset.isSome():
      n.enableKadDiscovery.get(preset.get().enableKadDiscovery)
    else:
      n.enableKadDiscovery.get(kadBootstrapNodes.len > 0)
  let rendezvous =
    if n.rendezvous.isSome() or preset.isNone():
      n.rendezvous
    else:
      preset.get().rendezvous
  net.discovery = DiscoveryNetworkConf(
    discv5: n.discv5Discovery.get(net.discovery.discv5),
    kademlia: kademlia,
    rendezvous: rendezvous,
    kadBootstrapNodes: kadBootstrapNodes,
    discv5BootstrapNodes: n.discv5BootstrapNodes & net.discovery.discv5BootstrapNodes,
  )

  net.rln = ?n.toRlnNetworkConf(preset)

  let keyRotation =
    n.mixKeyRotation.get(preset.isSome() and preset.get().mixKeyRotation)
  var mixNodes = n.mixnodes
  if preset.isSome():
    mixNodes.add(preset.get().presetMixNodes(keyRotation))
  net.mix = MixNetworkConf(
    enabled: preset.isSome() and preset.get().mix,
    nodes: mixNodes,
    keyRotation: keyRotation,
    rlnIdentifierHex: n.mixRlnIdentifierHex,
    rlnMetadataTopic: n.mixRlnMetadataTopic,
  )
  return ok(net)

{.pop.}
