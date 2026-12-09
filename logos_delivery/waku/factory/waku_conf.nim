import
  std/[net, strutils],
  chronicles,
  chronos,
  libp2p/crypto/crypto,
  libp2p/multiaddress,
  libp2p/crypto/curve25519,
  libp2p/peerid,
  libp2p/extended_peer_record,
  libp2p/protocols/kademlia/types,
  libp2p/protocols/service_discovery/types as sd_types,
  mix_rln_spam_protection/module_api,
  secp256k1,
  results

import
  ../net/nat_strategy,
  ../net/net_config,
  ../rln/rln_evm/rln_evm,
  ../rln/rln_plugin,
  rest/rest_server_conf,
  ../discovery/waku_discv5,
  ../discovery/waku_kademlia,
  ../node/waku_metrics,
  ../common/logging,
  ../common/rate_limit/setting,
  ../waku_enr/capabilities,
  ./networks_config,
  ../waku_mix

export RlnConf, RlnCreds, RlnCommonConf, RestServerConf, Discv5Conf, MetricsServerConf
# Export only the NatStrategy type and its parse and render procs.
# The mapper machinery stays in net/nat_config.
export nat_strategy

const ServingCapabilities* =
  [Capabilities.Relay, Capabilities.Store, Capabilities.Filter, Capabilities.Lightpush]
  ## What makes a node worth discovering. Relay counts: relay-only nodes still
  ## need to find each other, they just serve the mesh rather than clients.

func isServiceNode*(flags: CapabilitiesBitfield): bool =
  ## A node offering none of these has nothing to advertise -- it is an edge
  ## node that only consumes discovery.
  for cap in ServingCapabilities:
    if flags.supportsCapability(cap):
      return true
  false

logScope:
  topics = "waku conf"

type WebSocketSecureConf* {.requiresInit.} = object
  keyPath*: string
  certPath*: string

type WebSocketConf* = object
  port*: Port
  secureConf*: Opt[WebSocketSecureConf]

type QuicConf* = object
  port*: Port

# TODO: should be defined in validator_signed.nim and imported here
type ProtectedShard* {.requiresInit.} = object
  shard*: uint16
  key*: secp256k1.SkPublicKey

type DnsDiscoveryConf* {.requiresInit.} = object
  enrTreeUrl*: string

type ExternalDiscoveryConf* {.requiresInit.} = object
  ## Kademlia service discovery hosted by an external provider
  ## (logos-libp2p-module via glue in logos-delivery-module) instead of
  ## in-process. The plugin is registered at runtime by an external entity;
  ## until then the backend stays inert. The per-request timeout is not
  ## configured here -- it belongs to the registered plugin.
  ##
  ## Lookup intervals are the same knobs the in-process backend uses: the two
  ## are alternative hosts for one protocol, so they are tuned alike.
  serviceLookupInterval*: Duration
  randomLookupInterval*: Duration
  bootstrapNodes*: seq[string]
    ## Peers the provider's DHT bootstraps from, as /p2p/ multiaddrs: the
    ## preset's entry nodes plus any --kad-bootstrap-node. Handed to the host
    ## through GetDiscoveryRequirements; the node itself never dials them.

type StoreSyncConf* {.requiresInit.} = object
  rangeSec*: uint32
  intervalSec*: uint32
  relayJitterSec*: uint32

type MixConf* = ref object
  mixKey*: Curve25519Key
  mixnodes*: seq[MixNodePubInfo]
  allowAllAddresses*: bool
    ## Lets mix paths use a mix node at a private, a loopback or a circuit relay address.
  keyRotation*: bool
    ## Rotates the mix key on a timer. `mixKey` and `mixnodes` are then unused.
    ## See: https://lip.logos.co/anoncomms/raw/mix-key-rotation.html
  mixRlnConfig*: Opt[ModuleRlnConfig]
  coverTraffic*: Opt[bool]
    ## Explicit choice; unset means on for a node that mounts relay and has Mix RLN.
  coverRateFraction*: float = DefaultCoverRateFraction
    ## f, the share of R that cover and its forwarding use.

type StoreServiceConf* = object
  dbMigration*: bool
  dbURl*: string
  dbVacuum*: bool
  maxNumDbConnections*: int
  retentionPolicies*: seq[string]
  resume*: bool
  storeSyncConf*: Opt[StoreSyncConf]

type FilterServiceConf* {.requiresInit.} = object
  maxPeersToServe*: uint32
  subscriptionTimeout*: uint16
  maxCriteria*: uint32

type EndpointConf* = object
  natStrategy*: NatStrategy
  natDiscoveryTimeoutMs*: uint32
  p2pTcpPort*: Port
  dns4DomainName*: Opt[string]
  p2pListenAddress*: IpAddress
  extMultiAddrs*: seq[MultiAddress]
  extMultiAddrsOnly*: bool

## `WakuConf` is a valid configuration for a Waku node
## All information needed by a waku node should be contained
## In this object. A convenient `validate` method enables doing
## sanity checks beyond type enforcement.
## If `Opt` is `some` it means the related protocol is enabled.
type WakuConf* {.requiresInit.} = ref object
  # ref because `getRunningNetConfig` modifies it
  nodeKey*: crypto.PrivateKey

  clusterId*: uint16
  subscribeShards*: seq[uint16]
  extraListenShards*: seq[uint16]
    ## Shards every subscribed content topic is also received on, receive-only.
    ## Deprecated: removed once Status's shard migration ends, see
    ## https://github.com/status-im/status-go/issues/7498.
  protectedShards*: seq[ProtectedShard]

  shardingConf*: ShardingConf
  contentTopics*: seq[string]

  relay*: bool
  lightPush*: bool
  peerExchangeService*: bool
  peerExchangeDiscovery*: bool

  # TODO: remove relay peer exchange
  relayPeerExchange*: bool
  rendezvous*: bool
  circuitRelayClient*: bool

  discv5Conf*: Opt[Discv5Conf]
  dnsDiscoveryConf*: Opt[DnsDiscoveryConf]
  filterServiceConf*: Opt[FilterServiceConf]
  storeServiceConf*: Opt[StoreServiceConf]
  rlnEvmConf*: Opt[RlnConf]
  rlnRelay*: Opt[bool]
    ## `rln-relay` as set, by the caller or a preset: `false` mounts no RLN
    ## backend at all, the host's plugin included; `true` requires one.
  rlnDisableValidation*: bool
  restServerConf*: Opt[RestServerConf]
  metricsServerConf*: Opt[MetricsServerConf]
  webSocketConf*: Opt[WebSocketConf]
  quicConf*: Opt[QuicConf]
  mixConf*: Opt[MixConf]
  kademliaDiscoveryConf*: Opt[KademliaDiscoveryConf]
  externalDiscoveryConf*: Opt[ExternalDiscoveryConf]

  dnsAddrsNameServers*: seq[IpAddress]
  endpointConf*: EndpointConf
  wakuFlags*: CapabilitiesBitfield

  # TODO: could probably make it a `PeerRemoteInfo`
  staticNodes*: seq[string]
  presetStoreNodes*: seq[string]
    ## The multiaddrs of the store nodes of the network preset.
  presetMix*: bool ## The network preset runs Mix (`NetworkPresetConf.mix`).
  configuredStoreNodesOnly*: bool
    ## Query only `presetStoreNodes` and `remoteStoreNode`, never discovered store peers.
  remoteStoreNode*: Opt[string]
  remoteLightPushNode*: Opt[string]
  remoteFilterNode*: Opt[string]
  remotePeerExchangeNode*: Opt[string]

  maxMessageSizeBytes*: uint64

  logLevel*: logging.LogLevel
  logFormat*: logging.LogFormat
  logOutput*: string ## empty keeps the process-wide log destination

  peerPersistence*: bool
  # TODO: should clearly be a uint
  peerStoreCapacity*: Opt[int]
  # TODO: should clearly be a uint
  maxConnections*: int

  agentString*: string

  colocationLimit*: int

  rateLimit*: ProtocolRateLimitSettings

  # TODO: those could be in a relay conf object
  maxRelayPeers*: Opt[int]
  relayShardedPeerManagement*: bool
  # TODO: use proper type
  relayServiceRatio*: string

  localStoragePath*: string

func configuredStoreNodes*(conf: WakuConf): seq[string] =
  ## The preset store nodes, and then the `--storenode` node.
  ## The `--storenode` node can also be a preset store node. Then the list
  ## has it one time only.
  let storenode = conf.remoteStoreNode.valueOr:
    return conf.presetStoreNodes
  if storenode in conf.presetStoreNodes:
    return conf.presetStoreNodes
  return conf.presetStoreNodes & storenode

proc logConf*(conf: WakuConf) =
  info "Configuration: Enabled protocols",
    relay = conf.relay,
    rlnRelay = conf.rlnEvmConf.isSome(),
    store = conf.storeServiceConf.isSome(),
    filter = conf.filterServiceConf.isSome(),
    lightPush = conf.lightPush,
    peerExchange = conf.peerExchangeService,
    rendezvous = conf.rendezvous

  info "Configuration. Network", cluster = conf.clusterId

  for shard in conf.subscribeShards:
    debug "Configuration. Active Relay Shards", shard = shard

  if conf.discv5Conf.isSome():
    for i in conf.discv5Conf.get().bootstrapNodes:
      debug "Configuration. Bootstrap nodes", node = i.string

  if conf.rlnEvmConf.isSome() and conf.rlnEvmConf.get().dynamic:
    let rlnEvmConf = conf.rlnEvmConf.get()
    info "Configuration. Validation",
      mechanism = "onchain rln",
      contract = rlnEvmConf.ethContractAddress.string,
      maxMessageSize = conf.maxMessageSizeBytes,
      rlnEpochSizeSec = rlnEvmConf.epochSizeSec,
      rlnRelayUserMessageLimit = rlnEvmConf.userMessageLimit

proc validateNodeKey(wakuConf: WakuConf): Result[void, string] =
  wakuConf.nodeKey.getPublicKey().isOkOr:
    return err("nodekey param is invalid")
  return ok()

proc validateNoEmptyStrings(wakuConf: WakuConf): Result[void, string] =
  if wakuConf.endpointConf.dns4DomainName.isSome() and
      isEmptyOrWhiteSpace(wakuConf.endpointConf.dns4DomainName.get().string):
    return err("dns4-domain-name is an empty string, set it to none(string) instead")

  if isEmptyOrWhiteSpace(wakuConf.relayServiceRatio):
    return err("relay-service-ratio is an empty string")

  for sn in wakuConf.staticNodes:
    if isEmptyOrWhiteSpace(sn):
      return err("staticnode contain an empty string")

  if wakuConf.remoteStoreNode.isSome() and
      isEmptyOrWhiteSpace(wakuConf.remoteStoreNode.get()):
    return err("storenode is an empty string, set it to none(string) instead")

  if wakuConf.remoteLightPushNode.isSome() and
      isEmptyOrWhiteSpace(wakuConf.remoteLightPushNode.get()):
    return err("lightpushnode is an empty string, set it to none(string) instead")

  if wakuConf.remotePeerExchangeNode.isSome() and
      isEmptyOrWhiteSpace(wakuConf.remotePeerExchangeNode.get()):
    return err("peer-exchange-node is an empty string, set it to none(string) instead")

  if wakuConf.remoteFilterNode.isSome() and
      isEmptyOrWhiteSpace(wakuConf.remoteFilterNode.get()):
    return err("filternode is an empty string, set it to none(string) instead")

  if wakuConf.dnsDiscoveryConf.isSome() and
      isEmptyOrWhiteSpace(wakuConf.dnsDiscoveryConf.get().enrTreeUrl):
    return err("dns-discovery-url is an empty string")

  # TODO: rln relay config should validate itself
  if wakuConf.rlnEvmConf.isSome():
    let rlnEvmConf = wakuConf.rlnEvmConf.get()

    if rlnEvmConf.ethClientUrls.len == 0:
      return err("rln-relay-eth-client-address is empty")
    if isEmptyOrWhiteSpace(rlnEvmConf.ethContractAddress):
      return err("rln-relay-eth-contract-address is an empty string")

    if rlnEvmConf.creds.isSome():
      let creds = rlnEvmConf.creds.get()
      if isEmptyOrWhiteSpace(creds.path):
        return err ("rln-relay-cred-path is an empty string")
      if isEmptyOrWhiteSpace(creds.password):
        return err ("rln-relay-cred-password is an empty string")

  return ok()

proc validateExtMultiAddrsOnly(wakuConf: WakuConf): Result[void, string] =
  ## --ext-multiaddr-only announces only the --ext-multiaddr list.
  ## The list must exist and every entry needs a real port. For example,
  ## --ext-multiaddr-only alone, or --ext-multiaddr=/ip4/1.2.3.4/tcp/0,
  ## fails here. NetConfig.init repeats the check without the flag names.
  if not wakuConf.endpointConf.extMultiAddrsOnly:
    return ok()
  if wakuConf.endpointConf.extMultiAddrs.len == 0:
    return err("ext-multiaddr-only requires at least one ext-multiaddr")
  for ma in wakuConf.endpointConf.extMultiAddrs:
    if ma.hasZeroPort():
      return err("ext-multiaddr-only requires concrete ports, got: " & $ma)
  return ok()

proc validateExtraListenShards(wakuConf: WakuConf): Result[void, string] =
  if wakuConf.extraListenShards.len == 0:
    return ok()
  if wakuConf.shardingConf.kind != AutoSharding:
    return err("extra-listen-shard needs auto-sharding")
  var shards = wakuConf.subscribeShards
  for shard in wakuConf.extraListenShards:
    if shard notin shards:
      shards.add(shard)
  if shards.len > MaxAllowedSubscribedShard:
    return err(
      "too many shards with extra-listen-shard: " & $shards.len &
        ", the maximum supported is " & $MaxAllowedSubscribedShard
    )
  return ok()

proc validateStoreSyncShards(wakuConf: WakuConf): Result[void, string] =
  ## Store sync peers match only on equal shard sets, so a node without
  ## shards would start but never sync with any peer that lists shards.
  let syncEnabled =
    wakuConf.storeServiceConf.isSome() and
    wakuConf.storeServiceConf.get().storeSyncConf.isSome()
  if syncEnabled and wakuConf.subscribeShards.len == 0:
    return err(
      "store-sync requires at least one shard: pass --shard, --preset or --num-shards-in-network"
    )
  return ok()

proc validate*(wakuConf: WakuConf): Result[void, string] =
  ?wakuConf.validateNodeKey()
  ?wakuConf.shardingConf.validateShards(wakuConf.subscribeShards)
  ?wakuConf.validateExtraListenShards()
  ?wakuConf.validateStoreSyncShards()
  ?wakuConf.validateNoEmptyStrings()
  ?wakuConf.validateExtMultiAddrsOnly()
  return ok()
