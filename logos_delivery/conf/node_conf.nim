## What is this node's own: identity, transport, storage, credentials, log.

{.push raises: [].}

import std/net, results, libp2p/crypto/crypto
import
  logos_delivery/waku/net/nat_strategy,
  logos_delivery/waku/common/logging,
  logos_delivery/waku/persistency/persistency

export net, crypto, nat_strategy, logging

const git_version {.strdefine.} = "(unknown)"
  ## The same `-d:git_version` build flag that `cli_args` reads.

const DefaultAgentString* = "logos-delivery-" & git_version

type
  WebsocketConf* = object
    enabled*: bool
    port*: Port = Port(8000)
    secure*: bool
    secureKeyPath*: string
    secureCertPath*: string

  TransportConf* = object
    address*: IpAddress = static parseIpAddress("0.0.0.0")
    tcpPort*: Port = Port(60000)
    portsShift*: uint16 ## Added to every port but an auto-assigned (0) one.
    quic*: bool = true
    quicPort*: Opt[Port] ## Unset: the TCP port.
    websocket*: WebsocketConf
    nat*: NatStrategyKind = NatNone
    natExtIp*: Opt[IpAddress] ## Required by `NatExtIp`.
    natDiscoveryTimeoutMs*: uint32 = DefaultNatDiscoveryTimeoutMs
    extMultiAddrs*: seq[string]
    extMultiAddrsOnly*: bool ## Announce `extMultiAddrs` only.
    dns4DomainName*: string
    dnsNameServers*: seq[IpAddress] ## Empty: the host's resolver.
    circuitRelayClient*: bool

  PeerManagerConf* = object
    maxConnections*: int = 150
    relayServiceRatio*: string = "50:50"
    colocationLimit*: int = 5
    relayShardedPeerManagement*: bool
    peerPersistence*: bool
    peerStoreCapacity*: Opt[int] ## Unset: the peer manager's.
    staticNodes*: seq[string] ## Multiaddrs dialled as given, on top of the entry nodes.

  SubscriptionsConf* = object
    shards*: seq[uint16] ## Empty: every shard of the network.
    contentTopics*: seq[string]

  ArchiveConf* = object
    messageDbUrl*: string = "sqlite://store.sqlite3"
    messageRetentionPolicy*: string = "time:172800"
    messageDbVacuum*: bool
    messageDbMigration*: bool = true
    maxNumDbConnections*: int = 50

  DiscoveryNodeConf* = object
    discv5UdpPort*: Port = Port(9000)
    enrTreeUrl*: string
      ## DNS discovery from this `enrtree:` URL instead of the network's.
    discv5EnrAutoUpdate*: bool
    discv5TableIpLimit*: uint = 10
    discv5BucketIpLimit*: uint = 2
    discv5BitsPerHop*: int = 1
    kademliaInPlugin*: bool
      ## Kademlia runs in the host's plugin instead of in this process.
    kademliaRandomLookupIntervalSec*: uint32 ## 0: no random lookups.
    kademliaServiceLookupIntervalSec*: uint32 = 60 ## 0: 60 s.
    peerExchange*: bool ## Serve peer exchange.
    peerExchangeNode*: string
    relayPeerExchange*: bool ## Relay's own peer exchange, on top of the protocol.

  RlnConf* = object
    userMessageLimit*: Opt[uint64] ## Unset: the network's.
    credPath*: string
    credPassword*: string
    credIndex*: Opt[uint]
    ethClientUrls*: seq[string]

  RestConf* = object
    enabled*: bool
    address*: IpAddress = static parseIpAddress("127.0.0.1")
    port*: uint16 = 8645
    relayCacheCapacity*: uint32 = 50
    messagingCacheCapacity*: uint32 = 50
    admin*: bool
    allowOrigin*: seq[string]

  MetricsConf* = object
    enabled*: bool
    address*: IpAddress = static parseIpAddress("127.0.0.1")
    port*: uint16 = 8008
    logging*: bool = true

  LogConf* = object
    level*: LogLevel = LogLevel.INFO
    format*: LogFormat = LogFormat.TEXT
    output*: string ## Empty: the process-wide destination.

  NodeConf* = object
    nodeKey*: Opt[PrivateKey] ## Unset: a new identity.
    agentString*: string = DefaultAgentString
    transport*: TransportConf
    peerManager*: PeerManagerConf
    subscriptions*: SubscriptionsConf
    archive*: ArchiveConf
    rateLimits*: seq[string]
    discovery*: DiscoveryNodeConf
    rln*: RlnConf
    storagePath*: string = DefaultStoragePath
    rest*: RestConf
    metrics*: MetricsConf
    log*: LogConf

{.pop.}
