## What is this node's own: identity, transport, storage, credentials, log.

{.push raises: [].}

import std/net, results, libp2p/crypto/crypto
import
  logos_delivery/waku/net/nat_strategy,
  logos_delivery/waku/common/logging,
  logos_delivery/waku/persistency/persistency
from logos_delivery/waku/factory/waku_conf import WebSocketConf, WebSocketSecureConf

export net, crypto, nat_strategy, logging, WebSocketConf, WebSocketSecureConf

type
  TransportConf* = object
    address*: IpAddress = static parseIpAddress("0.0.0.0")
    tcpPort*: Port = Port(60000)
    quic*: bool = true
    quicPort*: Opt[Port] ## Unset: the TCP port.
    websocket*: Opt[WebSocketConf] ## Unset: no websocket.
    nat*: NatStrategyKind = NatNone
    natExtIp*: Opt[IpAddress] ## Required by `NatExtIp`.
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
    kademliaInPlugin*: bool
      ## Kademlia runs in the host's plugin instead of in this process.
    kademliaRandomLookupIntervalSec*: uint32 ## 0: no random lookups.
    kademliaServiceLookupIntervalSec*: uint32 = 60 ## 0: 60 s.
    peerExchange*: bool ## Serve peer exchange.
    peerExchangeNode*: string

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

  LogConf* = object
    level*: LogLevel = LogLevel.INFO
    format*: LogFormat = LogFormat.TEXT
    output*: string ## Empty: the process-wide destination.

  NodeConf* = object
    nodeKey*: Opt[PrivateKey] ## Unset: a new identity.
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
