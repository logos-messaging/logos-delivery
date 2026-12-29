{.used.}

import
  std/[algorithm, importutils, sequtils, sets, tables],
  results,
  chronos,
  testutils/unittests,
  libp2p/[peerstore, switch],
  libp2p/protocols/[ping, protocol, rendezvous/protobuf]
import
  logos_delivery/waku/[waku, waku_core, waku_node, waku_archive, waku_peer_exchange],
  logos_delivery/waku/
    [waku_filter_v2/subscriptions, waku_peer_exchange/rpc_codec, waku_store/common],
  logos_delivery/waku/waku_rendezvous/[client, common, protocol],
  logos_delivery/waku/[factory/waku_state_info, node/peer_manager, waku_store_sync],
  logos_delivery/waku/api/ping as api_ping,
  ../testlib/[futures, quic_streams, testasync, wakucore, wakunode],
  ../waku_archive/archive_utils,
  ../waku_store_sync/sync_utils

const
  Requests = 5
  NoStreams: seq[string] = @[]

proc newApi(node: WakuNode): Waku =
  ## The ping uses only `node`, but the other fields have no default value.
  let conf = defaultTestKernelConf()
  return Waku(node: node, conf: conf, stateInfo: WakuStateInfo.init(node, conf))

proc newNodes(): (WakuNode, WakuNode, QuicStreamLog) =
  let nodes = [1, 2].mapIt(newTestWakuNode(generateSecp256k1Key()))
  return (nodes[0], nodes[1], QuicStreamLog())

proc advertiseTo(node: WakuNode, peer: PeerId): Future[Result[void, string]] =
  node.wakuRendezvous.advertise(computeMixNamespace(DefaultClusterId), @[peer])

proc syncWith(node: WakuNode, peer: RemotePeerInfo): Future[Result[void, string]] =
  node.wakuStoreReconciliation.storeSynchronization(Opt.some(peer))

func fullAddress(peer: RemotePeerInfo): string =
  $peer.addrs[0] & "/p2p/" & $peer.peerId

proc newLookupClient(node: WakuNode): WakuRendezVousClient =
  ## Its periodic lookups do not start, so only the test opens its streams.
  let client = WakuRendezVousClient.new(node.switch, node.peerManager, DefaultClusterId)
  return client.expect("rendezvous client")

proc connect(client, server: WakuNode): Future[RemotePeerInfo] {.async.} =
  ## Stops the timed registrations, so only the test opens rendezvous streams.
  privateAccess(WakuRendezVous)
  let serverInfo = await client.connectOverQuic(server)
  for node in [client, server]:
    if not node.wakuRendezvous.isNil():
      await node.wakuRendezvous.periodicRegistrationFut.cancelAndWait()
  return serverInfo

proc mountServices(client, server: WakuNode) {.async.} =
  for node in [client, server]:
    await node.mountLibp2pPing()
    await node.mountRendezvous(DefaultClusterId)
  server.mountArchive(newSqliteArchiveDriver()).expect("mounted archive")
  await server.mountStore()
  client.mountStoreClient()

proc mountSync(node: WakuNode, messages: seq[WakuMessage] = @[]) {.async.} =
  let driver = newSqliteArchiveDriver()
  for message in messages:
    let hash = computeMessageHash(DefaultPubsubTopic, message)
    doAssert (await driver.put(hash, DefaultPubsubTopic, message)).expect("archived")
  node.mountArchive(driver).expect("mounted archive")
  let mounted = await node.mountStoreSync(
    DefaultClusterId,
    @[DefaultShardId],
    storeSyncRange = 3600,
    storeSyncInterval = 3600,
    storeSyncRelayJitter = 0,
    maxMessageSize = 1024 * 1024,
  )
  mounted.expect("mounted store sync")

proc openStream(
    node: WakuNode, peer: PeerId, codec: string
): Future[Connection] {.async.} =
  return (await node.peerManager.dialPeer(peer, codec)).expect("stream")

procSuite "QUIC streams of a node":
  asyncTest "healthy and rate limited requests release their QUIC streams":
    let (client, server, log) = newNodes()
    await client.mountServices(server)
    await server.mountPeerExchange(rateLimit = (Requests, 10.minutes))
    await client.mountPeerExchangeClient()
    let serverInfo = await client.connect(server)
    defer:
      await allFutures(client.stop(), server.stop())
    server.wakuRendezvous.endAfterPeer()
    log.watch(
      client.switch, server.libp2pPing, server.wakuRendezvous, server.wakuStore,
      server.wakuPeerExchange,
    )

    for _ in 1 .. Requests:
      let
        pings = await client.parallelPings(@[serverInfo.peerId])
        rtt = await client.newApi().pingPeer(serverInfo.fullAddress(), 5000)
        advertised = await client.advertiseTo(serverInfo.peerId)
        looked = await client.newLookupClient().requestAll()
        queried = await client.query(StoreQueryRequest(), serverInfo)
        exchanged = await client.wakuPeerExchangeClient.request(1, serverInfo)
      check:
        pings == 1
        rtt.isOk()
        advertised.isOk()
        looked.isOk()
        queried.isOk()
        exchanged.isOk()
    let rejected = await client.wakuPeerExchangeClient.request(1, serverInfo)
    check rejected.isErr()
    if rejected.isErr():
      check rejected.error.status_code ==
        PeerExchangeResponseStatusCode.TOO_MANY_REQUESTS

    let clientId = client.switch.peerId
    checkUntilTimeout:
      log.dialed.unreleased() == NoStreams
      log.accepted.unreleased() == NoStreams
    check:
      # The client also keeps its own record, to answer the peers that ask it.
      clientId in client.wakuRendezvous.registeredCount
      clientId in server.wakuRendezvous.registeredCount
      log.dialed.len == 6 * Requests + 1
      log.accepted.len == 6 * Requests + 1
      log.dialed.resetLocally() == NoStreams
      log.accepted.resetLocally() == NoStreams

  asyncTest "requests release streams when peer keeps side open":
    let
      (client, server, log) = newNodes()
      release = newAsyncEvent()
    await client.mountServices(server)
    let serverInfo = await client.connect(server)
    defer:
      release.fire()
      await allFutures(client.stop(), server.stop())
    let protocols =
      [LPProtocol(server.libp2pPing), server.wakuRendezvous, server.wakuStore]
    for proto in protocols:
      proto.holdOpen(release)
    log.watch(client.switch, protocols)

    let
      pinging = client.parallelPings(@[serverInfo.peerId])
      apiPinging = client.newApi().pingPeer(serverInfo.fullAddress(), 5000)
      advertising = client.advertiseTo(serverInfo.peerId)
      lookup = client.newLookupClient().requestAll()
      querying = client.query(StoreQueryRequest(), serverInfo)
      requests = [FutureBase(pinging), apiPinging, advertising, lookup, querying]
      finished = await allFutures(requests).withTimeout(FUTURE_TIMEOUT_LONG)
      completed = requests.allIt(it.completed())
    check:
      finished
      completed
    if completed:
      check:
        pinging.value() == 1
        apiPinging.value().isOk()
        advertising.value().isOk()
        # `advertise` only logs the failure of a registration.
        client.switch.peerId in server.wakuRendezvous.registeredCount
        lookup.value().isOk()
        querying.value().isOk()
    checkUntilTimeout:
      log.dialed.unreleased() == NoStreams
    check log.dialed.resetLocally().sorted() ==
      @[
        $PingCodec, $PingCodec, WakuRendezVousCodec, WakuRendezVousCodec, WakuStoreCodec
      ].sorted()

  asyncTest "silent timed out and cancelled requests release their streams":
    let
      (client, peer, log) = newNodes()
      release = newAsyncEvent()
      codecs =
        [$PingCodec, WakuRendezVousCodec, WakuStoreCodec, WakuReconciliationCodec]
      silent = codecs.mapIt(newSilentProtocol(it, release))
    await client.mountLibp2pPing()
    await client.mountRendezvous(DefaultClusterId)
    await client.mountSync()
    client.mountStoreClient()
    for proto in silent:
      peer.switch.mount(proto)
    let peerInfo = await client.connect(peer)
    defer:
      release.fire()
      await allFutures(client.stop(), peer.stop())
    log.watch(client.switch, silent)

    let
      cancelledAdvertise = client.advertiseTo(peerInfo.peerId)
      querying = client.query(StoreQueryRequest(), peerInfo)
      syncing = client.syncWith(peerInfo)
    checkUntilTimeout:
      log.accepted.len == 3
    await allFutures(
      cancelledAdvertise.cancelAndWait(),
      querying.cancelAndWait(),
      syncing.cancelAndWait(),
    )

    let
      pinging = client.parallelPings(@[peerInfo.peerId])
      apiPinging = client.newApi().pingPeer(peerInfo.fullAddress(), 2000)
      advertising = client.advertiseTo(peerInfo.peerId)
      lookup = client.newLookupClient().requestAll()
      requests = [FutureBase(pinging), apiPinging, advertising, lookup]
      finished = await allFutures(requests).withTimeout(FUTURE_TIMEOUT_LONG)
      completed = requests.allIt(it.completed())
    check:
      finished
      completed
      cancelledAdvertise.cancelled()
      querying.cancelled()
      syncing.cancelled()
    if completed:
      check:
        pinging.value() == 0
        apiPinging.value().errorOr("") == "ping timed out"
        advertising.value().isOk()
        lookup.value().isErr()
        log.dialed.len == 7
    checkUntilTimeout:
      log.dialed.unreleased() == NoStreams

  asyncTest "wrong rendezvous responses and registrar teardown release streams":
    let
      registered = RegisterResponse(status: ResponseStatus.Ok)
      wrongType = Message(
        msgType: MessageType.RegisterResponse, registerResponse: Opt.some(registered)
      )
      discover = Message(msgType: MessageType.Discover, discover: Opt.some(Discover()))
      unregister = Message(
        msgType: MessageType.Unregister,
        unregister: Opt.some(Unregister(ns: computeMixNamespace(DefaultClusterId))),
      )
      (client, registrar, log) = newNodes()
      served = QuicStreamLog()
    for node in [client, registrar]:
      await node.mountRendezvous(DefaultClusterId)
    await registrar.mountPeerExchange()
    let registrarId = (await client.connect(registrar)).peerId
    defer:
      await allFutures(client.stop(), registrar.stop())

    # The peer ends its side, so a wait for the EOF would end without a reset.
    let serve = registrar.wakuRendezvous.handler
    registrar.wakuRendezvous.handler =
      newScriptedProtocol(WakuRendezVousCodec, @[@[0xFF'u8], encode(wrongType)]).handler
    log.watch(client.switch, registrar.wakuRendezvous)
    # `advertise` only logs the failure of a registration.
    let
      advertised = await client.advertiseTo(registrarId)
      looked = await client.newLookupClient().requestAll()
    check:
      advertised.isOk()
      looked.isErr()
      log.dialed.resetLocally().len == 2
    checkUntilTimeout:
      log.dialed.unreleased() == NoStreams

    registrar.wakuRendezvous.handler = serve
    served.watch(client.switch, registrar.wakuRendezvous, registrar.wakuPeerExchange)
    # The registrar answers only the first request of a stream.
    for requests in [
      @[discover, discover],
      @[Message(msgType: MessageType.DiscoverResponse)],
      @[unregister],
    ]:
      let stream = await client.openStream(registrarId, WakuRendezVousCodec)
      for request in requests:
        await stream.writeLp(encode(request))
    # PeerExchange also answers once; trailing bytes must reset instead of leaking.
    let pxStream = await client.openStream(registrarId, WakuPeerExchangeCodec)
    let pxReq = PeerExchangeRpc.makeRequest(1).encode()
    await pxStream.writeLp(pxReq)
    await pxStream.writeLp(pxReq)
    checkUntilTimeoutCustom(CloseWithEofTimeout + 4.seconds, 100.milliseconds):
      served.accepted.len == 4
      served.accepted.unreleased() == NoStreams

  asyncTest "store sync and transfer release streams on finish failure cancel and refusal":
    let
      (client, server, log) = newNodes()
      (served, refused) = (QuicStreamLog(), QuicStreamLog())
      release = newAsyncEvent()
      start = now() - 1.minutes.nanos
      messages = (1 .. 120).mapIt(fakeWakuMessage(@[byte(it)], ts = start + it))
    # Over 100 messages make the server answer with the parts of the sync range.
    # The empty client then sends the last payload.
    await client.mountSync()
    await server.mountSync(messages)
    let
      serverInfo = await client.connect(server)
      serverId = serverInfo.peerId
    defer:
      release.fire()
      await allFutures(client.stop(), server.stop())
    log.watch(client.switch, server.wakuStoreReconciliation)
    served.watch(server.switch, client.wakuStoreReconciliation)

    let synced = await client.syncWith(serverInfo)
    check synced.isOk()
    checkUntilTimeout:
      log.dialed.len == 1
      log.dialed.unreleased() == NoStreams
    check log.dialed.resetLocally() == NoStreams

    # The peer answers with an empty message, which is not a payload.
    let emptyAnswer = newScriptedProtocol(WakuReconciliationCodec, @[newSeq[byte]()])
    emptyAnswer.holdOpen(release)
    server.wakuStoreReconciliation.handler = emptyAnswer.handler
    log.watch(client.switch, server.wakuStoreReconciliation)
    let
      failed = await client.syncWith(serverInfo)
      clientId = client.switch.peerId
      stream = await server.openStream(clientId, WakuReconciliationCodec)
    check failed.isErr()
    await stream.writeLp(newSeq[byte]())
    checkUntilTimeout:
      log.dialed.len == 2
      log.dialed.unreleased() == NoStreams
      served.accepted.len == 1
      served.accepted.unreleased() == NoStreams

    server.wakuStoreTransfer.handler =
      newSilentProtocol(WakuTransferCodec, release).handler
    log.watch(client.switch, server.wakuStoreTransfer)
    let
      transfer = await client.openStream(serverId, WakuTransferCodec)
      receiving =
        client.wakuStoreTransfer.handler(transfer, ProtoCodec(WakuTransferCodec))
    checkUntilTimeout:
      log.dialed.len == 3
    let ended = await receiving.cancelAndWait().withTimeout(FUTURE_TIMEOUT_MEDIUM)
    check:
      ended
      receiving.cancelled()
    checkUntilTimeout:
      log.dialed.unreleased() == NoStreams

    privateAccess(SyncTransfer)
    server.wakuStoreTransfer.handler = newRefusingProtocol(WakuTransferCodec).handler
    refused.watch(client.switch, server.wakuStoreTransfer)
    let pushed = (1 .. 2).mapIt(fakeWakuMessage(@[byte(it)], ts = now() + it))
    for message in pushed:
      let archived = await client.wakuArchive.handleMessage(DefaultPubsubTopic, message)
      check archived.isOk()
    let pushes = client.wakuStoreTransfer.remoteNeedsRx
    await pushes.put((serverId, pushed[0].syncId()))
    checkUntilTimeout:
      refused.dialed.len == 1
      refused.dialed.allIt(it.resetByPeer())
    # The second push fails, as it uses the same stream.
    await pushes.put((serverId, pushed[1].syncId()))
    checkUntilTimeout:
      refused.dialed.unreleased() == NoStreams

  asyncTest "filter pushes release streams on go-waku and refusal":
    let
      (node, subscriber, log) = newNodes()
      refused = QuicStreamLog()
    await node.mountFilter()
    await subscriber.mountFilterClient()
    let subscriberId = (await node.connect(subscriber)).peerId
    defer:
      await allFutures(node.stop(), subscriber.stop())
    log.watch(node.switch, subscriber.wakuFilterClient)
    # A node pushes each message to a go-waku subscriber on a new stream.
    node.switch.peerStore[AgentBook][subscriberId] = "go-waku"
    let subscribed = await node.wakuFilter.subscriptions.addSubscription(
      subscriberId, toHashSet([(DefaultPubsubTopic, DefaultContentTopic)])
    )
    check subscribed.isOk()
    for i in 1 .. Requests:
      await node.filterHandleMessage(DefaultPubsubTopic, fakeWakuMessage($i))
    checkUntilTimeout:
      log.dialed.len == Requests
      log.dialed.unreleased() == NoStreams
    check log.dialed.resetLocally() == NoStreams

    discard node.switch.peerStore[AgentBook].del(subscriberId)
    subscriber.wakuFilterClient.handler =
      newRefusingProtocol(WakuFilterPushCodec).handler
    refused.watch(node.switch, subscriber.wakuFilterClient)
    await node.filterHandleMessage(DefaultPubsubTopic, fakeWakuMessage("first"))
    checkUntilTimeout:
      refused.dialed.len == 1
      refused.dialed.allIt(it.resetByPeer())
    # The second push fails, as it uses the same stream.
    await node.filterHandleMessage(DefaultPubsubTopic, fakeWakuMessage("second"))
    checkUntilTimeout:
      refused.dialed.unreleased() == NoStreams
