import
  std/[sequtils, random, tables],
  results,
  chronicles,
  chronos,
  metrics,
  libp2p/protocols/protocol,
  libp2p/stream/connection,
  libp2p/crypto/crypto,
  eth/p2p/discoveryv5/enr,
  eth/p2p/discoveryv5/node as discv5_node,
  eth/p2p/discoveryv5/protocol as discv5_protocol
import
  ../common/nimchronos,
  ../node/peer_manager,
  ../waku_core,
  ../discovery/waku_discv5,
  ./rpc,
  ./rpc_codec,
  ../common/rate_limit/request_limiter,
  ./common

from ../waku_core/codecs import WakuPeerExchangeCodec
export WakuPeerExchangeCodec

declarePublicGauge logos_delivery_px_peers_received_unknown,
  "number of previously unknown ENRs received via peer exchange"
declarePublicCounter logos_delivery_px_errors,
  "number of peer exchange errors", ["type"]
declarePublicCounter logos_delivery_px_peers_sent,
  "number of ENRs sent to peer exchange requesters"

logScope:
  topics = "waku peer_exchange"

type
  PxRandomWalk* =
    proc(): Future[seq[enr.Record]] {.async: (raises: [CancelledError]), gcsafe.}
    ## One random walk over the discv5 DHT, separate from the walks that feed
    ## the node's own peer store.

  PxPing* =
    proc(record: enr.Record): Future[bool] {.async: (raises: [CancelledError]), gcsafe.}
    ## Whether the node behind `record` answers right now.

  PxCacheEntry = object
    record: enr.Record
    expiresAt: Moment
    answered: bool

  WakuPeerExchange* = ref object of LPProtocol
    peerManager*: PeerManager
    cluster*: Opt[uint16]
    requestRateLimiter*: RequestRateLimiter
    cacheTtl*: Duration
    enrCache: OrderedTable[PeerId, PxCacheEntry]
      ## Oldest entry first. Fed only by discv5 random walks, never by the
      ## node's peer store, so a response reveals nothing about our own peers
      ## (RFC 34, requester-side neighbourhood surveillance).
    refreshLoopHandle: Future[void].Raising([CancelledError])
    ping: PxPing
      ## Set, only entries that answered their last ping are served: a discv5
      ## walk also returns records of nodes that left long ago.

proc respond(
    wpx: WakuPeerExchange, enrs: seq[enr.Record], conn: Connection
): Future[WakuPeerExchangeResult[void]] {.async: (raises: [CancelledError]), gcsafe.} =
  let rpc = PeerExchangeRpc.makeResponse(enrs.mapIt(PeerExchangePeerInfo(enr: it.raw)))

  try:
    await conn.writeLP(rpc.encode())
  except LPStreamError as exc:
    # Remote closed the stream before we responded - expected during peer churn.
    debug "peer exchange response not delivered: stream closed",
      peerId = conn.peerId, error = exc.msg
    logos_delivery_px_errors.inc(labelValues = [streamClosedFailure])
    return err(
      (
        status_code: PeerExchangeResponseStatusCode.DIAL_FAILURE,
        status_desc: Opt.some("stream closed before response: " & exc.msg),
      )
    )

  return ok()

proc respondError(
    wpx: WakuPeerExchange,
    status_code: PeerExchangeResponseStatusCode,
    status_desc: Opt[string],
    conn: Connection,
): Future[WakuPeerExchangeResult[void]] {.async: (raises: [CancelledError]), gcsafe.} =
  let rpc = PeerExchangeRpc.makeErrorResponse(status_code, status_desc)

  try:
    await conn.writeLP(rpc.encode())
  except LPStreamError as exc:
    # Remote closed the stream before we responded - expected during peer churn.
    debug "peer exchange error response not delivered: stream closed",
      peerId = conn.peerId, error = exc.msg
    logos_delivery_px_errors.inc(labelValues = [streamClosedFailure])
    return err(
      (
        status_code: PeerExchangeResponseStatusCode.SERVICE_UNAVAILABLE,
        status_desc: Opt.some("stream closed before response: " & exc.msg),
      )
    )

  return ok()

proc poolFilter*(
    cluster: Opt[uint16], origin: PeerOrigin, enr: enr.Record
): Result[void, string] =
  if origin != Discv5:
    trace "peer not from discv5", origin = $origin
    return err("peer not from discv5: " & $origin)
  if cluster.isSome() and enr.isClusterMismatched(cluster.get()):
    trace "peer has mismatching cluster"
    return err("peer has mismatching cluster")
  ## A record with no dialable endpoint is nothing to hand on.
  if enr.toRemotePeerInfo().isErr():
    trace "peer has no dialable endpoint"
    return err("peer has no dialable endpoint")
  return ok()

proc poolFilter*(cluster: Opt[uint16], peer: RemotePeerInfo): Result[void, string] =
  if peer.enr.isNone():
    debug "Peer has no ENR", peer = $peer
    return err("peer has no ENR: " & $peer)
  return poolFilter(cluster, peer.origin, peer.enr.get())

proc pruneCache(wpx: WakuPeerExchange, now: Moment) =
  var expired: seq[PeerId]
  for peerId, entry in wpx.enrCache:
    if entry.expiresAt <= now:
      expired.add(peerId)
  for peerId in expired:
    wpx.enrCache.del(peerId)

proc addToCache*(wpx: WakuPeerExchange, records: openArray[enr.Record]) =
  let now = Moment.now()
  wpx.pruneCache(now)
  for record in records:
    poolFilter(wpx.cluster, Discv5, record).isOkOr:
      continue
    let peerInfo = record.toRemotePeerInfo().valueOr:
      continue
    # Re-insert so a rediscovered peer moves to the young end.
    wpx.enrCache.del(peerInfo.peerId)
    wpx.enrCache[peerInfo.peerId] =
      PxCacheEntry(record: record, expiresAt: now + wpx.cacheTtl)
  while wpx.enrCache.len > MaxPeersCacheSize:
    var oldest: PeerId
    for peerId in wpx.enrCache.keys:
      oldest = peerId
      break
    wpx.enrCache.del(oldest)

proc cacheLen*(wpx: WakuPeerExchange): int =
  wpx.pruneCache(Moment.now())
  return wpx.enrCache.len

proc getEnrsFromCache*(
    wpx: WakuPeerExchange, numPeers: uint64
): seq[enr.Record] {.gcsafe.} =
  wpx.pruneCache(Moment.now())
  var enrs: seq[enr.Record]
  for entry in wpx.enrCache.values:
    if wpx.ping.isNil() or entry.answered:
      enrs.add(entry.record)
  shuffle(enrs)
  enrs.setLen(int(min(uint64(enrs.len), numPeers)))
  return enrs

proc pingCache(wpx: WakuPeerExchange) {.async: (raises: [CancelledError]).} =
  ## Keeps the entries that answer and drops the others.
  let peerIds = toSeq(wpx.enrCache.keys)
  let pings = peerIds.mapIt(wpx.ping(wpx.enrCache.getOrDefault(it).record))
  await allFutures(pings)
  var dropped = 0
  for i, peerId in peerIds:
    if peerId notin wpx.enrCache:
      continue
    if pings[i].completed() and pings[i].value():
      var entry = wpx.enrCache.getOrDefault(peerId)
      entry.answered = true
      wpx.enrCache[peerId] = entry
    else:
      wpx.enrCache.del(peerId)
      inc dropped
  if dropped > 0:
    debug "dropped unreachable peer exchange cache entries",
      dropped = dropped, kept = wpx.enrCache.len

proc cacheRefreshLoop(
    wpx: WakuPeerExchange, walk: PxRandomWalk
) {.async: (raises: [CancelledError]).} =
  while true:
    wpx.addToCache(await walk())
    if not wpx.ping.isNil():
      await wpx.pingCache()
    await sleepAsync(CacheRefreshInterval)

proc stopCacheRefresh*(wpx: WakuPeerExchange) {.async: (raises: []).} =
  if not wpx.refreshLoopHandle.isNil():
    await wpx.refreshLoopHandle.cancelAndWait()
    wpx.refreshLoopHandle = nil

proc startCacheRefresh*(wpx: WakuPeerExchange, walk: PxRandomWalk, ping: PxPing = nil) =
  if not wpx.refreshLoopHandle.isNil():
    wpx.refreshLoopHandle.cancelSoon()
  wpx.ping = ping
  wpx.refreshLoopHandle = wpx.cacheRefreshLoop(walk)

proc randomWalk*(wd: WakuDiscoveryV5): PxRandomWalk =
  return proc(): Future[seq[enr.Record]] {.async: (raises: [CancelledError]).} =
    if wd.isNil() or not wd.listening:
      return @[]
    try:
      return await wd.findRandomPeers()
    except CancelledError as exc:
      raise exc
    except CatchableError as exc:
      logos_delivery_px_errors.inc(labelValues = [retrievePeersDiscv5Error])
      debug "peer exchange cache refresh walk failed", error = exc.msg
      return @[]

proc discv5Ping*(wd: WakuDiscoveryV5): PxPing =
  return proc(record: enr.Record): Future[bool] {.async: (raises: [CancelledError]).} =
    if wd.isNil() or not wd.listening:
      return false
    let node = discv5_node.Node.fromRecord(record)
    # discv5 asserts on a node with no UDP endpoint to send to.
    if node.address.isNone():
      return false
    let pong = await discv5_protocol.ping(wd.protocol, node)
    return pong.isOk()

const MaxRejectedRequestSize = 1024
  ## Limit of a request that the rate limit rejects, far above the size of a valid one.

proc serveRequest(
    wpx: WakuPeerExchange, conn: Connection
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## Reads and serves one PeerExchange request.
  ## Returns true if a response was written to `conn`.
  let buffer =
    try:
      await conn.readLp(DefaultMaxRpcSize.int)
    except LPStreamError as exc:
      # Remote disconnected before sending a full request, so skip responding.
      debug "peer exchange request not received: stream closed",
        peerId = conn.peerId, error = exc.msg
      logos_delivery_px_errors.inc(labelValues = [streamClosedFailure])
      return false

  let decBuf = PeerExchangeRpc.decode(buffer).valueOr:
    logos_delivery_px_errors.inc(labelValues = [decodeRpcFailure])
    debug "Failed to decode PeerExchange request", error = $error
    return (
      await wpx.respondError(
        PeerExchangeResponseStatusCode.BAD_REQUEST, Opt.some($error), conn
      )
    ).isOk()

  let request = decBuf.request.valueOr:
    logos_delivery_px_errors.inc(labelValues = [decodeRpcFailure])
    return (
      await wpx.respondError(
        PeerExchangeResponseStatusCode.BAD_REQUEST, Opt.some("missing request"), conn
      )
    ).isOk()

  let enrs = wpx.getEnrsFromCache(request.numPeers)

  debug "Peer exchange request received"
  trace "px enrs to respond", enrs = $enrs
  (await wpx.respond(enrs, conn)).isOkOr:
    return false
  logos_delivery_px_peers_sent.inc(enrs.len().int64())
  return true

proc rejectRequest(
    wpx: WakuPeerExchange, conn: Connection
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## Drains a rate-limited request and sends TOO_MANY_REQUESTS.
  ## Returns true if the rejection was written to `conn`.
  # With an unread request, the teardown resets the stream.
  # Over mplex, that reset discards the response before the peer reads it.
  try:
    discard await conn.readLp(MaxRejectedRequestSize)
  except LPStreamError as exc:
    debug "Rejected peer exchange request not received",
      peerId = shortLog(conn.peerId), error = exc.msg
    return false

  return (
    await wpx.respondError(
      PeerExchangeResponseStatusCode.TOO_MANY_REQUESTS, Opt.none(string), conn
    )
  ).isOk()

proc initProtocolHandler(wpx: WakuPeerExchange) =
  proc handler(
      conn: Connection, proto: ProtoCodec
  ) {.async: (raises: [CancelledError]).} =
    var responded = false
    defer:
      if responded:
        await conn.closeWithEofOrReset(LastMessageEofTimeout)
      else:
        await conn.reset()

    wpx.requestRateLimiter.checkUsageLimit(WakuPeerExchangeCodec, conn):
      responded = await wpx.serveRequest(conn)
      # Skip the duration metric appended by `checkUsageLimit` when no reply was sent.
      if not responded:
        return
    do:
      responded = await wpx.rejectRequest(conn)

  wpx.handler = handler
  wpx.codec = ProtoCodec(WakuPeerExchangeCodec)

proc new*(
    T: type WakuPeerExchange,
    peerManager: PeerManager,
    cluster: Opt[uint16] = Opt.none(uint16),
    rateLimitSetting: Opt[RateLimitSetting] = Opt.none(RateLimitSetting),
): T =
  let wpx = WakuPeerExchange(
    peerManager: peerManager,
    cluster: cluster,
    requestRateLimiter: newRequestRateLimiter(rateLimitSetting),
    cacheTtl: CacheEntryTtl,
  )
  wpx.initProtocolHandler()
  setServiceLimitMetric(WakuPeerExchangeCodec, rateLimitSetting)
  return wpx
