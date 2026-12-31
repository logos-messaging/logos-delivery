## Waku Filter protocol for subscribing and filtering messages

{.push raises: [].}

import
  results,
  std/[sequtils, sets, tables],
  chronicles,
  chronos,
  libp2p/peerid,
  libp2p/protocols/protocol,
  libp2p/protocols/pubsub/timedcache
import
  ../node/peer_manager,
  ../waku_core,
  ../common/rate_limit/per_peer_limiter,
  ./[common, protocol_metrics, rpc_codec, rpc, subscriptions]

logScope:
  topics = "waku filter"

const MaxContentTopicsPerRequest* = 100

const MessagePushTimeout = 20.seconds

type WakuFilter* = ref object of LPProtocol
  subscriptions*: FilterSubscriptions
    # a mapping of peer ids to a sequence of filter criteria
  peerManager: PeerManager
  messageCache: TimedCache[string]
  peerRequestRateLimiter*: PerPeerRateLimiter
  subscriptionsManagerFut: Future[void]
  peerConnections: Table[PeerId, Connection]
  messagePushTimeout*: Duration = MessagePushTimeout

proc pingSubscriber(wf: WakuFilter, peerId: PeerID): FilterSubscribeResult =
  debug "Pinging subscriber", peerId = peerId

  if not wf.subscriptions.isSubscribed(peerId):
    debug "Pinging peer has no subscriptions", peerId = peerId
    return err(FilterSubscribeError.notFound())

  wf.subscriptions.refreshSubscription(peerId)

  ok()

proc setSubscriptionTimeout*(wf: WakuFilter, newTimeout: Duration) =
  wf.subscriptions.setSubscriptionTimeout(newTimeout)

proc subscribe(
    wf: WakuFilter,
    peerId: PeerID,
    pubsubTopic: Opt[PubsubTopic],
    contentTopics: seq[ContentTopic],
): Future[FilterSubscribeResult] {.async.} =
  if pubsubTopic.isNone() or pubsubTopic.get() == "" or contentTopics.len == 0:
    debug "PubsubTopic and contentTopics must be specified", peerId = peerId
    return err(
      FilterSubscribeError.badRequest("pubsubTopic and contentTopics must be specified")
    )

  if contentTopics.len > MaxContentTopicsPerRequest:
    debug "Exceeds maximum content topics", peerId = peerId
    return err(
      FilterSubscribeError.badRequest(
        "exceeds maximum content topics: " & $MaxContentTopicsPerRequest
      )
    )

  let filterCriteria = toHashSet(contentTopics.mapIt((pubsubTopic.get(), it)))

  debug "Subscribing peer to filter criteria",
    peerId = peerId, filterCriteria = filterCriteria

  (await wf.subscriptions.addSubscription(peerId, filterCriteria)).isOkOr:
    return err(FilterSubscribeError.serviceUnavailable(error))

  debug "Correct subscription", peerId = peerId

  ok()

proc unsubscribe(
    wf: WakuFilter,
    peerId: PeerID,
    pubsubTopic: Opt[PubsubTopic],
    contentTopics: seq[ContentTopic],
): FilterSubscribeResult =
  if pubsubTopic.isNone() or pubsubTopic.get() == "" or contentTopics.len == 0:
    debug "PubsubTopic and contentTopics must be specified", peerId = peerId
    return err(
      FilterSubscribeError.badRequest("pubsubTopic and contentTopics must be specified")
    )

  if contentTopics.len > MaxContentTopicsPerRequest:
    debug "Exceeds maximum content topics", peerId = peerId
    return err(
      FilterSubscribeError.badRequest(
        "exceeds maximum content topics: " & $MaxContentTopicsPerRequest
      )
    )

  let filterCriteria = toHashSet(contentTopics.mapIt((pubsubTopic.get(), it)))

  debug "Unsubscribing peer from filter criteria",
    peerId = peerId, filterCriteria = filterCriteria

  wf.subscriptions.removeSubscription(peerId, filterCriteria).isOkOr:
    debug "Failed to remove subscription", error = $error
    return err(FilterSubscribeError.notFound())

  ## Note: do not remove from peerRequestRateLimiter to prevent trick with subscribe/unsubscribe loop
  ## We remove only if peerManager removes the peer
  debug "Correct unsubscription", peerId = peerId

  ok()

proc unsubscribeAll(
    wf: WakuFilter, peerId: PeerID
): Future[FilterSubscribeResult] {.async.} =
  if not wf.subscriptions.isSubscribed(peerId):
    debug "Unsubscribing peer has no subscriptions", peerId = peerId
    return err(FilterSubscribeError.notFound())

  debug "Removing peer subscription", peerId = peerId
  await wf.subscriptions.removePeer(peerId)
  wf.subscriptions.cleanUp()

  ok()

proc handleSubscribeRequest*(
    wf: WakuFilter, peerId: PeerId, request: FilterSubscribeRequest
): Future[FilterSubscribeResponse] {.async.} =
  debug "Received filter subscribe request", peerId = peerId, request = request
  logos_delivery_filter_requests.inc(
    labelValues = [enumLabel(request.filterSubscribeType)]
  )

  var subscribeResult: FilterSubscribeResult

  let requestStartTime = Moment.now()

  block:
    ## Handle subscribe request
    case request.filterSubscribeType
    of FilterSubscribeType.SUBSCRIBER_PING:
      subscribeResult = wf.pingSubscriber(peerId)
    of FilterSubscribeType.SUBSCRIBE:
      subscribeResult =
        await wf.subscribe(peerId, request.pubsubTopic, request.contentTopics)
    of FilterSubscribeType.UNSUBSCRIBE:
      subscribeResult =
        wf.unsubscribe(peerId, request.pubsubTopic, request.contentTopics)
    of FilterSubscribeType.UNSUBSCRIBE_ALL:
      subscribeResult = await wf.unsubscribeAll(peerId)

  let
    requestDuration = Moment.now() - requestStartTime
    requestDurationSec = requestDuration.milliseconds.float / 1000
      # Duration in seconds with millisecond precision floating point
  logos_delivery_filter_request_duration_seconds.observe(
    requestDurationSec, labelValues = [enumLabel(request.filterSubscribeType)]
  )

  subscribeResult.isOkOr:
    debug "Subscription request error", peerId = shortLog(peerId), request = request
    return FilterSubscribeResponse(
      requestId: request.requestId,
      statusCode: error.kind.uint32,
      statusDesc: Opt.some($error),
    )
  return FilterSubscribeResponse.ok(request.requestId)

proc getPushStream(
    wf: WakuFilter, peerId: PeerId
): Future[Result[Connection, string]] {.async.} =
  ## Reuses the peer's push stream. With optimistic multistream select (nim-libp2p
  ## >= 2.5) a stream we only write to never gets its protocol set, so the
  ## muxer-level lookup cannot find it and each push would leak a new stream.
  let cached = wf.peerConnections.getOrDefault(peerId)
  if not cached.isNil() and not LPStream(cached).isClosed:
    if not LPStream(cached).isClosedRemotely:
      return ok(cached)
    # The peer ended its side, so no push uses this stream again.
    await cached.reset()

  let stream = (
    await wf.peerManager.getStreamByPeerIdAndProtocol(peerId, WakuFilterPushCodec)
  ).valueOr:
    return err("could not open push stream: " & error)
  wf.peerConnections[peerId] = stream
  return ok(stream)

proc pushToPeer(
    wf: WakuFilter, peerId: PeerId, buffer: seq[byte]
): Future[Result[void, string]] {.async.} =
  debug "Pushing message to subscribed peer", peerId = shortLog(peerId)

  let goWaku = wf.peerManager.isGoWaku(peerId)
  let stream =
    if goWaku:
      ## go-waku closes the stream after one push, and over QUIC that remote close
      ## is not observable, so reusing the stream would silently drop later pushes.
      (await wf.peerManager.dialPeer(peerId, WakuFilterPushCodec)).valueOr:
        error "Push to peer failed: could not open stream", peerId = shortLog(peerId)
        return err("pushToPeer failed: no stream to peer: " & $peerId)
    else:
      (await wf.getPushStream(peerId)).valueOr:
        error "Push to peer failed", peerId = shortLog(peerId), error
        return err("pushToPeer failed: " & $error)

  let writeRes = catch:
    await stream.writeLp(buffer)
  writeRes.isOkOr:
    if not goWaku:
      wf.peerConnections.del(peerId)
    await stream.reset()
    if error of CancelledError:
      raise (ref CancelledError)(error)
    error "Push to peer failed", peerId = shortLog(peerId), error = error.msg
    return err("pushToPeer failed: " & error.msg)

  if goWaku:
    # In the background, so that the push does not wait for the peer to end its side.
    asyncSpawn stream.closeWithEofOrReset(LastMessageEofTimeout)

  debug "Published successful", peerId = shortLog(peerId), stream
  logos_delivery_service_network_bytes.inc(
    amount = buffer.len().int64, labelValues = [WakuFilterPushCodec, "out"]
  )

  return ok()

proc pushToPeers(
    wf: WakuFilter, peers: seq[PeerId], messagePush: MessagePush
) {.async.} =
  let targetPeerIds = peers.mapIt(shortLog(it))
  let msgHash =
    messagePush.pubsubTopic.computeMessageHash(messagePush.wakuMessage).to0xHex()

  ## it's also refresh expire of msghash, that's why update cache every time, even if it has a value.
  if wf.messageCache.put(msgHash, Moment.now()):
    trace "Duplicate message found, not pushing to subscribed peers",
      pubsubTopic = messagePush.pubsubTopic,
      contentTopic = messagePush.wakuMessage.contentTopic,
      payload = shortLog(messagePush.wakuMessage.payload),
      target_peer_ids = targetPeerIds,
      msg_hash = msgHash
  else:
    trace "Pushing message to subscribed peers",
      pubsubTopic = messagePush.pubsubTopic,
      contentTopic = messagePush.wakuMessage.contentTopic,
      payload = shortLog(messagePush.wakuMessage.payload),
      target_peer_ids = targetPeerIds,
      msg_hash = msgHash

    let bufferToPublish = messagePush.encode()
    var pushFuts: seq[Future[Result[void, string]]]

    for peerId in peers:
      let pushFut = wf.pushToPeer(peerId, bufferToPublish)
      pushFuts.add(pushFut)

    await allFutures(pushFuts)

proc maintainSubscriptions*(wf: WakuFilter) {.async.} =
  debug "Maintaining subscriptions"

  ## Remove subscriptions for peers that have been removed from peer store
  var peersToRemove: seq[PeerId]
  for peerId in wf.subscriptions.peersSubscribed.keys:
    if not wf.peerManager.switch.peerStore.hasPeer(peerId, WakuFilterPushCodec):
      debug "Peer removed from peer store, removing subscription", peerId = peerId
      peersToRemove.add(peerId)

  if peersToRemove.len > 0:
    await wf.subscriptions.removePeers(peersToRemove)
    wf.peerRequestRateLimiter.unregister(peersToRemove)

  wf.subscriptions.cleanUp()

  ## Periodic report of number of subscriptions
  logos_delivery_filter_subscriptions.set(wf.subscriptions.peersSubscribed.len.float64)

proc handleMessage*(
    wf: WakuFilter, pubsubTopic: PubsubTopic, message: WakuMessage
) {.async.} =
  let msgHash = computeMessageHash(pubsubTopic, message).to0xHex()

  trace "Handling message",
    pubsubTopic = pubsubTopic, contentTopic = message.contentTopic, msg_hash = msgHash

  let handleMessageStartTime = Moment.now()

  block:
    ## Find subscribers and push message to them
    let subscribedPeers =
      wf.subscriptions.findSubscribedPeers(pubsubTopic, message.contentTopic)
    if subscribedPeers.len == 0:
      trace "No subscribed peers found",
        pubsubTopic = pubsubTopic,
        contentTopic = message.contentTopic,
        msg_hash = msgHash
      return

    let messagePush = MessagePush(pubsubTopic: pubsubTopic, wakuMessage: message)

    if not await wf.pushToPeers(subscribedPeers, messagePush).withTimeout(
      wf.messagePushTimeout
    ):
      debug "Timed out pushing message to peers",
        pubsubTopic = pubsubTopic,
        contentTopic = message.contentTopic,
        msg_hash = msgHash,
        numPeers = subscribedPeers.len,
        target_peer_ids = subscribedPeers.mapIt(shortLog(it))
      logos_delivery_filter_errors.inc(labelValues = [pushTimeoutFailure])
    else:
      ## Only successful pushes are observed, so one stalled subscriber
      ## does not fill the +Inf bucket. Timeouts are in the errors metric.
      let handleMessageDuration = Moment.now() - handleMessageStartTime
      logos_delivery_filter_handle_message_duration_seconds.observe(
        handleMessageDuration.milliseconds.float / 1000
      )
      trace "Pushed message successfully to all subscribers",
        pubsubTopic = pubsubTopic,
        contentTopic = message.contentTopic,
        msg_hash = msgHash,
        numPeers = subscribedPeers.len,
        target_peer_ids = subscribedPeers.mapIt(shortLog(it))

proc initProtocolHandler(wf: WakuFilter) =
  proc handler(
      conn: Connection, proto: ProtoCodec
  ) {.async: (raises: [CancelledError]).} =
    debug "Filter subscribe request handler triggered",
      peerId = shortLog(conn.peerId), conn

    var response: FilterSubscribeResponse

    defer:
      await conn.closeWithEOF()

    wf.peerRequestRateLimiter.checkUsageLimit(WakuFilterSubscribeCodec, conn):
      var buf: seq[byte]
      try:
        buf = await conn.readLp(int(DefaultMaxSubscribeSize))
      except LPStreamError:
        debug "Failed to read stream in readLp",
          remote_peer_id = conn.peerId, error = getCurrentExceptionMsg()
        return

      logos_delivery_service_network_bytes.inc(
        amount = buf.len().int64, labelValues = [WakuFilterSubscribeCodec, "in"]
      )

      let request = FilterSubscribeRequest.decode(buf).valueOr:
        debug "Failed to decode filter subscribe request",
          peer_id = conn.peerId, err = error
        logos_delivery_filter_errors.inc(labelValues = [decodeRpcFailure])
        return

      try:
        response = await wf.handleSubscribeRequest(conn.peerId, request)
      except CatchableError:
        error "handleSubscribeRequest failed",
          remote_peer_id = conn.peerId, err = getCurrentExceptionMsg()
        return

      debug "Sending filter subscribe response",
        peer_id = shortLog(conn.peerId), response = response
    do:
      debug "Filter request rejected due rate limit exceeded",
        peerId = shortLog(conn.peerId), limit = $wf.peerRequestRateLimiter.setting
      response = FilterSubscribeResponse(
        requestId: "N/A",
        statusCode: FilterSubscribeErrorKind.TOO_MANY_REQUESTS.uint32,
        statusDesc: Opt.some("filter request rejected due rate limit exceeded"),
      )

    try:
      await conn.writeLp(response.encode()) #TODO: toRPC() separation here
    except LPStreamError:
      debug "Failed to write stream in writeLp",
        remote_peer_id = conn.peerId, error = getCurrentExceptionMsg()
    return

  wf.handler = handler
  wf.codec = ProtoCodec(WakuFilterSubscribeCodec)

proc onPeerEventHandler(wf: WakuFilter, peerId: PeerId, event: PeerEvent) {.async.} =
  ## These events are dispatched nim-libp2p, triggerPeerEvents proc
  case event.kind
  of Left:
    ## Drop the previous known connection reference
    wf.peerConnections.del(peerId)
  else:
    discard

proc new*(
    T: type WakuFilter,
    peerManager: PeerManager,
    subscriptionTimeout: Duration = DefaultSubscriptionTimeToLiveSec,
    maxFilterPeers: uint32 = MaxFilterPeers,
    maxFilterCriteriaPerPeer: uint32 = MaxFilterCriteriaPerPeer,
    messageCacheTTL: Duration = MessageCacheTTL,
    rateLimitSetting: Opt[RateLimitSetting] = Opt.none(RateLimitSetting),
): T =
  let wf = WakuFilter(
    subscriptions: FilterSubscriptions.new(
      subscriptionTimeout, maxFilterPeers, maxFilterCriteriaPerPeer
    ),
    peerManager: peerManager,
    messageCache: init(TimedCache[string], messageCacheTTL),
    peerRequestRateLimiter: PerPeerRateLimiter(setting: rateLimitSetting),
  )

  proc peerEventHandler(
      peerId: PeerId, event: PeerEvent
  ): Future[void] {.gcsafe, async: (raises: [CancelledError]).} =
    try:
      await wf.onPeerEventHandler(peerId, event)
    except CatchableError:
      error "onPeerEventHandler failed",
        remote_peer_id = shortLog(peerId),
        event = event,
        error = getCurrentExceptionMsg()

  peerManager.addExtPeerEventHandler(peerEventHandler, PeerEventKind.Left)

  wf.initProtocolHandler()
  setServiceLimitMetric(WakuFilterSubscribeCodec, rateLimitSetting)
  return wf

proc periodicSubscriptionsMaintenance(wf: WakuFilter) {.async.} =
  const MaintainSubscriptionsInterval = 1.minutes
  debug "Starting to maintain subscriptions"
  while true:
    await wf.maintainSubscriptions()
    await sleepAsync(MaintainSubscriptionsInterval)

proc start*(wf: WakuFilter) {.async.} =
  info "Starting filter protocol"
  await procCall LPProtocol(wf).start()
  wf.subscriptionsManagerFut = wf.periodicSubscriptionsMaintenance()

proc stop*(wf: WakuFilter) {.async.} =
  info "Stopping filter protocol"
  await wf.subscriptionsManagerFut.cancelAndWait()
  await procCall LPProtocol(wf).stop()
