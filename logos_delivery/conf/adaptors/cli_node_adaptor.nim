## The `NodeConf` of a `NodeCliConf`.

{.push raises: [].}

import std/[sequtils, strutils], results, stint
import logos_delivery/waku/factory/waku_conf, tools/confutils/cli_args, ../kernel_conf

proc toTransportConf(n: NodeCliConf): Result[TransportConf, string] =
  var nat = NatStrategy(kind: NatNone)
  if n.nat.strip() != "":
    nat = parseNatStrategy(n.nat).valueOr:
      return err("Invalid NAT strategy: " & error)
  let natExtIp =
    if nat.kind == NatExtIp:
      Opt.some(nat.extIp)
    else:
      Opt.none(IpAddress)
  return ok(
    TransportConf(
      address: n.listenAddress,
      tcpPort: n.tcpPort,
      quic: n.quicSupport,
      quicPort: n.quicPort,
      websocket: kernel_conf.WebsocketConf(
        enabled: n.websocketSupport,
        port: n.websocketPort,
        secure: n.websocketSecureSupport,
        secureKeyPath: n.websocketSecureKeyPath,
        secureCertPath: n.websocketSecureCertPath,
      ),
      nat: nat.kind,
      natExtIp: natExtIp,
      extMultiAddrs: n.extMultiAddrs,
      dns4DomainName: n.dns4DomainName,
      dnsNameServers: n.dnsAddrsNameServers,
      circuitRelayClient: n.circuitRelayClient,
    )
  )

proc toNodeConf*(n: NodeCliConf): Result[NodeConf, string] =
  return ok(
    NodeConf(
      nodeKey: n.nodeKey,
      transport: ?n.toTransportConf(),
      peerManager: PeerManagerConf(
        maxConnections: n.maxConnections,
        relayServiceRatio: n.relayServiceRatio,
        colocationLimit: n.colocationLimit,
        relayShardedPeerManagement: n.relayShardedPeerManagement,
        peerPersistence: n.peerPersistence,
      ),
      subscriptions: SubscriptionsConf(shards: n.shards, contentTopics: n.contentTopics),
      archive: ArchiveConf(
        messageDbUrl: n.storeMessageDbUrl,
        messageRetentionPolicy: n.storeMessageRetentionPolicy,
        messageDbVacuum: n.storeMessageDbVacuum,
        maxNumDbConnections: n.storeMaxNumDbConnections,
      ),
      rateLimits: n.rateLimits,
      discovery: DiscoveryNodeConf(
        discv5UdpPort: n.discv5UdpPort,
        enrTreeUrl: n.dnsDiscoveryUrl,
        discv5EnrAutoUpdate: n.discv5EnrAutoUpdate,
        kademliaInPlugin: n.pluginKadDiscovery.get(false),
        kademliaRandomLookupIntervalSec: n.kadRandomLookupIntervalSec,
        kademliaServiceLookupIntervalSec: n.kadServiceLookupIntervalSec,
        peerExchange: n.peerExchange.get(false),
        peerExchangeNode: n.peerExchangeNode,
      ),
      rln: kernel_conf.RlnConf(
        userMessageLimit: n.rlnRelayUserMessageLimit,
        credPath: n.rlnRelayCredPath,
        credPassword: n.rlnRelayCredPassword,
        credIndex: n.rlnRelayCredIndex,
        ethClientUrls: n.ethClientUrls.mapIt(string(it)),
      ),
      storagePath: n.localStoragePath,
      rest: RestConf(
        enabled: n.rest,
        address: n.restAddress,
        port: n.restPort,
        relayCacheCapacity: n.restRelayCacheCapacity,
        messagingCacheCapacity: n.restMessagingCacheCapacity,
        admin: n.restAdmin,
        allowOrigin: n.restAllowOrigin,
      ),
      metrics: MetricsConf(
        enabled: n.metricsServer,
        address: n.metricsServerAddress,
        port: n.metricsServerPort,
      ),
      log: LogConf(level: n.logLevel, format: n.logFormat, output: n.logOutput),
    )
  )

{.pop.}
