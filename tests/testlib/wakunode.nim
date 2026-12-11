import
  std/[sets, tables],
  results,
  chronicles,
  chronos,
  metrics,
  libp2p/switch,
  libp2p/builders,
  libp2p/nameresolving/nameresolver,
  libp2p/crypto/crypto as libp2p_keys,
  eth/common/keys as eth_keys
import
  logos_delivery/waku/[
    waku_node,
    waku_relay,
    net/net_config,
    waku_core/topics,
    waku_core/metric_labels,
    node/waku_switch,
    node/peer_manager,
    node/node_telemetry,
    waku_enr,
    discovery/waku_discv5,
    factory/waku_conf,
    factory/builder,
    common/logging,
    persistency/persistency,
  ],
  logos_delivery/conf/kernel_conf,
  logos_delivery/conf/adaptors/waku_conf_adaptor,
  ./common

# Waku node

proc defaultTestKernelConf*(): KernelConf =
  ## A relay node on cluster 0 and its single autosharding shard, on
  ## auto-assigned ports, with no discovery, QUIC or NAT gateway probing.
  return KernelConf(
    networkConf: NetworkConf(
      clusterId: DefaultClusterId,
      sharding: ShardingConf.autoSharding(numShards = 1),
      maxMessageSizeBytes: 1024 * 1024,
      discovery: DiscoveryNetworkConf(discv5: false, rendezvous: Opt.some(true)),
    ),
    protocolsConf:
      ProtocolsConf(relay: true, filter: kernel_conf.FilterConf(maxPeersToServe: 500)),
    nodeConf: NodeConf(
      transport:
        TransportConf(address: parseIpAddress("0.0.0.0"), tcpPort: Port(0), quic: false),
      subscriptions: SubscriptionsConf(shards: @[DefaultShardId]),
      archive: ArchiveConf(messageDbMigration: false),
      discovery: DiscoveryNodeConf(discv5UdpPort: Port(0), discv5EnrAutoUpdate: true),
      rest: RestConf(port: 0),
      metrics: MetricsConf(logging: false),
      storagePath: InMemoryStoragePath,
    ),
  )

proc defaultTestWakuConf*(): WakuConf =
  return defaultTestKernelConf().toWakuConf().value

proc newTestWakuNode*(
    nodeKey: crypto.PrivateKey,
    bindIp: IpAddress = parseIpAddress("0.0.0.0"),
    bindPort: Port = Port(0),
    extIp = Opt.none(IpAddress),
    extPort = Opt.none(Port),
    extMultiAddrs = newSeq[MultiAddress](),
    extMultiAddrsOnly = false,
    peerStorage: PeerStorage = nil,
    maxConnections = MaxConnections,
    wsBindPort: Port = (Port) 8000,
    wsEnabled: bool = false,
    wssEnabled: bool = false,
    quicBindPort: Port = (Port) 0,
    quicEnabled: bool = true,
    secureKey: string = "",
    secureCert: string = "",
    wakuFlags = Opt.none(CapabilitiesBitfield),
    nameResolver: NameResolver = nil,
    sendSignedPeerRecord = false,
    dns4DomainName = Opt.none(string),
    discv5UdpPort = Opt.none(Port),
    agentString = Opt.none(string),
    peerStoreCapacity = Opt.none(int),
    clusterId = DefaultClusterId,
    subscribeShards = @[DefaultShardId],
): WakuNode =
  logging.setupLog(enabledLogLevel, logging.LogFormat.TEXT)

  # quic won't bind 0.0.0.0 wildcard, use loopback for tests
  let bindIp =
    if quicEnabled and $bindIp == "0.0.0.0":
      parseIpAddress("127.0.0.1")
    else:
      bindIp

  # reuse bindPort for quic so the enr addr is dialable; port 0 would advertise /udp/0
  let quicBindPort =
    if quicEnabled and quicBindPort == Port(0): bindPort else: quicBindPort

  # Update extPort to default value if it's missing and there's an extIp or a DNS domain
  let extPort =
    if (extIp.isSome() or dns4DomainName.isSome()) and extPort.isNone():
      Opt.some(Port(0))
    else:
      extPort

  var conf = defaultTestWakuConf()

  conf.clusterId = clusterId
  conf.subscribeShards = subscribeShards

  # A dns4 name is announced as-is. A caller that needs the resolved IP
  # in the ENR resolves the name and passes it as extIp.
  let netConf = NetConfig.init(
    clusterId = conf.clusterId,
    bindIp = bindIp,
    bindPort = bindPort,
    extIp = extIp,
    extPort = extPort,
    extMultiAddrs = extMultiAddrs,
    extMultiAddrsOnly = extMultiAddrsOnly,
    wsBindPort = Opt.some(wsBindPort),
    wsEnabled = wsEnabled,
    wssEnabled = wssEnabled,
    quicBindPort = Opt.some(quicBindPort),
    quicEnabled = quicEnabled,
    dns4DomainName = dns4DomainName,
    discv5UdpPort = discv5UdpPort,
    wakuFlags = wakuFlags,
  ).valueOr:
    raise newException(Defect, "Invalid network configuration: " & error)

  var enrBuilder = EnrBuilder.init(nodeKey)

  enrBuilder.withWakuRelaySharding(
    RelayShards(clusterId: conf.clusterId, shardIds: conf.subscribeShards)
  ).isOkOr:
    raise newException(Defect, "Invalid record: " & $error)

  enrBuilder.withIpAddressAndPorts(
    ipAddr = netConf.enrIp, tcpPort = netConf.enrPort, udpPort = netConf.discv5UdpPort
  )

  enrBuilder.withMultiaddrs(netConf.enrMultiaddrs)

  if netConf.wakuFlags.isSome():
    enrBuilder.withWakuCapabilities(netConf.wakuFlags.get())

  let record = enrBuilder.build().valueOr:
    raise newException(Defect, "Invalid record: " & $error)

  var builder = WakuNodeBuilder.init()
  builder.withRng(rng())
  builder.withNodeKey(nodeKey)
  builder.withRecord(record)
  builder.withNetworkConfiguration(netConf)
  builder.withPeerStorage(peerStorage, capacity = peerStoreCapacity)
  builder.withSwitchConfiguration(
    maxConnections = Opt.some(maxConnections),
    nameResolver = nameResolver,
    sendSignedPeerRecord = sendSignedPeerRecord,
    secureKey =
      if secureKey != "":
        Opt.some(secureKey)
      else:
        Opt.none(string),
    secureCert =
      if secureCert != "":
        Opt.some(secureCert)
      else:
        Opt.none(string),
    agentString = agentString,
  )

  return builder.build().get()

proc boundTcpPort*(node: WakuNode): Port =
  let ports = getPorts(node.switch.peerInfo.listenAddrs).valueOr:
    raiseAssert "getPorts failed: " & error
  if ports.tcpPort.isNone():
    raiseAssert "no tcp listen address in " & $node.switch.peerInfo.listenAddrs
  ports.tcpPort.get()

proc hasMeshPeer*(relay: WakuRelay, topic: PubsubTopic, peer: PeerId): bool =
  for p in relay.mesh.getOrDefault(topic):
    if p.peerId == peer:
      return true
  false

proc hasMeshPeer*(node: WakuNode, topic: PubsubTopic, peer: PeerId): bool =
  node.wakuRelay.hasMeshPeer(topic, peer)

proc hasGossipsubPeer*(relay: WakuRelay, topic: PubsubTopic, peer: PeerId): bool =
  for p in relay.gossipsub.getOrDefault(topic):
    if p.peerId == peer:
      return true
  false

proc hasGossipsubPeer*(node: WakuNode, topic: PubsubTopic, peer: PeerId): bool =
  node.wakuRelay.hasGossipsubPeer(topic, peer)

proc nodeMessagesCount*(labelValues: openArray[string]): float64 =
  try:
    return logos_delivery_node_messages.value(labelValues)
  except KeyError:
    return 0.0

proc nodeErrorCount*(errorType: string): float64 =
  try:
    return logos_delivery_node_errors.valueByName(
      "logos_delivery_node_errors_total", [errorType]
    )
  except ValueError:
    return 0.0

proc setLabelDefaultShard*(self: WakuNode) =
  ## The factory sets the metric topics; nodes built in tests have none.
  if not self.wakuRelay.isNil():
    self.wakuRelay.metricTopics = TopicLabels.init(DefaultClusterId, [DefaultShardId])

proc relayNetworkBytes*(labelValues: openArray[string]): float64 =
  ## The relay does not export this counter, so it is found in the registry by name.
  {.gcsafe.}:
    for collector in defaultRegistry.collectors:
      if collector.name == "logos_delivery_relay_network_bytes":
        try:
          return collector.valueByName(
            "logos_delivery_relay_network_bytes_total", labelValues
          )
        except ValueError:
          return 0.0
  return 0.0
