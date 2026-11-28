import libp2p/crypto/crypto
import libp2p/crypto/rng
{.push raises: [].}

import
  std/[sequtils, strutils, sets, net, json],
  results,
  chronos,
  chronicles,
  metrics,
  bearssl/rand,
  libp2p/multiaddress,
  eth/common/keys as eth_keys,
  eth/p2p/discoveryv5/node,
  eth/p2p/discoveryv5/protocol
import brokers/[event_broker, broker_context]
import
  logos_delivery/waku/[
    net/auto_port,
    node/enr_addresses,
    node/peer_manager/peer_manager,
    waku_core,
    waku_enr,
    api/events/discovery_events,
    api/events/subscription_events,
  ]

export protocol, waku_enr

declarePublicCounter logos_delivery_discv5_errors,
  "number of waku discv5 errors", ["type"]

const recordConversionFailure = "record_conversion_failure"

logScope:
  topics = "waku discv5"

## Config

# TODO: merge both conf
type Discv5Conf* {.requiresInit.} = object
  # TODO: This should probably be an option on the builder
  # But translated to everything else "false" on the config
  bootstrapNodes*: seq[string]
  udpPort*: Port
  tableIpLimit*: uint
  bucketIpLimit*: uint
  bitsPerHop*: int
  enrAutoUpdate*: bool

type WakuDiscoveryV5Config* = object
  discv5Config*: Opt[DiscoveryConfig]
  address*: IpAddress
  port*: Port
  privateKey*: eth_keys.PrivateKey
  bootstrapRecords*: seq[waku_enr.Record]
  autoupdateRecord*: bool

## Protocol

type WakuDiscv5Predicate* =
  proc(record: waku_enr.Record): bool {.closure, gcsafe, raises: [].}

type WakuDiscoveryV5* = ref object
  conf: WakuDiscoveryV5Config
  protocol*: protocol.Protocol
  listening*: bool
  predicate: Opt[WakuDiscv5Predicate]
  peerManager: Opt[PeerManager]
  brokerCtx: BrokerContext
    ## Captured at construction; the context the node emits shard
    ## subscription changes on.
  shardSubListener: Opt[ShardSubscribedEventListener]
  shardUnsubListener: Opt[ShardUnsubscribedEventListener]

proc shardingPredicate*(
    record: Record, bootnodes: seq[Record] = @[]
): Opt[WakuDiscv5Predicate] =
  ## Filter peers based on relay sharding information
  let typedRecord = record.toTyped().valueOr:
    debug "peer filtering failed", reason = error
    return Opt.none(WakuDiscv5Predicate)

  let nodeShard = typedRecord.relaySharding().valueOr:
    debug "no relay sharding information, peer filtering disabled"
    return Opt.none(WakuDiscv5Predicate)

  debug "peer filtering updated"

  let predicate = proc(record: waku_enr.Record): bool =
    bootnodes.contains(record) or # Temp. Bootnode exception
    (
      record.getCapabilities().len > 0 and #RFC 31 requirement
      nodeShard.shardIds.anyIt(record.containsShard(nodeShard.clusterId, it))
    ) #RFC 64 guideline

  return Opt.some(predicate)

# nim-eth discv5 still takes a BearSSL DRBG, which libp2p `Rng` only hands
# out through the deprecated `bearSslDrbgRef`. Kept out of the generic `new`,
# which would be checked under its caller's warning settings.
{.push warning[Deprecated]: off.}
proc discv5Rng(rng: crypto.Rng): ref HmacDrbgContext =
  return rng.bearSslDrbgRef

{.pop.}

proc newDiscv5Protocol(
    rng: crypto.Rng, conf: WakuDiscoveryV5Config, record: Opt[waku_enr.Record]
): Result[protocol.Protocol, string] =
  ## `newProtocol` raises a Defect when it cannot sign `record` again.
  try:
    return ok(
      newProtocol(
        rng = discv5Rng(rng),
        config = conf.discv5Config.get(protocol.defaultDiscoveryConfig),
        bindPort = conf.port,
        bindIp = conf.address,
        privKey = conf.privateKey,
        bootstrapRecords = conf.bootstrapRecords,
        enrAutoUpdate = conf.autoupdateRecord,
        previousRecord = record,
        enrIp = Opt.none(IpAddress),
        enrTcpPort = Opt.none(Port),
        enrUdpPort = Opt.none(Port),
      )
    )
  except Exception as exc:
    return err("failed to create the discv5 protocol: " & exc.msg)

proc new*(
    T: type WakuDiscoveryV5,
    rng: crypto.Rng,
    conf: WakuDiscoveryV5Config,
    record: Opt[waku_enr.Record],
    peerManager: Opt[PeerManager] = Opt.none(PeerManager),
): Result[T, string] =
  let protocol = ?newDiscv5Protocol(rng, conf, record)

  let shardPredOp =
    if record.isSome():
      shardingPredicate(record.get(), conf.bootstrapRecords)
    else:
      Opt.none(WakuDiscv5Predicate)

  ok(
    WakuDiscoveryV5(
      conf: conf,
      protocol: protocol,
      listening: false,
      predicate: shardPredOp,
      peerManager: peerManager,
      brokerCtx: globalBrokerContext(),
    )
  )

proc updateENRShards(
    wd: WakuDiscoveryV5, newTopics: seq[PubsubTopic], add: bool
): Result[void, string] =
  ## Add or remove shards from the Discv5 ENR
  let newShardOp = topicsToRelayShards(newTopics).valueOr:
    return err("ENR update failed topicsToRelayShards: " & error)

  let newShard = newShardOp.valueOr:
    return ok()

  let typedRecord = wd.protocol.localNode.record.toTyped().valueOr:
    return err("ENR update failed toTyped: " & $error)

  let currentShardsOp = typedRecord.relaySharding()

  let resultShard =
    if add and currentShardsOp.isSome():
      let currentShard = currentShardsOp.get()

      if currentShard.clusterId != newShard.clusterId:
        return err("ENR update failed: clusterId id mismatch in add")

      RelayShards.init(
        currentShard.clusterId, currentShard.shardIds & newShard.shardIds
      ).valueOr:
        return err("ENR update failed RelayShards.init in add: " & error)
    elif not add and currentShardsOp.isSome():
      let currentShard = currentShardsOp.get()

      if currentShard.clusterId != newShard.clusterId:
        return err("ENR update failed: clusterId id mismatch in not add")

      let currentSet = toHashSet(currentShard.shardIds)
      let newSet = toHashSet(newShard.shardIds)

      let indices = toSeq(currentSet - newSet)

      if indices.len == 0:
        return err("ENR update failed: cannot remove all shards")

      RelayShards.init(currentShard.clusterId, indices).valueOr:
        return err("ENR update failed RelayShards.init in not add: " & error)
    elif add and currentShardsOp.isNone():
      newShard
    else:
      return ok()

  let (field, value) =
    if resultShard.shardIds.len >= ShardingIndicesListMaxLength:
      (ShardingBitVectorEnrField, resultShard.toBitVector())
    else:
      let list = resultShard.toIndicesList().valueOr:
        return err("ENR update failed toIndicesList: " & $error)

      (ShardingIndicesListEnrField, list)

  wd.protocol.updateRecord([(field, value)]).isOkOr:
    return err("ENR update failed updateRecord: " & $error)

  return ok()

proc logDiscv5FoundPeers(discoveredRecords: seq[waku_enr.Record]) =
  for record in discoveredRecords:
    let recordUri = record.toURI()
    let capabilities = record.getCapabilities()

    let typedRecord = record.toTyped().valueOr:
      debug "Could not parse to typed record", error = error, enr = recordUri
      continue

    let peerInfo = record.toRemotePeerInfo().valueOr:
      debug "Could not generate remote peer info", error = error, enr = recordUri
      continue

    let addrs = peerInfo.constructMultiaddrStr()

    let rs = typedRecord.relaySharding()
    let shardsStr =
      if rs.isSome():
        $rs.get()
      else:
        "no shards found"

    debug "Received discv5 node",
      addrs = addrs, enr = recordUri, capabilities = capabilities, shards = shardsStr

proc findRandomPeers*(
    wd: WakuDiscoveryV5, overridePred = Opt.none(WakuDiscv5Predicate)
): Future[seq[waku_enr.Record]] {.async.} =
  ## Find random peers to connect to using Discovery v5
  let discoveredNodes = await wd.protocol.queryRandom()

  var discoveredRecords = discoveredNodes.mapIt(it.record)

  when defined(debugDiscv5):
    logDiscv5FoundPeers(discoveredRecords)

  # Filter out nodes that do not match the predicate
  if overridePred.isSome():
    discoveredRecords = discoveredRecords.filter(overridePred.get())
  elif wd.predicate.isSome():
    discoveredRecords = discoveredRecords.filter(wd.predicate.get())

  for record in discoveredRecords:
    let typedRecord = record.toTyped().valueOr:
      logos_delivery_discv5_errors.inc(labelValues = ["ParseFailure"])
      continue

    if typedRecord.relaySharding().isNone():
      logos_delivery_discv5_errors.inc(labelValues = ["NoShardInfo"])

  return discoveredRecords

proc searchLoop(wd: WakuDiscoveryV5) {.async.} =
  ## Continuously add newly discovered nodes

  let peerManager = wd.peerManager.valueOr:
    return

  debug "Starting discovery v5 search"

  while wd.listening:
    trace "running discv5 discovery loop"
    let discoveredRecords = await wd.findRandomPeers()

    var discoveredPeers: seq[RemotePeerInfo]
    var wrongRecordsReasons: seq[tuple[record: string, errorDescription: string]]
      ## this is to store the reasons why certain records could not be converted to RemotePeerInfo

    for record in discoveredRecords:
      let peerInfo = record.toRemotePeerInfo().valueOr:
        ## in case of error, we keep track of it for debugging purposes
        wrongRecordsReasons.add(($record, $error))
        logos_delivery_discv5_errors.inc(labelValues = [recordConversionFailure])
        continue

      discoveredPeers.add(peerInfo)

    trace "discv5 discovered peers",
      num_discovered_peers = discoveredPeers.len,
      peers = toSeq(discoveredPeers.mapIt(shortLog(it.peerId)))

    trace "discv5 discarded wrong records",
      wrong_records =
        wrongRecordsReasons.mapIt("(" & it.record & "," & it.errorDescription & ")")

    for peer in discoveredPeers.mitems():
      peer.origin = PeerOrigin.Discv5
      # Peers added are filtered by the peer manager
      peerManager.addPeer(peer, PeerOrigin.Discv5)

    if discoveredPeers.len > 0:
      PeersDiscoveredEvent.emit(wd.brokerCtx, discoveredPeers)

    # Discovery `queryRandom` can have a synchronous fast path for example
    # when no peers are in the routing table. Don't run it in continuous loop.
    #
    # Also, give some time to dial the discovered nodes and update stats, etc.
    await sleepAsync(5.seconds)

proc updateShards*(
    wd: WakuDiscoveryV5, topics: seq[PubsubTopic], add: bool
): Result[void, string] =
  ## Add/remove the shards carried by `topics` in the ENR and refresh the
  ## sharding predicate accordingly.
  ?wd.updateENRShards(topics, add)
  wd.predicate =
    shardingPredicate(wd.protocol.localNode.record, wd.protocol.bootstrapRecords)
  debug "ENR shards updated",
    enrUri = wd.protocol.localNode.record.toUri(), add = add, topics = topics
  ok()

proc start*(wd: WakuDiscoveryV5): Future[Result[void, string]] {.async: (raises: []).} =
  if wd.listening:
    return err("already listening")

  info "Starting discovery v5 service"

  info "Start listening on udp port", address = $wd.conf.address, port = $wd.conf.port
  try:
    wd.protocol.open()
  except CatchableError:
    return err("failed to open udp port: " & getCurrentExceptionMsg())

  wd.listening = true

  trace "Start discv5 service"
  wd.protocol.start()

  asyncSpawn wd.searchLoop()

  ## Mirror the node's shard subscriptions into our ENR. Handler bodies must
  ## stay suspension-free: listeners are spawned per emit, so an await here
  ## could invert a subscribe/unsubscribe pair for the same shard.
  let subRes = ShardSubscribedEvent.listenIt(wd.brokerCtx):
    wd.updateShards(@[it.topic], add = true).isOkOr:
      debug "ENR shard addition failed", topic = it.topic, reason = error
  if subRes.isOk():
    wd.shardSubListener = Opt.some(subRes.get())
  else:
    debug "could not listen for shard subscriptions", reason = subRes.error

  let unsubRes = ShardUnsubscribedEvent.listenIt(wd.brokerCtx):
    wd.updateShards(@[it.topic], add = false).isOkOr:
      debug "ENR shard removal failed", topic = it.topic, reason = error
  if unsubRes.isOk():
    wd.shardUnsubListener = Opt.some(unsubRes.get())
  else:
    debug "could not listen for shard unsubscriptions", reason = unsubRes.error

  debug "Successfully started discovery v5 service"
  info "Discv5: discoverable ENR ",
    enrUri = wd.protocol.localNode.record.toUri(), enr = $(wd.protocol.localNode.record)

  ok()

proc stop*(wd: WakuDiscoveryV5): Future[void] {.async.} =
  if not wd.listening:
    return

  info "Stopping discovery v5 service"

  wd.listening = false

  wd.shardSubListener.ifValue(handle):
    await ShardSubscribedEvent.dropListener(wd.brokerCtx, handle)
  wd.shardSubListener = Opt.none(ShardSubscribedEventListener)

  wd.shardUnsubListener.ifValue(handle):
    await ShardUnsubscribedEvent.dropListener(wd.brokerCtx, handle)
  wd.shardUnsubListener = Opt.none(ShardUnsubscribedEventListener)

  trace "Stop listening on discv5 port"
  await wd.protocol.closeWait()

  debug "Successfully stopped discovery v5 service"

## Helper functions

proc parseBootstrapAddress(address: string): Result[enr.Record, cstring] =
  logScope:
    address = address

  if address[0] == '/':
    return err("MultiAddress bootstrap addresses are not supported")

  let lowerCaseAddress = toLowerAscii(address)
  if lowerCaseAddress.startsWith("enr:"):
    let enrRec = enr.Record.fromURI(address).valueOr:
      return err("Invalid ENR bootstrap record")

    return ok(enrRec)
  elif lowerCaseAddress.startsWith("enode:"):
    return err("ENode bootstrap addresses are not supported")
  else:
    return err("Ignoring unrecognized bootstrap address type")

proc addBootstrapNode*(bootstrapAddr: string, bootstrapEnrs: var seq[enr.Record]) =
  # Ignore empty lines or lines starting with #
  if bootstrapAddr.len == 0 or bootstrapAddr[0] == '#':
    return

  let enr = parseBootstrapAddress(bootstrapAddr).valueOr:
    debug "ignoring invalid bootstrap address", reason = error
    return

  bootstrapEnrs.add(enr)

proc setupDiscoveryV5*(
    myENR: enr.Record,
    nodePeerManager: PeerManager,
    conf: Discv5Conf,
    dynamicBootstrapNodes: seq[RemotePeerInfo],
    rng: crypto.Rng,
    key: crypto.PrivateKey,
    p2pListenAddress: IpAddress,
): Result[WakuDiscoveryV5, string] =
  ## Public only for testing. Callers should use `setupAndStartDiscv5`, which
  ## additionally handles `udpPort == 0` via auto-port retry.
  if conf.udpPort == Port(0):
    return err(
      "setupDiscoveryV5: udpPort must be non-zero; " &
        "use setupAndStartDiscv5 for port=0 auto-port retry"
    )

  let dynamicBootstrapEnrs =
    dynamicBootstrapNodes.filterIt(it.hasUdpPort()).mapIt(it.enr.get())

  var discv5BootstrapEnrs: seq[enr.Record]

  # parse enrURIs from the configuration and add the resulting ENRs to the discv5BootstrapEnrs seq
  for enrUri in conf.bootstrapNodes:
    addBootstrapNode(enrUri, discv5BootstrapEnrs)

  for enr in discv5BootstrapEnrs:
    let peerInfo = enr.toRemotePeerInfo().valueOr:
      debug "could not convert discv5 bootstrap node to peerInfo, not adding peer to Peer Store",
        enr = enr.toUri(), error = error
      continue
    nodePeerManager.addPeer(peerInfo, PeerOrigin.Discv5)
  discv5BootstrapEnrs.add(dynamicBootstrapEnrs)

  let discv5Config =
    DiscoveryConfig.init(conf.tableIpLimit, conf.bucketIpLimit, conf.bitsPerHop)

  let discv5UdpPort = conf.udpPort

  let discv5Conf = WakuDiscoveryV5Config(
    discv5Config: Opt.some(discv5Config),
    address: p2pListenAddress,
    port: discv5UdpPort,
    privateKey: eth_keys.PrivateKey(key.skkey),
    bootstrapRecords: discv5BootstrapEnrs,
    autoupdateRecord: conf.enrAutoUpdate,
  )

  return
    WakuDiscoveryV5.new(rng, discv5Conf, Opt.some(myENR), Opt.some(nodePeerManager))

proc setupAndStartDiscv5*(
    myENR: enr.Record,
    nodePeerManager: PeerManager,
    conf: Discv5Conf,
    dynamicBootstrapNodes: seq[RemotePeerInfo],
    rng: crypto.Rng,
    key: crypto.PrivateKey,
    p2pListenAddress: IpAddress,
): Future[Result[WakuDiscoveryV5, string]] {.async: (raises: []).} =
  ## Construct and start a `WakuDiscoveryV5` instance, handling auto-port
  ## retry when the caller asks for `udpPort == 0`.
  ## With an auto port, each attempt writes its port into a copy of `myENR`.
  ## With a fixed port, `myENR` already has the port that this node advertises.
  proc attempt(
      port: Port
  ): Future[Result[WakuDiscoveryV5, string]] {.async: (raises: []).} =
    var c = conf
    c.udpPort = port
    var record = myENR
    if conf.udpPort == Port(0):
      record.setUdpPortForDiscv5Start(key, port).isOkOr:
        return err("failed to write the discv5 port into the ENR: " & error)
    let wd = setupDiscoveryV5(
      record, nodePeerManager, c, dynamicBootstrapNodes, rng, key, p2pListenAddress
    ).valueOr:
      return err(error)
    let startRes = await wd.start()
    if startRes.isErr():
      return err("failed to start discovery, attempt: " & startRes.error)
    return ok(wd)

  let wd = (await tryWithAutoPort[WakuDiscoveryV5](conf.udpPort, attempt)).valueOr:
    return err("setupAndStartDiscv5: " & error)
  return ok(wd)

proc udpPort*(wd: WakuDiscoveryV5): Port =
  wd.conf.port

proc updateBootstrapRecords*(
    self: var WakuDiscoveryV5, newRecordsString: string
): Result[void, string] =
  ## newRecordsString - JSON array containing the bootnode ENRs i.e. `["enr:...", "enr:..."]`
  var newRecords = newSeq[waku_enr.Record]()

  var jsonNode: JsonNode
  try:
    jsonNode = parseJson(newRecordsString)
  except Exception:
    return err("exception parsing json enr records: " & getCurrentExceptionMsg())

  if jsonNode.kind != JArray:
    return err("updateBootstrapRecords should receive a json array containing ENRs")

  for enr in jsonNode:
    let enrWithoutQuotes = ($enr).replace("\"", "")
    if waku_enr.Record.fromURI(enrWithoutQuotes).isErr():
      return err("wrong enr given: " & enrWithoutQuotes)

  self.protocol.bootstrapRecords = newRecords
  self.protocol.seedTable()

  return ok()

proc updateBootstrapRecords*(
    self: var WakuDiscoveryV5, updatedRecords: seq[enr.Record]
): void =
  self.protocol.bootstrapRecords = updatedRecords

  # If we're updating the table with nodes that already existed, it will log an error when trying
  # to add a bootstrap node that was already there. That's ok.
  self.protocol.seedTable()
