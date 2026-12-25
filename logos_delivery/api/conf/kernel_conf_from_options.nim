## The rules that both front-ends follow, whatever their config type: how set
## options merge with the network preset and its RLN, and which options are
## ignored. `NodeCliConf` and `NodeLibConf` are independent types, so the procs
## are generic. The rest of the translation is in the module of each type.

{.push raises: [].}

import std/sequtils, results, chronicles, stint
import
  logos_delivery/waku/common/utils/parse_size_units,
  logos_delivery/api/conf/option_values,
  logos_delivery/conf/kernel_conf,
  logos_delivery/conf/network/network_conf

logScope:
  topics = "conf"

type KernelOptions = concept c
  ## The kernel options of a front-end: `NodeCliConf` or `NodeLibConf`.
  c.preset is string
  c.clusterId is Opt[uint16]

proc warnOverride[T](used: Opt[T], preset: T, msg: static string) =
  ## A set flag wins over the preset; say so when they differ.
  if used.isSome() and used.get() != preset:
    warn msg, used = used.get(), discarded = preset

proc warnPresetOverrides(self: KernelOptions, preset: NetworkConf, relay: bool) =
  warnOverride(
    self.clusterId, preset.clusterId, "Cluster id was provided alongside a network conf"
  )
  if self.maxMessageSize != "":
    let used = parseMsgSize(self.maxMessageSize).valueOr(preset.maxMessageSizeBytes)
    warnOverride(
      Opt.some(used),
      preset.maxMessageSizeBytes,
      "Max Message Size was provided alongside a network conf",
    )
  if preset.sharding.kind == AutoSharding:
    if self.autoshardingShards.len > 0:
      notice "autosharding-shards replaces the network preset's shards",
        preset = $preset.sharding.shards, used = $self.autoshardingShards
    elif self.numShardsInNetwork != 0:
      warnOverride(
        Opt.some(int(self.numShardsInNetwork)),
        preset.sharding.numShards,
        "Num Shards In Cluster overrides network conf preset",
      )
  elif self.autoshardingShards.len > 0 or self.numShardsInNetwork != 0:
    warn "Sharding Conf was provided alongside a network conf",
      used = AutoSharding, discarded = preset.sharding.kind
  if self.mix.isSome() and self.mix.get() != preset.mix.enabled:
    info "Mix setting differs from the network conf, the user's setting wins",
      used = self.mix.get(), preset = preset.mix.enabled
  warnOverride(
    self.discv5Discovery, preset.discovery.discv5,
    "Discv5 Discovery was provided alongside a network conf",
  )
  warnOverride(
    self.enableKadDiscovery, preset.discovery.kademlia,
    "Kademlia Discovery was provided alongside a network conf",
  )
  if relay and preset.rln.required:
    warnOverride(
      self.rlnRelayUserMessageLimit, preset.rln.userMessageLimit,
      "RLN Relay User Message Limit was provided alongside a network conf",
    )

proc rejectPresetRlnOverrides(
    self: KernelOptions, preset: RlnNetworkConf, enabled: bool
): Result[void, string] =
  ## A relay node keeps the RLN of a preset that mandates it.
  if not enabled:
    return
      err("network preset mandates RLN relay: cannot relay with rln-relay disabled")
  if self.rlnRelayEthContractAddress != "" and
      self.rlnRelayEthContractAddress != preset.ethContractAddress:
    return err(
      "network preset mandates its RLN contract: cannot relay with a different rln-relay-eth-contract-address"
    )
  if self.rlnRelayChainId != 0 and self.rlnRelayChainId.u256 != preset.chainId:
    return err(
      "network preset mandates its RLN chain id: cannot relay with a different rln-relay-chain-id"
    )
  if self.rlnEpochSizeSec.isSome() and self.rlnEpochSizeSec.get() != preset.epochSizeSec:
    return err(
      "network preset mandates its RLN epoch size: cannot relay with a different rln-relay-epoch-sec"
    )
  return ok()

proc init(
    T: typedesc[RlnNetworkConf], cli: KernelOptions, preset: RlnNetworkConf, relay: bool
): Result[RlnNetworkConf, string] =
  ## The preset's RLN applies to a relay node only.
  var rln = preset
  if not (relay and preset.required):
    rln = RlnNetworkConf(required: preset.required, validation: preset.validation)
    rln.enabled = cli.rlnRelay
  elif preset.ethContractAddress == "" and cli.rlnRelay == Opt.some(false):
    notice "RLN relay is off on this node; the network preset runs it on a host's RLN plugin"
    rln.enabled = cli.rlnRelay
  else:
    rln.enabled = Opt.some(cli.rlnRelay.get(true))
    ?rejectPresetRlnOverrides(cli, preset, rln.enabled.get())
  # With RLN off, `checkRln` would read this flag as the network's contract.
  if cli.rlnRelayEthContractAddress != "" and rln.enabled != Opt.some(false):
    rln.ethContractAddress = cli.rlnRelayEthContractAddress
  if cli.rlnRelayChainId != 0:
    rln.chainId = cli.rlnRelayChainId.u256
  if cli.rlnEpochSizeSec.isSome():
    rln.epochSizeSec = cli.rlnEpochSizeSec.get()
  if cli.rlnDisableValidation.isSome():
    rln.validation = not cli.rlnDisableValidation.get()
  return ok(rln)

proc init(
    T: typedesc[ShardingConf], cli: KernelOptions, presetSharding: ShardingConf
): Result[ShardingConf, string] =
  if cli.autoshardingShards.len > 0:
    let shards = cli.autoshardingShards
    if cli.numShardsInNetwork != 0 and cli.numShardsInNetwork.int != shards.len:
      return err(
        "autosharding-shards must hold num-shards-in-network values: " &
          $cli.numShardsInNetwork & ", got: " & $shards.len
      )
    if ShardIds.init(shards).hasDuplicates():
      return err("autosharding-shards must not repeat a shard: " & $shards)
    return ok(ShardingConf.autoSharding(shards))
  if cli.numShardsInNetwork != 0:
    return ok(ShardingConf.autoSharding(numShards = cli.numShardsInNetwork))
  return ok(presetSharding)

proc init*(
    T: typedesc[NetworkConf],
    cli: KernelOptions,
    preset: Opt[NetworkPresetConf],
    relay: bool,
): Result[NetworkConf, string] =
  var net =
    if preset.isSome():
      ?NetworkConf.init(preset.get())
    else:
      NetworkConf(discovery: DiscoveryNetworkConf(discv5: false))

  if preset.isSome():
    cli.warnPresetOverrides(net, relay)
  net.clusterId = cli.clusterId.get(net.clusterId)
  net.sharding = ?ShardingConf.init(cli, net.sharding)
  if cli.maxMessageSize != "":
    net.maxMessageSizeBytes = parseMsgSize(cli.maxMessageSize).valueOr:
      return err("invalid max message size: " & error)
  net.protectedShards = cli.protectedShards
  if cli.extraListenShards.len > 0:
    net.extraListenShards = cli.extraListenShards

  let presetEntryNodes = net.entryNodes
  net.entryNodes = cli.entryNodes & net.entryNodes

  var kadNodes = cli.kadBootstrapNodes & net.discovery.kadBootstrapNodes
  if cli.pluginKadDiscovery.get(false) and preset.isSome() and not net.discovery.kademlia:
    let staticNodes = entryStaticNodes(presetEntryNodes).valueOr:
      return
        err("could not add the preset's entry nodes to the Kademlia nodes: " & error)
    kadNodes.add(staticNodes)
  net.discovery.kadBootstrapNodes = kadNodes
  # Without a preset, bootstrap nodes turn Kademlia on.
  net.discovery.kademlia = cli.enableKadDiscovery.get(
    net.discovery.kademlia or (preset.isNone() and kadNodes.len > 0)
  )
  if cli.rendezvous.isSome():
    net.discovery.rendezvous = cli.rendezvous
  net.discovery.discv5 = cli.discv5Discovery.get(net.discovery.discv5)

  net.rln = ?RlnNetworkConf.init(cli, net.rln, relay)

  net.mix.keyRotation = cli.mixKeyRotation.get(net.mix.keyRotation)
  net.mix.nodes = cli.mixnodes & net.mix.nodes
  net.mix.rlnIdentifierHex = cli.mixRlnIdentifierHex
  net.mix.rlnMetadataTopic = cli.mixRlnMetadataTopic
  return ok(net)

func ignoredFlagWarnings*[T: KernelOptions](
    n: T, defaults: T, k: KernelConf
): seq[string] =
  ## Flags that differ from `defaults` while the feature they configure is off
  ## in `k`, the effective config (CLI, mode and preset applied).
  let
    (p, net, t) = (k.protocolsConf, k.networkConf, k.nodeConf.transport)
    store = p.store.enabled
    storeSync = store and p.store.sync.isSome()
    rest = k.nodeConf.rest.isSome()
    metrics = k.nodeConf.metrics.isSome()
    discv5 = net.discovery.discv5
    webSocket = t.websocket.isSome()
    webSocketSecure = webSocket and t.websocket.get().secureConf.isSome()
    quic = t.quic
    mix = p.mix.enabled
    kad = net.discovery.kademlia
    kadParent = "enable-kad-discovery"
    rln =
      k.rlnEnabled().get(false) and
      (net.rln.ethContractAddress != "" or k.nodeConf.rln.credPath != "")

  # (flag, parent flag, parent enabled, flag set)
  let dependentFlags = [
    (
      "store-message-retention-policy",
      "store",
      store,
      n.storeMessageRetentionPolicy != defaults.storeMessageRetentionPolicy,
    ),
    (
      "store-message-db-url",
      "store",
      store,
      n.storeMessageDbUrl != defaults.storeMessageDbUrl,
    ),
    (
      "store-message-db-vacuum",
      "store",
      store,
      n.storeMessageDbVacuum != defaults.storeMessageDbVacuum,
    ),
    (
      "store-max-num-db-connections",
      "store",
      store,
      n.storeMaxNumDbConnections != defaults.storeMaxNumDbConnections,
    ),
    ("store-sync", "store", store, n.storeSync != defaults.storeSync),
    (
      "store-sync-interval",
      "store-sync",
      storeSync,
      n.storeSyncInterval != defaults.storeSyncInterval,
    ),
    (
      "store-sync-range",
      "store-sync",
      storeSync,
      n.storeSyncRange != defaults.storeSyncRange,
    ),
    (
      "store-sync-relay-jitter",
      "store-sync",
      storeSync,
      n.storeSyncRelayJitter != defaults.storeSyncRelayJitter,
    ),
    ("rest-address", "rest", rest, n.restAddress != defaults.restAddress),
    ("rest-port", "rest", rest, n.restPort != defaults.restPort),
    (
      "rest-relay-cache-capacity",
      "rest",
      rest,
      n.restRelayCacheCapacity != defaults.restRelayCacheCapacity,
    ),
    (
      "rest-messaging-cache-capacity",
      "rest",
      rest,
      n.restMessagingCacheCapacity != defaults.restMessagingCacheCapacity,
    ),
    ("rest-admin", "rest", rest, n.restAdmin != defaults.restAdmin),
    ("rest-allow-origin", "rest", rest, n.restAllowOrigin != defaults.restAllowOrigin),
    (
      "metrics-server-address",
      "metrics-server",
      metrics,
      n.metricsServerAddress != defaults.metricsServerAddress,
    ),
    (
      "metrics-server-port",
      "metrics-server",
      metrics,
      n.metricsServerPort != defaults.metricsServerPort,
    ),
    # Port 0 is the library's ephemeral default, not a port the user chose.
    (
      "discv5-udp-port",
      "discv5-discovery",
      discv5,
      n.discv5UdpPort != defaults.discv5UdpPort and n.discv5UdpPort != Port(0),
    ),
    (
      "discv5-enr-auto-update",
      "discv5-discovery",
      discv5,
      n.discv5EnrAutoUpdate != defaults.discv5EnrAutoUpdate,
    ),
    (
      "websocket-port",
      "websocket-support",
      webSocket,
      n.websocketPort != defaults.websocketPort and n.websocketPort != Port(0),
    ),
    (
      "websocket-secure-support",
      "websocket-support",
      webSocket,
      n.websocketSecureSupport != defaults.websocketSecureSupport,
    ),
    (
      "websocket-secure-key-path",
      "websocket-secure-support",
      webSocketSecure,
      n.websocketSecureKeyPath != defaults.websocketSecureKeyPath,
    ),
    (
      "websocket-secure-cert-path",
      "websocket-secure-support",
      webSocketSecure,
      n.websocketSecureCertPath != defaults.websocketSecureCertPath,
    ),
    ("quic-port", "quic-support", quic, n.quicPort != defaults.quicPort),
    ("mixkey", "mix", mix, n.mixkey != defaults.mixkey),
    ("mixnode", "mix", mix, n.mixnodes.len > 0),
    (
      "mix-allow-all-addresses",
      "mix",
      mix,
      n.mixAllowAllAddresses != defaults.mixAllowAllAddresses,
    ),
    ("mix-key-rotation", "mix", mix, n.mixKeyRotation != defaults.mixKeyRotation),
    (
      "kad-bootstrap-node",
      kadParent,
      kad,
      n.kadBootstrapNodes != defaults.kadBootstrapNodes,
    ),
    (
      "kad-random-lookup-interval",
      kadParent,
      kad,
      n.kadRandomLookupIntervalSec != defaults.kadRandomLookupIntervalSec,
    ),
    (
      "kad-service-lookup-interval",
      kadParent,
      kad,
      n.kadServiceLookupIntervalSec != defaults.kadServiceLookupIntervalSec,
    ),
    (
      "rln-relay-cred-path",
      "rln-relay",
      rln,
      n.rlnRelayCredPath != defaults.rlnRelayCredPath,
    ),
    (
      "rln-relay-cred-password",
      "rln-relay",
      rln,
      n.rlnRelayCredPassword != defaults.rlnRelayCredPassword,
    ),
    (
      "rln-relay-eth-client-address",
      "rln-relay",
      rln,
      n.ethClientUrls.mapIt(string(it)) != defaults.ethClientUrls.mapIt(string(it)),
    ),
    (
      "rln-relay-eth-contract-address",
      "rln-relay",
      rln,
      n.rlnRelayEthContractAddress != defaults.rlnRelayEthContractAddress,
    ),
    (
      "rln-relay-chain-id",
      "rln-relay",
      rln,
      n.rlnRelayChainId != defaults.rlnRelayChainId,
    ),
    (
      "rln-relay-user-message-limit",
      "rln-relay",
      rln,
      n.rlnRelayUserMessageLimit != defaults.rlnRelayUserMessageLimit,
    ),
    (
      "rln-relay-epoch-sec",
      "rln-relay",
      rln,
      n.rlnEpochSizeSec != defaults.rlnEpochSizeSec,
    ),
    (
      "rln-relay-membership-index",
      "rln-relay",
      rln,
      n.rlnRelayCredIndex != defaults.rlnRelayCredIndex,
    ),
  ]

  var warnings: seq[string]
  for (flag, parent, parentEnabled, isSet) in dependentFlags:
    if isSet and not parentEnabled:
      warnings.add("--" & flag & " is ignored: --" & parent & " is not enabled")
  if mix and net.mix.keyRotation and n.mixnodes.len > 0:
    warnings.add(
      "--mixnode is ignored: with mix key rotation, mix keys come from discovery only"
    )
  return warnings

{.pop.}
