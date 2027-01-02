{.push raises: [].}

import
  std/[tables, net],
  chronos,
  chronicles,
  metrics,
  results,
  eth/common/keys,
  eth/p2p/discoveryv5/enr,
  libp2p/crypto/crypto,
  libp2p/protocols/ping,
  libp2p/protocols/pubsub/gossipsub,
  libp2p/protocols/pubsub/rpc/messages,
  libp2p/builders,
  libp2p/transports/tcptransport,
  libp2p/transports/wstransport

import
  ../waku_node,
  ../node_telemetry,
  ../../waku_peer_exchange,
  ../../waku_core,
  ../peer_manager,
  ../../common/rate_limit/setting

logScope:
  topics = "waku node peerexchange api"

## Waku peer-exchange

proc mountPeerExchange*(
    node: WakuNode,
    cluster: Opt[uint16] = Opt.none(uint16),
    rateLimit: RateLimitSetting = DefaultGlobalNonRelayRateLimit,
) {.async: (raises: []).} =
  info "mounting waku peer exchange"

  node.wakuPeerExchange =
    WakuPeerExchange.new(node.peerManager, cluster, Opt.some(rateLimit))

  if node.started:
    try:
      await node.wakuPeerExchange.start()
    except CatchableError:
      error "failed to start wakuPeerExchange", error = getCurrentExceptionMsg()

  try:
    node.switch.mount(node.wakuPeerExchange)
  except LPError:
    error "failed to mount wakuPeerExchange", error = getCurrentExceptionMsg()

proc mountPeerExchangeClient*(node: WakuNode) {.async: (raises: []).} =
  info "mounting waku peer exchange client"
  if node.wakuPeerExchangeClient.isNil():
    node.wakuPeerExchangeClient = WakuPeerExchangeClient.new(node.peerManager)

proc fetchPeerExchangePeers*(
    node: Wakunode, amount = DefaultPXNumPeersReq
): Future[Result[int, PeerExchangeResponseStatus]] {.async: (raises: [CancelledError]).} =
  if node.wakuPeerExchangeClient.isNil():
    debug "Could not get peers from px, waku peer-exchange-client is nil"
    return err(
      (
        status_code: PeerExchangeResponseStatusCode.SERVICE_UNAVAILABLE,
        status_desc: Opt.some("PeerExchangeClient is not mounted"),
      )
    )

  debug "Retrieving peer info via peer exchange protocol", amount
  let pxPeersRes = await node.wakuPeerExchangeClient.request(amount)
  if pxPeersRes.isOk():
    var validPeers = 0
    let peers = pxPeersRes.get().peerInfos
    for pi in peers:
      let record = enr.Record.fromBytes(pi.enr).valueOr:
        continue
      # A record without a dialable endpoint is legal, and nothing to dial.
      let peerInfo = record.toRemotePeerInfo().valueOr:
        debug "Skipping peer exchange record", error = error
        continue
      node.peerManager.addPeer(peerInfo, PeerExchange)
      validPeers += 1
    debug "Retrieved peer info via peer exchange protocol",
      validPeers = validPeers, totalPeers = peers.len
    return ok(validPeers)
  else:
    debug "Failed to retrieve peer info via peer exchange protocol",
      error = pxPeersRes.error
    return err(pxPeersRes.error)

proc peerExchangeLoop(node: WakuNode) {.async.} =
  while true:
    if not node.started:
      await sleepAsync(5.seconds)
      continue
    (await node.fetchPeerExchangePeers()).isOkOr:
      debug "Cannot fetch peers from peer exchange", cause = error
    await sleepAsync(1.minutes)

proc startPeerExchangeLoop*(node: WakuNode) =
  if node.wakuPeerExchangeClient.isNil():
    debug "startPeerExchangeLoop: Peer Exchange is not mounted"
    return
  if not node.wakuPeerExchangeClient.pxLoopHandle.isNil() and
      not node.wakuPeerExchangeClient.pxLoopHandle.finished():
    return
  debug "Starting peer exchange loop"
  node.wakuPeerExchangeClient.pxLoopHandle = node.peerExchangeLoop()

# TODO: Move to application module (e.g., logosdeliverynode.nim)
proc setPeerExchangePeer*(
    node: WakuNode, peer: RemotePeerInfo | MultiAddress | string
) =
  if node.wakuPeerExchange.isNil():
    debug "Could not set peer, waku peer-exchange is nil"
    return

  debug "Set peer-exchange peer", peer = peer

  let remotePeer = parsePeerInfo(peer).valueOr:
    debug "Could not parse peer info", error = error
    return

  node.peerManager.addPeer(remotePeer, PeerExchange)
  logos_delivery_px_peers.inc()
