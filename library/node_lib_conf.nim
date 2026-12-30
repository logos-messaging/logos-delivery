## The options of the `create_node` JSON, and their translation to the per-layer
## configs. Independent of the node's `NodeCliConf`: a change here does not reach
## the command line.

import
  std/[net, sequtils, strutils],
  results,
  chronicles,
  chronos,
  libp2p/crypto/crypto,
  stint

import
  logos_delivery/waku/common/[logging, utils/parse_size_units],
  logos_delivery/waku/waku_mix,
  logos_delivery/conf/kernel_conf,
  logos_delivery/conf/network/network_conf,
  logos_delivery/api/conf/[option_values, logos_delivery_conf, modes],
  ./config_option_meta

export option_values, logos_delivery_conf

logScope:
  topics = "conf"

type NodeLibConf* = object
  mode* {.
    desc:
      "Core (full service node) or Edge (client only). Required, except on a kernel-only node.",
    name: "mode"
  .}: Opt[LogosDeliveryMode]

  messagingApi* {.
    desc:
      "Run the Messaging API above the kernel. A kernel-only node (false) takes neither mode nor a Messaging API option.",
    name: "messaging-api"
  .}: bool = true

  ## Messaging API. An unset option takes its default from `MessagingConf`.
  reliabilityEnabled* {.
    desc: "Confirm each send against a Store node. Default is false.",
    name: "reliability"
  .}: Opt[bool]

  anonymityLevel* {.
    desc:
      "Sender anonymity level: None, Preferred or Required. A level above None needs mix. Default is None.",
    name: "anonymity-level"
  .}: Opt[AnonymityLevel]

  rateLimitEnabled* {.
    desc: "Limit the messages sent per epoch. Default is false.",
    name: "rate-limit-enabled"
  .}: Opt[bool]

  rateLimitEpochPeriodSec* {.
    desc: "Length of a rate limit epoch, in seconds.", name: "rate-limit-epoch-sec"
  .}: Opt[uint64]

  rateLimitMessagesPerEpoch* {.
    desc: "Messages that can be sent in a rate limit epoch.",
    name: "rate-limit-messages-per-epoch"
  .}: Opt[uint64]

  rateLimitApproachedThresholdPercent* {.
    desc: "Percent of the rate limit from which it counts as approached.",
    name: "rate-limit-approached-threshold-percent"
  .}: Opt[uint64]

  backfillEnabled* {.
    desc: "Fetch the messages missed while offline from a Store node. Default is true.",
    name: "backfill-enabled"
  .}: Opt[bool]

  backfillRequestTimeoutSeconds* {.
    desc: "Timeout of a backfill request, in seconds. Default is 10.",
    name: "backfill-request-timeout-seconds"
  .}: Opt[int64]

  ## Log configuration
  logLevel* {.
    desc:
      "Sets the log level for process. Supported levels: TRACE, DEBUG, INFO, NOTICE, WARN, ERROR or FATAL",
    name: "log-level"
  .}: logging.LogLevel = logging.LogLevel.INFO

  logFormat* {.
    desc:
      "Specifies what kind of logs should be written to stdout. Supported formats: TEXT, JSON",
    name: "log-format"
  .}: logging.LogFormat = logging.LogFormat.TEXT

  logOutput* {.
    desc:
      "Where logs are written: stdout, stderr or a file path (appended). Defaults to stdout",
    name: "log-output"
  .}: string = ""

  rlnRelayCredPath* {.
    desc: "The path for persisting rln-relay credential (requires 'rln-relay')",
    name: "rln-relay-cred-path"
  .}: string = ""

  ethClientUrls* {.
    desc:
      "HTTP address of an Ethereum testnet client e.g., http://localhost:8540/. Takes an array. (requires 'rln-relay')",
    name: "rln-relay-eth-client-address"
  .}: seq[EthRpcUrl] = @[EthRpcUrl("http://localhost:8540/")]

  rlnRelayEthContractAddress* {.
    desc:
      "Address of membership contract on an Ethereum testnet. (requires 'rln-relay')",
    name: "rln-relay-eth-contract-address"
  .}: string = ""

  rlnRelayChainId* {.
    desc:
      "Chain ID of the provided contract (optional, will fetch from RPC provider if not used) (requires 'rln-relay')",
    name: "rln-relay-chain-id"
  .}: uint = 0

  rlnRelayCredPassword* {.
    desc: "Password for encrypting RLN credentials (requires 'rln-relay')",
    name: "rln-relay-cred-password"
  .}: string = ""

  rlnRelayUserMessageLimit* {.
    desc:
      "Set a user message limit for the rln membership registration. Must be a positive integer. Default is " &
      $DefaultRlnRelayUserMessageLimit & ". (requires 'rln-relay')",
    name: "rln-relay-user-message-limit"
  .}: Opt[uint64]

  rlnEpochSizeSec* {.
    desc:
      "Epoch size in seconds used to rate limit RLN memberships. Default is " &
      $DefaultRlnRelayEpochSizeSec & " second. (requires 'rln-relay')",
    name: "rln-relay-epoch-sec"
  .}: Opt[uint64]

  maxMessageSize* {.
    desc:
      "Maximum message size. Accepted units: KiB, KB, and B. e.g. 1024KiB; 1500 B; etc. Default: " &
      DefaultMaxWakuMessageSizeStr & ", or the one of the preset.",
    name: "max-msg-size"
  .}: string = ""

  ##  Application-level configuration
  protectedShards* {.
    desc:
      "Shards and its public keys to be used for message validation, shard:pubkey. Takes an array.",
    name: "protected-shard"
  .}: seq[ProtectedShard] = newSeq[ProtectedShard](0)

  ## General node config
  preset* {.
    desc:
      "Network preset to use. 'twn' is The RLN-protected Waku Network (cluster 1). 'logos.dev' is the Logos Dev Network (cluster 3). 'logos.test' is the Logos Test Network (cluster 2). 'status.prod' and 'status.staging' are the Status networks (cluster 16, RLN off, auto-sharding on shard 32, also receiving on 64). Explicit options override the preset.",
    name: "preset"
  .}: string = ""

  clusterId* {.
    desc: static(
      "Cluster id that the node is running in. Node in a different cluster id is disconnected. Default is " &
        $DefaultClusterId & "."
    ),
    name: "cluster-id"
  .}: Opt[uint16]

  nodekey* {.desc: "P2P node private key as 64 char hex string.", name: "nodekey".}:
    Opt[PrivateKey]

  listenAddress* {.
    desc: "Listening address for LibP2P (and Discovery v5, if enabled) traffic.",
    name: "listen-address"
  .}: IpAddress = defaultListenAddress()

  tcpPort* {.
    desc:
      "TCP listening port. 0 takes a free port. Default is 0, and 60000 on a kernel-only node.",
    name: "tcp-port"
  .}: Port = Port(0)

  nat* {.
    desc:
      "Specify method to use for determining public address. " &
      "Must be one of: any, none, upnp, pmp, extip:<IP>.",
    name: "nat"
  .}: string = DefaultCLINat

  extMultiAddrs* {.
    desc: "External multiaddresses to advertise to the network. Takes an array.",
    name: "ext-multiaddr"
  .}: seq[string]

  maxConnections* {.
    desc:
      "Maximum allowed number of libp2p connections. (Default: 150) that's recommended value for better connectivity",
    name: "max-connections"
  .}: int = 150

  relayServiceRatio* {.
    desc:
      "This percentage ratio represents the relay peers to service peers. For example, 60:40, tells that 60% of the max-connections will be used for relay protocol and the other 40% of max-connections will be reserved for other service protocols (e.g., filter, lightpush, store, metadata, etc.)",
    name: "relay-service-ratio"
  .}: string = "50:50"

  colocationLimit* {.
    desc:
      "Max num allowed peers from the same IP. Set it to 0 to remove the limitation.",
    name: "ip-colocation-limit"
  .}: int = defaultColocationLimit()

  peerPersistence* {.desc: "Enable peer persistence.", name: "peer-persistence".}: bool =
    false

  ## DNS addrs config
  dnsAddrsNameServers* {.
    desc:
      "DNS name server IPs to query for DNS multiaddrs resolution. Takes an array. Defaults to the host's resolver.",
    name: "dns-addrs-name-server"
  .}: seq[IpAddress] = newSeq[IpAddress]()

  dns4DomainName* {.
    desc: "The domain name resolving to the node's public IPv4 address",
    name: "dns4-domain-name"
  .}: string = ""

  ## Circuit-relay config
  circuitRelayClient* {.
    desc: """Set the node as a circuit-relay client.
Set it to true for nodes that run behind a NAT or firewall and
hence would have reachability issues.""",
    name: "circuit-relay-client"
  .}: bool = false

  ## Relay config
  relay* {.
    desc: "Enable relay protocol. Default is true, and false in Edge mode.",
    name: "relay"
  .}: bool = true

  relayShardedPeerManagement* {.
    desc: "Enable experimental shard aware peer manager for relay protocol",
    name: "relay-shard-manager"
  .}: bool = false

  rlnRelay* {.
    desc:
      "Enable spam protection through rln-relay. Default is " & $DefaultRlnRelayEnabled &
      ".",
    name: "rln-relay"
  .}: Opt[bool]

  rlnRelayCredIndex* {.
    desc: "The index of the onchain commitment to use (requires 'rln-relay')",
    name: "rln-relay-membership-index"
  .}: Opt[uint]

  rlnDisableValidation* {.
    desc:
      "Disable validation RLN proofs of received messages. Default is the network preset's (true on logos.dev), else false.",
    name: "rln-disable-validation"
  .}: Opt[bool]

  entryNodes* {.
    desc:
      "Entry node address (enrtree:, enr:, or multiaddr). " &
      "Automatically classified and distributed to DNS discovery, discv5 bootstrap, " &
      "and static nodes. Takes an array.",
    name: "entry-node"
  .}: seq[string]

  numShardsInNetwork* {.
    desc:
      "Enables autosharding and set number of shards in the cluster, set to `0` to use static sharding",
    name: "num-shards-in-network"
  .}: uint16 = 0

  shards* {.
    desc:
      "Shards index to subscribe to [0..'num-shards-in-network' - 1]. Takes an array. Subscribes to all shards by default in auto-sharding, no shard for static sharding",
    name: "shard"
  .}: seq[uint16]

  autoshardingShards* {.
    desc:
      "Shard ids auto-sharding uses instead of [0..'num-shards-in-network' - 1]: a content topic that hashes to index i lands on the i-th value, so the order matters and must match the rest of the network. Sets the number of shards when 'num-shards-in-network' is not given. Takes an array.",
    name: "autosharding-shards"
  .}: seq[uint16]

  extraListenShards* {.
    desc:
      "Deprecated, removed once Status's shard migration ends (https://github.com/status-im/status-go/issues/7498). Shard to also receive every subscribed content topic on, without publishing there. Takes an array.",
    name: "extra-listen-shard"
  .}: seq[uint16]

  contentTopics* {.
    desc: "Default content topic to subscribe to. Takes an array.",
    name: "content-topic"
  .}: seq[string]

  ## Store and message store config
  store* {.
    desc: "Enable/disable waku store protocol. Default is false.", name: "store"
  .}: bool = false

  storenode* {.desc: "Peer multiaddress to query for storage", name: "storenode".}:
    string = ""

  configuredStoreNodesOnly* {.
    desc:
      "Query only the preset's store nodes and 'storenode', never discovered store peers.",
    name: "configured-store-nodes-only"
  .}: bool = false

  storeMessageRetentionPolicy* {.
    desc:
      "Message store retention policy. Multiple policies may be provided as a semicolon-separated string and are applied as a union. Time retention policy: 'time:<seconds>'. Size retention policy: 'size:<xMB/xGB>'. Example: 'time:3600;size:1GB'. (requires 'store')",
    name: "store-message-retention-policy"
  .}: string = "time:" & $2.days.seconds

  storeMessageDbUrl* {.
    desc: "The database connection URL for persistent storage. (requires 'store')",
    name: "store-message-db-url"
  .}: string = "sqlite://store.sqlite3"

  storeMessageDbVacuum* {.
    desc:
      "Enable database vacuuming at start. Only supported by SQLite database engine. (requires 'store')",
    name: "store-message-db-vacuum"
  .}: bool = false

  storeMaxNumDbConnections* {.
    desc: "Maximum number of simultaneous Postgres connections. (requires 'store')",
    name: "store-max-num-db-connections"
  .}: int = 50

  ## Sync config
  storeSync* {.
    desc: "Enable store sync protocol (requires 'store')", name: "store-sync"
  .}: bool = false

  storeSyncInterval* {.
    desc: "Interval between store sync attempts. In seconds. (requires 'store-sync')",
    name: "store-sync-interval"
  .}: uint32 = 300 # 5 minutes

  storeSyncRange* {.
    desc: "Amount of time to sync. In seconds. (requires 'store-sync')",
    name: "store-sync-range"
  .}: uint32 = 3600 # 1 hour

  storeSyncRelayJitter* {.
    desc:
      "Time offset to account for message propagation jitter. In seconds. (requires 'store-sync')",
    name: "store-sync-relay-jitter"
  .}: uint32 = 20

  ## Filter config
  filter* {.
    desc: "Enable filter protocol. Default is true, and false in Edge mode.",
    name: "filter"
  .}: bool = true

  filternode* {.
    desc: "Peer multiaddr to request content filtering of messages.", name: "filternode"
  .}: string = ""

  ## Lightpush config
  lightpush* {.
    desc: "Enable lightpush protocol. Default is true, and false in Edge mode.",
    name: "lightpush"
  .}: bool = true

  lightpushnode* {.
    desc: "Peer multiaddr to request lightpush of published messages.",
    name: "lightpushnode"
  .}: string = ""

  ## REST HTTP config
  rest* {.desc: "Enable Waku REST HTTP server", name: "rest".}: bool = false

  restAddress* {.
    desc: "Listening address of the REST HTTP server. (requires 'rest')",
    name: "rest-address"
  .}: IpAddress = IpAddress(family: IpAddressFamily.IPv4, address_v4: [127'u8, 0, 0, 1])

  restPort* {.
    desc: "Listening port of the REST HTTP server. (requires 'rest')", name: "rest-port"
  .}: uint16 = 8645

  restRelayCacheCapacity* {.
    desc: "Capacity of the Relay REST API message cache. (requires 'rest')",
    name: "rest-relay-cache-capacity"
  .}: uint32 = 50

  restMessagingCacheCapacity* {.
    desc:
      "Capacity of the messaging REST API received-messages cache. The newest messages are kept until polled. (requires 'rest')",
    name: "rest-messaging-cache-capacity"
  .}: uint32 = DefaultCliRestMessagingCacheCapacity

  restAdmin* {.
    desc: "Enable access to REST HTTP Admin API (requires 'rest')", name: "rest-admin"
  .}: bool = false

  restAllowOrigin* {.
    desc:
      "Allow cross-origin requests from the specified origin. " &
      "Takes an array. Wildcards: * or ? allowed. " &
      "Ex.: \"localhost:*\" or \"127.0.0.1:8080\" (requires 'rest')",
    name: "rest-allow-origin"
  .}: seq[string] = newSeq[string]()

  ## Metrics config
  metricsServer* {.desc: "Enable the metrics server", name: "metrics-server".}: bool =
    false

  metricsServerAddress* {.
    desc: "Listening address of the metrics server. (requires 'metrics-server')",
    name: "metrics-server-address"
  .}: IpAddress = IpAddress(family: IpAddressFamily.IPv4, address_v4: [127'u8, 0, 0, 1])

  metricsServerPort* {.
    desc: "Listening HTTP port of the metrics server. (requires 'metrics-server')",
    name: "metrics-server-port"
  .}: uint16 = 8008

  ## DNS discovery config
  dnsDiscoveryUrl* {.
    desc:
      "URL for DNS node list in format 'enrtree://<key>@<fqdn>', enables DNS Discovery",
    name: "dns-discovery-url"
  .}: string = ""

  ## Discovery v5 config
  discv5Discovery* {.
    desc: "Enable discovering nodes via Node Discovery v5. Default is true.",
    name: "discv5-discovery"
  .}: Opt[bool]

  discv5UdpPort* {.
    desc:
      "Listening UDP port for Node Discovery v5. 0 takes a free port. Default is 0, and 9000 on a kernel-only node. (requires 'discv5-discovery')",
    name: "discv5-udp-port"
  .}: Port = Port(0)

  discv5EnrAutoUpdate* {.
    desc:
      "Discovery can automatically update its ENR with the IP address " &
      "and UDP port as seen by other nodes it communicates with. " &
      "This option allows to enable/disable this functionality (requires 'discv5-discovery')",
    name: "discv5-enr-auto-update"
  .}: bool = false

  ## waku peer exchange config
  peerExchange* {.
    desc: "Enable waku peer exchange protocol (responder side). Default is true.",
    name: "peer-exchange"
  .}: bool = true

  peerExchangeNode* {.
    desc:
      "Peer multiaddr to send peer exchange requests to. (enables peer exchange protocol requester side)",
    name: "peer-exchange-node"
  .}: string = ""

  ## Rendez vous
  rendezvous* {.
    desc:
      "Enable waku rendezvous discovery server. Default is true on a relay node without service discovery (kademlia, in-process or plugin-hosted), false otherwise.",
    name: "rendezvous"
  .}: Opt[bool]

  #Mix config
  mix* {.
    desc:
      "Enable mix protocol. Default is the network preset's (true on logos.dev and logos.test), else " &
      $DefaultMix & ".",
    name: "mix"
  .}: Opt[bool]

  mixkey* {.
    desc:
      "ED25519 private key as 64 char hex string, without 0x. If not provided, a random key will be generated. (requires 'mix')",
    name: "mixkey"
  .}: Opt[string]

  mixnodes* {.
    desc:
      "A mix node to seed the pool with, as multiaddr:mixPubKey. The multiaddress carries a /p2p/<peer id> on TCP or QUIC-v1 over IPv4 (directly or through a circuit relay), or names its host (dns4), which is resolved after the mount. Takes an array. (requires 'mix')",
    name: "mixnode"
  .}: seq[MixNodePubInfo]

  mixAllowAllAddresses* {.
    desc:
      "By default, mix uses a mix node only at a public address. A private, a loopback or a circuit relay address needs this option. Set it on a node of a local simulation, a test or a private network. (requires 'mix')",
    name: "mix-allow-all-addresses"
  .}: bool = false

  mixKeyRotation* {.
    desc:
      "Rotate the mix key on a timer, as the Mix Key Rotation spec describes. The node then ignores 'mixkey' and 'mixnode', and takes mix keys from discovery only. Set it on every node of a network, or on none. Default is the network preset's (true on logos.dev), else false. (requires 'mix')",
    name: "mix-key-rotation"
  .}: Opt[bool]

  mixRlnRegistryId* {.
    desc:
      "Shared RLN module registry for Mix per-hop proofs; empty disables the adapter.",
    name: "mix-rln-registry-id"
  .}: string = ""

  mixRlnIdentifierHex* {.
    desc: "Mix application RLN identifier (32-byte hex).",
    name: "mix-rln-identifier-hex"
  .}: string = "6d69782d726c6e2d7370616d2d70726f74656374696f6e2f7631000000000000"

  mixRlnMetadataTopic* {.
    desc:
      "Delivery content topic for Mix proof metadata; required with mix-rln-registry-id.",
    name: "mix-rln-metadata-topic"
  .}: string = ""

  # Kademlia Discovery config
  enableKadDiscovery* {.
    desc:
      "Enable extended kademlia discovery. Can be enabled without bootstrap nodes for the first node in the network. Default is " &
      $DefaultKadEnabled & ".",
    name: "enable-kad-discovery"
  .}: Opt[bool]

  kadBootstrapNodes* {.
    desc:
      "Peer multiaddr for kademlia discovery bootstrap node (must include /p2p/<peerID>). Takes an array. (requires 'enable-kad-discovery')",
    name: "kad-bootstrap-node"
  .}: seq[string]

  kadRandomLookupIntervalSec* {.
    desc:
      "Interval seconds between random kademlia lookups. 0 (the default) disables them. (requires 'enable-kad-discovery')",
    name: "kad-random-lookup-interval"
  .}: uint32 = 0

  kadServiceLookupIntervalSec* {.
    desc:
      "Interval seconds between service-specific kademlia lookups. (requires 'enable-kad-discovery')",
    name: "kad-service-lookup-interval"
  .}: uint32 = 60

  # Plugin-hosted Kademlia discovery
  # The same service discovery as above, hosted by an externally registered
  # plugin instead of in-process; the lookup intervals above apply to whichever
  # is running.
  pluginKadDiscovery* {.
    desc:
      "Run kademlia service discovery through an externally registered plugin " &
      "instead of in-process. Does not turn kademlia on: 'enable-kad-discovery', " &
      "'kad-bootstrap-node' or the network preset does. Default is " &
      $DefaultPluginKadEnabled & ".",
    name: "plugin-kad-discovery"
  .}: bool = DefaultPluginKadEnabled

  ## websocket config
  websocketSupport* {.desc: "Enable websocket", name: "websocket-support".}: bool =
    false

  websocketPort* {.
    desc:
      "WebSocket listening port. 0 takes a free port. Default is 0, and 8000 on a kernel-only node. (requires 'websocket-support')",
    name: "websocket-port"
  .}: Port = Port(0)

  websocketSecureSupport* {.
    desc: "Enable secure websocket (requires 'websocket-support')",
    name: "websocket-secure-support"
  .}: bool = false

  websocketSecureKeyPath* {.
    desc:
      "Secure websocket key path: '/path/to/key.txt' (requires 'websocket-secure-support')",
    name: "websocket-secure-key-path"
  .}: string = ""

  websocketSecureCertPath* {.
    desc:
      "Secure websocket certificate path: '/path/to/cert.txt' (requires 'websocket-secure-support')",
    name: "websocket-secure-cert-path"
  .}: string = ""

  ## quic config
  quicSupport* {.desc: "Enable QUIC transport", name: "quic-support".}: bool = true

  quicPort* {.
    desc:
      "QUIC (UDP) listening port. Default is the TCP port ('tcp-port'). (requires 'quic-support')",
    name: "quic-port"
  .}: Opt[Port]

  ## Entries are merged over the default service limits (filter 100/1s, lightpush 5/1s, px 5/1s)
  ## unless a global entry is given, which replaces the defaults of the protocols not named
  rateLimits* {.
    desc:
      "Rate limit settings for different protocols, merged over the defaults filter:100/1s, lightpush:5/1s and px:5/1s." &
      " A protocol you do not set keeps its default, unless you give a global setting (no protocol), which then applies to every protocol you do not name." &
      " A volume of 0 disables the limit, e.g. lightpush:0/1s." &
      " Format: protocol:volume/period<unit>." &
      " Where 'protocol' can be one of: <store|storev3|lightpush|px|filter>; if not defined it means a global setting." &
      " 'volume' and 'period' must be integer values." &
      " 'unit' must be one of <h|m|s|ms> - hours, minutes, seconds, milliseconds respectively. " &
      "Takes an array.",
    name: "rate-limit"
  .}: seq[string] = newSeq[string](0)

  localStoragePath* {.desc: "Path to store local data.", name: "local-storage-path".}:
    string = "./data"

proc parseCmdArg*(T: type LogosDeliveryMode, s: string): T {.raises: [ValueError].} =
  case s.strip().toLowerAscii()
  of "core":
    return LogosDeliveryMode.Core
  of "edge":
    return LogosDeliveryMode.Edge
  else:
    raise
      newException(ValueError, "invalid mode (expected 'Core' or 'Edge'): '" & s & "'")

func init*(T: type NodeLibConf, mode: LogosDeliveryMode): NodeLibConf =
  ## The defaults of a node with the Messaging API in `mode`.
  let flags = protocolFlags(mode)
  return NodeLibConf(
    mode: Opt.some(mode),
    relay: flags.relay,
    filter: flags.filter,
    lightpush: flags.lightpush,
  )

func defaultKernelOnlyLibConf*(): NodeLibConf =
  ## A kernel-only node has static ports.
  return NodeLibConf(
    messagingApi: false,
    tcpPort: Port(60000),
    discv5UdpPort: Port(9000),
    websocketPort: Port(8000),
  )

func webSocketConf(self: NodeLibConf): Result[Opt[WebSocketConf], string] =
  ## Secure websocket turns websocket on.
  if not (self.websocketSupport or self.websocketSecureSupport):
    return ok(Opt.none(WebSocketConf))
  if not self.websocketSecureSupport:
    return ok(Opt.some(WebSocketConf(port: self.websocketPort)))
  let (keyPath, certPath) = (self.websocketSecureKeyPath, self.websocketSecureCertPath)
  if keyPath == "":
    return err("WebSocketSecure enabled but key path is not specified")
  if certPath == "":
    return err("WebSocketSecure enabled but cert path is not specified")
  let secureConf = WebSocketSecureConf(keyPath: keyPath, certPath: certPath)
  return ok(
    Opt.some(WebSocketConf(port: self.websocketPort, secureConf: Opt.some(secureConf)))
  )

func restServerConf(self: NodeLibConf): Result[Opt[RestServerConf], string] =
  if not self.rest:
    return ok(Opt.none(RestServerConf))
  # A capacity of 0 drops every message, and relay cache eviction crashes on it.
  if self.restRelayCacheCapacity == 0:
    return err("restServer.relayCacheCapacity must be at least 1")
  if self.restMessagingCacheCapacity == 0:
    return err("restServer.messagingCacheCapacity must be at least 1")
  return ok(
    Opt.some(
      RestServerConf(
        allowOrigin: self.restAllowOrigin,
        listenAddress: self.restAddress,
        port: Port(self.restPort),
        admin: self.restAdmin,
        relayCacheCapacity: self.restRelayCacheCapacity,
        messagingCacheCapacity: self.restMessagingCacheCapacity,
      )
    )
  )

proc init(
    T: typedesc[TransportConf], conf: NodeLibConf
): Result[TransportConf, string] =
  var nat = NatStrategy(kind: NatNone)
  if conf.nat.strip() != "":
    nat = parseNatStrategy(conf.nat).valueOr:
      return err("Invalid NAT strategy: " & error)
  return ok(
    TransportConf(
      address: conf.listenAddress,
      tcpPort: conf.tcpPort,
      quic: conf.quicSupport,
      quicPort: conf.quicPort,
      websocket: ?conf.webSocketConf(),
      nat: nat,
      extMultiAddrs: conf.extMultiAddrs,
      dns4DomainName: conf.dns4DomainName,
      dnsNameServers: conf.dnsAddrsNameServers,
      circuitRelayClient: conf.circuitRelayClient,
    )
  )

proc init(T: typedesc[NodeConf], conf: NodeLibConf): Result[NodeConf, string] =
  return ok(
    NodeConf(
      nodeKey: conf.nodeKey,
      transport: ?TransportConf.init(conf),
      peerManager: PeerManagerConf(
        maxConnections: conf.maxConnections,
        # An unset ratio takes NodeConf's default.
        relayServiceRatio:
          if conf.relayServiceRatio == "":
            PeerManagerConf().relayServiceRatio
          else:
            conf.relayServiceRatio,
        colocationLimit: conf.colocationLimit,
        relayShardedPeerManagement: conf.relayShardedPeerManagement,
        peerPersistence: conf.peerPersistence,
      ),
      subscriptions:
        SubscriptionsConf(shards: conf.shards, contentTopics: conf.contentTopics),
      archive: ArchiveConf(
        messageDbUrl: conf.storeMessageDbUrl,
        messageRetentionPolicy: conf.storeMessageRetentionPolicy,
        messageDbVacuum: conf.storeMessageDbVacuum,
        maxNumDbConnections: conf.storeMaxNumDbConnections,
      ),
      rateLimits: conf.rateLimits,
      discovery: DiscoveryNodeConf(
        discv5UdpPort: conf.discv5UdpPort,
        enrTreeUrl: conf.dnsDiscoveryUrl,
        discv5EnrAutoUpdate: conf.discv5EnrAutoUpdate,
        kademliaInPlugin: conf.pluginKadDiscovery,
        kademliaRandomLookupIntervalSec: conf.kadRandomLookupIntervalSec,
        kademliaServiceLookupIntervalSec: conf.kadServiceLookupIntervalSec,
        peerExchange: conf.peerExchange,
        peerExchangeNode: conf.peerExchangeNode,
      ),
      rln: kernel_conf.RlnConf(
        userMessageLimit: conf.rlnRelayUserMessageLimit,
        credPath: conf.rlnRelayCredPath,
        credPassword: conf.rlnRelayCredPassword,
        credIndex: conf.rlnRelayCredIndex,
        ethClientUrls: conf.ethClientUrls.mapIt(string(it)),
      ),
      storagePath: conf.localStoragePath,
      rest: ?conf.restServerConf(),
      metrics:
        if conf.metricsServer:
          Opt.some(
            MetricsServerConf(
              httpAddress: conf.metricsServerAddress,
              httpPort: Port(conf.metricsServerPort),
            )
          )
        else:
          Opt.none(MetricsServerConf),
      log: LogConf(level: conf.logLevel, format: conf.logFormat, output: conf.logOutput),
    )
  )

func init(
    T: typedesc[ProtocolsConf], conf: NodeLibConf, network: NetworkConf
): ProtocolsConf =
  ## Mix is mounted when the network runs it, unless `conf` sets it.
  ProtocolsConf(
    relay: conf.relay,
    lightpush: LightpushConf(enabled: conf.lightpush, lightpushNode: conf.lightpushnode),
    filter: FilterConf(enabled: conf.filter, filterNode: conf.filternode),
    store: StoreConf(
      enabled: conf.store,
      configuredStoreNodesOnly: conf.configuredStoreNodesOnly,
      sync:
        if conf.storeSync:
          Opt.some(
            StoreSyncConf(
              intervalSec: conf.storeSyncInterval,
              rangeSec: conf.storeSyncRange,
              relayJitterSec: conf.storeSyncRelayJitter,
            )
          )
        else:
          Opt.none(StoreSyncConf),
      storeNode: conf.storenode,
    ),
    mix: kernel_conf.MixConf(
      enabled: conf.mix.get(network.mix.enabled),
      mixKey: conf.mixkey,
      allowAllAddresses: conf.mixAllowAllAddresses,
      rlnRegistryId: conf.mixRlnRegistryId,
    ),
  )

proc warnOverride[T](used: Opt[T], preset: T, msg: static string) =
  ## A set option wins over the preset; say so when they differ.
  if used.isSome() and used.get() != preset:
    warn msg, used = used.get(), discarded = preset

proc warnPresetOverrides(self: NodeLibConf, preset: NetworkConf) =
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
  if self.relay and preset.rln.required:
    warnOverride(
      self.rlnRelayUserMessageLimit, preset.rln.userMessageLimit,
      "RLN Relay User Message Limit was provided alongside a network conf",
    )
    if preset.rln.ethContractAddress == "" and self.rlnRelay == Opt.some(false):
      notice "RLN relay is off on this node; the network preset runs it on a host's RLN plugin"

proc init(
    T: typedesc[RlnNetworkConf], conf: NodeLibConf, preset: RlnNetworkConf
): Result[RlnNetworkConf, string] =
  var rln = preset.forNode(conf.relay)
  if conf.rlnRelay.isSome():
    rln.enabled = conf.rlnRelay
  # With RLN off, `checkRln` would read this option as the network's contract.
  if conf.rlnRelayEthContractAddress != "" and rln.enabled != Opt.some(false):
    rln.ethContractAddress = conf.rlnRelayEthContractAddress
  if conf.rlnRelayChainId != 0:
    rln.chainId = conf.rlnRelayChainId.u256
  if conf.rlnEpochSizeSec.isSome():
    rln.epochSizeSec = conf.rlnEpochSizeSec.get()
  if conf.rlnDisableValidation.isSome():
    rln.validation = not conf.rlnDisableValidation.get()
  ?rln.checkAgainstPreset(preset, conf.relay)
  return ok(rln)

proc init(
    T: typedesc[ShardingConf], conf: NodeLibConf, presetSharding: ShardingConf
): Result[ShardingConf, string] =
  if conf.autoshardingShards.len > 0:
    let shards = conf.autoshardingShards
    if conf.numShardsInNetwork != 0 and conf.numShardsInNetwork.int != shards.len:
      return err(
        "autosharding-shards must hold num-shards-in-network values: " &
          $conf.numShardsInNetwork & ", got: " & $shards.len
      )
    if ShardIds.init(shards).hasDuplicates():
      return err("autosharding-shards must not repeat a shard: " & $shards)
    return ok(ShardingConf.autoSharding(shards))
  if conf.numShardsInNetwork != 0:
    return ok(ShardingConf.autoSharding(numShards = conf.numShardsInNetwork))
  return ok(presetSharding)

proc init(
    T: typedesc[NetworkConf], conf: NodeLibConf, preset: Opt[NetworkPresetConf]
): Result[NetworkConf, string] =
  var net =
    if preset.isSome():
      ?NetworkConf.init(preset.get())
    else:
      NetworkConf(discovery: DiscoveryNetworkConf(discv5: false))

  if preset.isSome():
    conf.warnPresetOverrides(net)
  net.clusterId = conf.clusterId.get(net.clusterId)
  net.sharding = ?ShardingConf.init(conf, net.sharding)
  if conf.maxMessageSize != "":
    net.maxMessageSizeBytes = parseMsgSize(conf.maxMessageSize).valueOr:
      return err("invalid max message size: " & error)
  net.protectedShards = conf.protectedShards
  if conf.extraListenShards.len > 0:
    net.extraListenShards = conf.extraListenShards

  let presetEntryNodes = net.entryNodes
  net.entryNodes = conf.entryNodes & net.entryNodes

  var kadNodes = conf.kadBootstrapNodes & net.discovery.kadBootstrapNodes
  if conf.pluginKadDiscovery and preset.isSome() and not net.discovery.kademlia:
    let staticNodes = entryStaticNodes(presetEntryNodes).valueOr:
      return
        err("could not add the preset's entry nodes to the Kademlia nodes: " & error)
    kadNodes.add(staticNodes)
  net.discovery.kadBootstrapNodes = kadNodes
  # Without a preset, bootstrap nodes turn Kademlia on.
  net.discovery.kademlia = conf.enableKadDiscovery.get(
    net.discovery.kademlia or (preset.isNone() and kadNodes.len > 0)
  )
  if conf.rendezvous.isSome():
    net.discovery.rendezvous = conf.rendezvous
  net.discovery.discv5 = conf.discv5Discovery.get(net.discovery.discv5)

  net.rln = ?RlnNetworkConf.init(conf, net.rln)

  net.mix.keyRotation = conf.mixKeyRotation.get(net.mix.keyRotation)
  net.mix.nodes = conf.mixnodes & net.mix.nodes
  net.mix.rlnIdentifierHex = conf.mixRlnIdentifierHex
  net.mix.rlnMetadataTopic = conf.mixRlnMetadataTopic
  return ok(net)

func ignoredFlagWarnings*(n, defaults: NodeLibConf, k: KernelConf): seq[string] =
  ## Options that differ from `defaults` while the feature they configure is off
  ## in `k`, the effective config (mode and preset applied).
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

  # (option, parent option, parent enabled, option set)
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
      warnings.add(flag & " is ignored: " & parent & " is not enabled")
  if mix and net.mix.keyRotation and n.mixnodes.len > 0:
    warnings.add(
      "mixnode is ignored: with mix key rotation, mix keys come from discovery only"
    )
  return warnings

proc logIgnoredOptions(warnings: openArray[string]) =
  for msg in warnings:
    warn "configuration option ignored", detail = msg

proc buildKernelConf(self: NodeLibConf): Result[KernelConf, string] =
  let preset = toNetworkPresetConf(self.preset, self.clusterId).valueOr:
    return err("Error determining cluster from preset: " & $error)
  let network = NetworkConf.init(self, preset).valueOr:
    return err("invalid network config: " & error)
  return ok(
    KernelConf(
      networkConf: network,
      protocolsConf: ProtocolsConf.init(self, network),
      nodeConf: ?NodeConf.init(self),
    )
  )

proc init*(T: typedesc[KernelConf], conf: NodeLibConf): Result[KernelConf, string] =
  ## The `KernelConf` of `conf`, warning about each option it ignores.
  var expanded = conf
  # A network preset decides discv5 for a config that does not set it.
  if conf.discv5Discovery.isNone() and conf.preset.strip() == "":
    expanded.discv5Discovery = Opt.some(true)
  let k = expanded.buildKernelConf().valueOr:
    return err("invalid kernel config: " & error)
  logIgnoredOptions(ignoredFlagWarnings(expanded, defaultKernelOnlyLibConf(), k))
  return ok(k)

func messagingOptionsSet(conf: NodeLibConf): seq[string] =
  let options = {
    "reliability": conf.reliabilityEnabled.isSome(),
    "anonymity-level": conf.anonymityLevel.isSome(),
    "rate-limit-enabled": conf.rateLimitEnabled.isSome(),
    "rate-limit-epoch-sec": conf.rateLimitEpochPeriodSec.isSome(),
    "rate-limit-messages-per-epoch": conf.rateLimitMessagesPerEpoch.isSome(),
    "rate-limit-approached-threshold-percent":
      conf.rateLimitApproachedThresholdPercent.isSome(),
    "backfill-enabled": conf.backfillEnabled.isSome(),
    "backfill-request-timeout-seconds": conf.backfillRequestTimeoutSeconds.isSome(),
  }
  var names: seq[string]
  for (name, isSet) in options:
    if isSet:
      names.add(name)
  return names

func init(T: type MessagingConf, conf: NodeLibConf): MessagingConf =
  var m = MessagingConf()
  m.reliability = conf.reliabilityEnabled.get(m.reliability)
  m.anonymityLevel = conf.anonymityLevel.get(m.anonymityLevel)
  m.rateLimit.enabled = conf.rateLimitEnabled.get(m.rateLimit.enabled)
  m.rateLimit.epochPeriodSec =
    conf.rateLimitEpochPeriodSec.get(m.rateLimit.epochPeriodSec)
  m.rateLimit.messagesPerEpoch =
    conf.rateLimitMessagesPerEpoch.get(m.rateLimit.messagesPerEpoch)
  m.rateLimit.approachedThresholdPercent =
    conf.rateLimitApproachedThresholdPercent.get(m.rateLimit.approachedThresholdPercent)
  m.backfill = conf.backfillEnabled.get(m.backfill)
  m.backfillRequestTimeoutSec =
    conf.backfillRequestTimeoutSeconds.get(m.backfillRequestTimeoutSec)
  return m

proc init*(
    T: type LogosDeliveryConf, conf: NodeLibConf
): Result[LogosDeliveryConf, string] =
  ## With `messagingApi`, `mode` is required; its protocol defaults are already
  ## in `conf` (`NodeLibConf.init`). Without it, a kernel-only node.
  if not conf.messagingApi:
    if conf.mode.isSome():
      return err("a kernel-only node takes no mode: drop 'mode' or 'messaging-api'")
    let messagingOptions = conf.messagingOptionsSet()
    if messagingOptions.len > 0:
      return err(
        "the Messaging API options need messaging-api: " & messagingOptions.join(", ")
      )
    let kernel = KernelConf.init(conf).valueOr:
      return err("invalid kernel-only config: " & error)
    return ok(LogosDeliveryConf(kernelConf: kernel))

  if conf.mode.isNone():
    return err(
      "mode is required: 'Core' or 'Edge' (a kernel-only node sets 'messaging-api' to false instead)"
    )
  let kernel = KernelConf.init(conf).valueOr:
    return err("invalid kernel config of a messaging node: " & error)
  return ok(
    LogosDeliveryConf(
      kernelConf: kernel, messagingConf: Opt.some(MessagingConf.init(conf))
    )
  )
