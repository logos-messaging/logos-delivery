import std/net
import results, libp2p/crypto/crypto

import logos_delivery/api/conf/kernel_conf
import logos_delivery/waku/common/logging
import logos_delivery/waku/factory/networks_config
import logos_delivery/waku/waku_mix
import logos_delivery/messaging/rate_limit_manager/rate_limit_config

export kernel_conf, rate_limit_config

# `LogosDeliveryMode` and `EntryLayer` are defined in the leaf module `modes`, so
# that they can appear on `LogosDeliveryNodeConf` in `cli_args`. `kernel_conf`
# re-exports them here.

type MessagingClientConf* = object
  clusterId* {.name: "cluster-id".}: Opt[uint16] ## Network cluster id.
  numShardsInCluster* {.name: "num-shards-in-network".}: Opt[uint16]
    ## Number of shards in the cluster.
  autoshardingShards* {.name: "autosharding-shards".}: Opt[seq[uint16]]
    ## Shard ids auto-sharding uses instead of `[0..num-shards-in-network-1]`.
    ## Order matters: a content topic hashing to index `i` lands on the `i`-th.
  extraListenShards* {.name: "extra-listen-shard".}: Opt[seq[uint16]]
    ## Shards subscribed content topics are also received on, receive-only.
    ## Deprecated: removed once Status's shard migration ends, see
    ## https://github.com/status-im/status-go/issues/7498.
  p2pTcpPort* {.name: "tcp-port".}: Opt[Port] ## TCP listening port.
  discv5UdpPort* {.name: "discv5-udp-port".}: Opt[Port] ## discv5 UDP port.
  websocketSupport* {.name: "websocket-support".}: Opt[bool]
    ## Enable the websocket transport.
  websocketPort* {.name: "websocket-port".}: Opt[Port] ## Websocket listening port.
  quicSupport* {.name: "quic-support".}: Opt[bool] ## Enable the QUIC transport.
  quicPort* {.name: "quic-port".}: Opt[Port] ## QUIC (UDP) listening port.
  listenIpv4* {.name: "listen-address".}: Opt[IpAddress] ## Inbound bind address.
  nat* {.name: "nat".}: Opt[string] ## Public address discovery strategy.
  extMultiAddrs* {.name: "ext-multiaddr".}: Opt[seq[string]]
    ## External multiaddresses to advertise to the network.
  dns4DomainName* {.name: "dns4-domain-name".}: Opt[string]
    ## Domain name that resolves to the node's public IPv4 address.
  maxMessageSize* {.name: "max-msg-size".}: Opt[string]
    ## Maximum accepted message size (e.g. "150 KiB").
  entryNodes* {.name: "entry-node".}: Opt[seq[string]]

  ## Peer discovery. Each backend is off or on independently, except that the
  ## two kademlia hosts are alternatives: see `merge`.
  discv5Discovery* {.name: "discv5-discovery".}: Opt[bool]
    ## Node Discovery v5. Independent of the kademlia backends.
  enableKadDiscovery* {.name: "enable-kad-discovery".}: Opt[bool]
    ## In-process kademlia service discovery.
  kadBootstrapNodes* {.name: "kad-bootstrap-node".}: Opt[seq[string]]
    ## Full multiaddrs (including /p2p/<peerId>) for kademlia bootstrap.
  pluginKadDiscovery* {.name: "plugin-kad-discovery".}: Opt[bool]
    ## Kademlia service discovery hosted by a registered plugin instead of
    ## in-process. Setting this turns `enableKadDiscovery` off.
  kadRandomLookupIntervalSec* {.name: "kad-random-lookup-interval".}: Opt[uint32]
    ## Applies to whichever kademlia host is running.
  kadServiceLookupIntervalSec* {.name: "kad-service-lookup-interval".}: Opt[uint32]
    ## Applies to whichever kademlia host is running.
  maxPureLibp2pPeers* {.name: "max-pure-libp2p-peers".}: Opt[int]
    ## Deprecated and ignored.
    ## Bootstrap / connectivity nodes (enrtree or multiaddr).
  ethRpcEndpoints* {.name: "rln-relay-eth-client-address".}: Opt[seq[EthRpcUrl]]
    ## Ethereum RPC endpoints (required for RLN validation); multiple for fail-over.
  rlnContractAddress* {.name: "rln-relay-eth-contract-address".}: Opt[string]
    ## RLN contract address; when set, RLN validation is enabled.
  rlnChainId* {.name: "rln-relay-chain-id".}: Opt[uint]
    ## Chain id the RLN contract is deployed on.
  rlnEpochSizeSec* {.name: "rln-relay-epoch-sec".}: Opt[uint]
    ## RLN epoch size, in seconds.
  rlnUserMessageLimit* {.name: "rln-relay-user-message-limit".}: Opt[uint64]
    ## Per-epoch message limit requested for the RLN membership.
  rlnRelayCredPath* {.name: "rln-relay-cred-path".}: Opt[string]
    ## Path of the keystore with the node's RLN membership.
  rlnRelayCredPassword* {.name: "rln-relay-cred-password".}: Opt[string]
    ## Password of the keystore, required with `rln-relay-cred-path`.
  rlnRelayCredIndex* {.name: "rln-relay-membership-index".}: Opt[uint]
    ## Index of the membership to use on the RLN contract.
  rlnDisableValidation* {.name: "rln-disable-validation".}: Opt[bool]
    ## Disable RLN message proof validation.
  mixKey* {.name: "mixkey".}: Opt[string]
    ## Mix private key (64-char hex), generated at each start when unset.
  mixNodes* {.name: "mixnode".}: Opt[seq[MixNodePubInfo]]
    ## Mix nodes to seed the pool with, each as `multiaddr:mixPubKey`.
  mixRlnRegistryId* {.name: "mix-rln-registry-id".}: Opt[string]
    ## RLN registry for mix's per-hop proofs, which are on only when this is set.
  mixRlnIdentifierHex* {.name: "mix-rln-identifier-hex".}: Opt[string]
    ## Mix's RLN identifier, 32 bytes in hex.
  mixRlnMetadataTopic* {.name: "mix-rln-metadata-topic".}: Opt[string]
    ## Content topic for mix's proof metadata, required with `mix-rln-registry-id`.
  rlnRelay* {.name: "rln-relay".}: Opt[bool]
    ## Relay RLN on any backend. `false` mounts none, the host's plugin
    ## included; `true` requires one. Unset, a configured backend is used.
  reliabilityEnabled* {.name: "reliability".}: Opt[bool]
    ## Enable store-based send reliability.
  mix* {.name: "mix".}: Opt[bool]
    ## Mount mix. Unset, an anonymity level above `None` mounts it. `false`
    ## turns it off, and with no level the level is then `None`.
  anonymityLevel* {.name: "anonymity-level".}: Opt[AnonymityLevel]
    ## Sender anonymity level. A level above `None` mounts and uses mix.
    ## Default `presetAnonymityLevel`: `Preferred` on a network preset that runs
    ## Mix (`logos.dev`, `logos.test`), else `None`. `None` with `mix=false`.
  mixAllowAllAddresses* {.name: "mix-allow-all-addresses".}: Opt[bool]
    ## Let mix paths use a mix node at a private, a loopback or a circuit relay address. For a
    ## local simulation, a test or a private network.
  mixKeyRotation* {.name: "mix-key-rotation".}: Opt[bool]
    ## Rotate the mix key on a timer. Mix keys then come from discovery only.
    ## Set it on every node of a network, or on none.
    ## See: https://lip.logos.co/anoncomms/raw/mix-key-rotation.html
  mixCoverTraffic* {.name: "mix-cover-traffic".}: Opt[bool]
    ## Emit mix cover traffic. Unset defaults to true on Core nodes with Mix RLN.
  mixCoverRateFraction* {.name: "mix-cover-rate-fraction".}: Opt[float]
    ## Mix cover rate fraction f in (0, 1] (default 0.7).
  store*: Opt[bool] ## Enable the store protocol.
  storenode* {.name: "storenode".}: Opt[string]
  configuredStoreNodesOnly* {.name: "configured-store-nodes-only".}: Opt[bool]
    ## Query only the preset's store nodes and `storenode`, never discovered
    ## store peers (default false).
  storeMessageDbUrl* {.name: "store-message-db-url".}: Opt[string]
    ## Database connection URL for the store service's persistent storage.
  storeMessageRetentionPolicy* {.name: "store-message-retention-policy".}: Opt[string]
    ## Store retention policy (e.g. "time:3600;size:1GB").
  storeMaxNumDbConnections* {.name: "store-max-num-db-connections".}: Opt[int]
    ## Maximum number of simultaneous store database connections.
  localStoragePath* {.name: "local-storage-path".}: Opt[string]
    ## Path to store local data.
  logLevel* {.name: "log-level".}: Opt[logging.LogLevel]
    ## Process log level (TRACE..FATAL); applied by the kernel on node creation.
  logFormat* {.name: "log-format".}: Opt[logging.LogFormat]
    ## Process log format (TEXT or JSON); applied by the kernel on node creation.
  logOutput* {.name: "log-output".}: Opt[string]
    ## Process log destination: "stdout", "stderr" or a file path (appended);
    ## applied by the kernel on node creation. Unset keeps the current one.
  nodeKey* {.name: "nodekey".}: Opt[crypto.PrivateKey]
    ## P2P node private key (64-char hex): stable identity / peerId across restarts.
  rateLimits* {.name: "rate-limit".}: Opt[seq[string]]
    ## Request limits of the service protocols, e.g. `lightpush:100/1s`.
  rateLimitEnabled* {.name: "rate-limit-enabled".}: Opt[bool]
    ## Enforce the per-epoch send rate limit (default false).
  rateLimitEpochPeriodSec* {.name: "rate-limit-epoch-sec".}: Opt[uint64]
    ## Rate-limit epoch length, in seconds.
  rateLimitMessagesPerEpoch* {.name: "rate-limit-messages-per-epoch".}: Opt[uint64]
    ## Messages admitted per rate-limit epoch.
  rateLimitApproachedThresholdPercent* {.
    name: "rate-limit-approached-threshold-percent"
  .}: Opt[uint64]
    ## Share of the epoch budget, in percent, at which the quota counts as
    ## approached (default 80).
  backfillEnabled* {.name: "backfill-enabled".}: Opt[bool]
    ## Store catch-up of missed messages after a start (default true). A
    ## start with false deletes the saved catch-up state.
  backfillRequestTimeoutSeconds* {.name: "backfill-request-timeout-seconds".}:
    Opt[int64] ## Timeout of one Store query, in seconds (default 10, 1 .. 300).

proc toWakuNodeConf*(
    self: MessagingClientConf, mode: LogosDeliveryMode, preset = ""
): ConfResult[WakuNodeConf] =
  ## Mode sets the protocol flags; set fields map to their kernel counterpart.
  var conf = ?defaultKernelConf(modeFlags = ModeProtocolFlags())
  conf.preset = preset
  applyMode(conf, mode)

  if self.store.isSome():
    conf.store = self.store
  if self.storeMessageDbUrl.isSome():
    conf.storeMessageDbUrl = self.storeMessageDbUrl.get()
  if self.storeMessageRetentionPolicy.isSome():
    conf.storeMessageRetentionPolicy = self.storeMessageRetentionPolicy.get()
  if self.storeMaxNumDbConnections.isSome():
    conf.storeMaxNumDbConnections = self.storeMaxNumDbConnections.get()
  if self.storenode.isSome():
    conf.storenode = self.storenode.get()
  if self.configuredStoreNodesOnly.isSome():
    conf.configuredStoreNodesOnly = self.configuredStoreNodesOnly.get()
  if self.localStoragePath.isSome():
    conf.localStoragePath = self.localStoragePath.get()

  if self.clusterId.isSome():
    conf.clusterId = self.clusterId
  if self.numShardsInCluster.isSome():
    conf.numShardsInNetwork = self.numShardsInCluster.get()
  if self.autoshardingShards.isSome():
    conf.autoshardingShards = self.autoshardingShards.get()
  if self.extraListenShards.isSome():
    conf.extraListenShards = self.extraListenShards.get()
  if self.listenIpv4.isSome():
    conf.listenAddress = self.listenIpv4.get()
  if self.nat.isSome():
    conf.nat = self.nat.get()
  if self.extMultiAddrs.isSome():
    conf.extMultiAddrs = self.extMultiAddrs.get()
  if self.dns4DomainName.isSome():
    conf.dns4DomainName = self.dns4DomainName.get()
  if self.maxMessageSize.isSome():
    conf.maxMessageSize = self.maxMessageSize.get()
  if self.entryNodes.isSome():
    conf.entryNodes = self.entryNodes.get()

  if self.discv5Discovery.isSome():
    conf.discv5Discovery = self.discv5Discovery
  if self.enableKadDiscovery.isSome():
    conf.enableKadDiscovery = self.enableKadDiscovery
  if self.kadBootstrapNodes.isSome():
    conf.kadBootstrapNodes = self.kadBootstrapNodes.get()
  if self.pluginKadDiscovery.isSome():
    conf.pluginKadDiscovery = self.pluginKadDiscovery
  if self.kadRandomLookupIntervalSec.isSome():
    conf.kadRandomLookupIntervalSec = self.kadRandomLookupIntervalSec.get()
  if self.kadServiceLookupIntervalSec.isSome():
    conf.kadServiceLookupIntervalSec = self.kadServiceLookupIntervalSec.get()
  if self.maxPureLibp2pPeers.isSome():
    conf.maxPureLibp2pPeers = self.maxPureLibp2pPeers
  if self.mix.isSome():
    conf.mix = self.mix
  if self.mixAllowAllAddresses.isSome():
    conf.mixAllowAllAddresses = self.mixAllowAllAddresses.get()
  if self.mixKeyRotation.isSome():
    conf.mixKeyRotation = self.mixKeyRotation
  if self.mixCoverTraffic.isSome():
    conf.mixCoverTraffic = self.mixCoverTraffic
  if self.mixCoverRateFraction.isSome():
    conf.mixCoverRateFraction = self.mixCoverRateFraction.get()
  if self.ethRpcEndpoints.isSome():
    conf.ethClientUrls = self.ethRpcEndpoints.get()
  if self.rlnContractAddress.isSome():
    conf.rlnRelayEthContractAddress = self.rlnContractAddress.get()
    conf.rlnRelay = Opt.some(true)
  if self.rlnChainId.isSome():
    conf.rlnRelayChainId = self.rlnChainId.get()
  if self.rlnEpochSizeSec.isSome():
    conf.rlnEpochSizeSec = Opt.some(self.rlnEpochSizeSec.get().uint64)
  if self.rlnUserMessageLimit.isSome():
    conf.rlnRelayUserMessageLimit = self.rlnUserMessageLimit
  if self.rlnRelayCredPath.isSome():
    conf.rlnRelayCredPath = self.rlnRelayCredPath.get()
  if self.rlnRelayCredPassword.isSome():
    conf.rlnRelayCredPassword = self.rlnRelayCredPassword.get()
  if self.rlnRelayCredIndex.isSome():
    conf.rlnRelayCredIndex = self.rlnRelayCredIndex
  if self.rlnDisableValidation.isSome():
    conf.rlnDisableValidation = self.rlnDisableValidation
  if self.mixKey.isSome():
    conf.mixkey = self.mixKey
  if self.mixNodes.isSome():
    conf.mixnodes = self.mixNodes.get()
  if self.mixRlnRegistryId.isSome():
    conf.mixRlnRegistryId = self.mixRlnRegistryId.get()
  if self.mixRlnIdentifierHex.isSome():
    conf.mixRlnIdentifierHex = self.mixRlnIdentifierHex.get()
  if self.mixRlnMetadataTopic.isSome():
    conf.mixRlnMetadataTopic = self.mixRlnMetadataTopic.get()
  if self.rlnRelay.isSome():
    conf.rlnRelay = self.rlnRelay
  if self.logLevel.isSome():
    conf.logLevel = self.logLevel.get()
  if self.logFormat.isSome():
    conf.logFormat = self.logFormat.get()
  if self.logOutput.isSome():
    conf.logOutput = self.logOutput.get()
  if self.nodeKey.isSome():
    conf.nodekey = self.nodeKey
  if self.rateLimits.isSome():
    conf.rateLimits = self.rateLimits.get()

  conf.tcpPort = self.p2pTcpPort.get(Port(0))
  conf.discv5UdpPort = self.discv5UdpPort.get(Port(0))
  conf.websocketPort = self.websocketPort.get(Port(0))
  conf.quicPort = self.quicPort
  conf.websocketSupport = self.websocketSupport.get(false)
  conf.quicSupport = self.quicSupport.get(true)
  applyModeFlags(conf, DefaultKernelModeFlags)

  return ok(conf)

proc rateLimitConfig*(self: MessagingClientConf): RateLimitConfig =
  ## Unset fields fall back to `DefaultRateLimitConfig`.
  return RateLimitConfig(
    enabled: self.rateLimitEnabled.get(DefaultRateLimitConfig.enabled),
    epochPeriodSec:
      self.rateLimitEpochPeriodSec.get(DefaultRateLimitConfig.epochPeriodSec),
    messagesPerEpoch:
      self.rateLimitMessagesPerEpoch.get(DefaultRateLimitConfig.messagesPerEpoch),
    approachedThresholdPercent: self.rateLimitApproachedThresholdPercent.get(
      DefaultRateLimitConfig.approachedThresholdPercent
    ),
  )

proc merge*(base, overrides: MessagingClientConf): MessagingClientConf =
  var m = base
  for _, mField, oField in fieldPairs(m, overrides):
    when oField is Opt:
      if oField.isSome():
        mField = oField

  ## Asking for the plugin-hosted kademlia turns the in-process one off. They
  ## are two hosts of one protocol and the node refuses to run both, so
  ## choosing the plugin has to mean choosing it -- otherwise a preset that
  ## enables in-process kademlia would collide with the caller's request and
  ## fail the build. Set explicitly so the preset cannot put it back:
  ## `checkSetPresetValueToField` leaves an already-set field alone.
  if m.pluginKadDiscovery == Opt.some(true):
    m.enableKadDiscovery = Opt.some(false)

  return m

proc resolvePreset*(preset: string): ConfResult[MessagingClientConf] =
  ## Preset to messaging-only fields. Kernel-mirrored fields stay unset; the
  ## kernel resolves those from `conf.preset`.
  let npcOpt = ?toNetworkPresetConf(preset, Opt.none(uint16))
  if npcOpt.isNone():
    return ok(MessagingClientConf())
  let npc = npcOpt.get()
  return ok(MessagingClientConf(reliabilityEnabled: Opt.some(npc.p2pReliability)))

proc presetAnonymityLevel*(preset: string): AnonymityLevel =
  ## The level of a node that sets none: `PresetMixAnonymityLevel` on a network
  ## preset that runs Mix, else `DefaultAnonymityLevel`. An unknown preset fails
  ## the kernel config elsewhere, so it falls back to the default here.
  let npc = toNetworkPresetConf(preset, Opt.none(uint16)).valueOr:
    return DefaultAnonymityLevel
  if npc.isSome() and npc.get().mix:
    return PresetMixAnonymityLevel
  return DefaultAnonymityLevel

proc init*(
    T: type MessagingClientConf, flags: MessagingNodeConf, preset: string
): ConfResult[MessagingClientConf] =
  ## The messaging config of a node that starts from the command line. A set flag
  ## overrides the value of the network preset.
  let fromFlags = MessagingClientConf(
    reliabilityEnabled: flags.reliabilityEnabled, anonymityLevel: flags.anonymityLevel
  )
  return ok(merge(?resolvePreset(preset), fromFlags))
