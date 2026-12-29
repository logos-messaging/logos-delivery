{.push raises: [].}

import
  chronos,
  chronicles,
  metrics,
  results,
  libp2p/protocols/ping,
  libp2p/builders,
  libp2p/transports/tcptransport

import ../waku_node, ../peer_manager

logScope:
  topics = "waku node ping api"

proc mountLibp2pPing*(node: WakuNode) {.async: (raises: []).} =
  info "mounting libp2p ping protocol"

  try:
    node.libp2pPing = Ping.new(rng = node.rng)
  except Exception as e:
    error "failed to create ping", error = getCurrentExceptionMsg()

  if node.started:
    # Node has started already. Let's start ping too.
    try:
      await node.libp2pPing.start()
    except CatchableError:
      error "failed to start libp2pPing", error = getCurrentExceptionMsg()

  try:
    node.switch.mount(node.libp2pPing)
  except LPError:
    error "failed to mount libp2pPing", error = getCurrentExceptionMsg()

proc pingStream*(node: WakuNode, stream: Connection): Future[Duration] {.async.} =
  ## Pings the peer of a dialed `stream`, ends the stream, and returns the RTT.
  var answered = false
  defer:
    if not answered:
      await stream.reset()

  let rtt = await node.libp2pPing.ping(stream)
  answered = true
  # In the background, so that the result does not wait for the peer to end its side.
  asyncSpawn stream.closeWithEofOrReset()
  return rtt

proc pingPeer(node: WakuNode, peerId: PeerId): Future[Result[void, string]] {.async.} =
  ## Ping a single peer and return the result

  try:
    # Establish a stream
    let stream = (await node.peerManager.dialPeer(peerId, $PingCodec)).valueOr:
      debug "pingPeer: failed dialing peer", peerId = peerId
      return err("pingPeer failed dialing peer peerId: " & $peerId)

    # Perform ping
    let pingDuration = await node.pingStream(stream)

    trace "Ping successful", peerId = peerId, duration = pingDuration
    return ok()
  except CancelledError as e:
    raise e
  except CatchableError as e:
    debug "pingPeer: exception raised pinging peer", peerId = peerId, error = e.msg
    return err("pingPeer: exception raised pinging peer: " & e.msg)

# Returns the number of succesful pings performed
proc parallelPings*(node: WakuNode, peerIds: seq[PeerId]): Future[int] {.async.} =
  if len(peerIds) == 0:
    return 0

  var pingFuts: seq[Future[Result[void, string]]]

  # Create ping futures for each peer
  for i, peerId in peerIds:
    let fut = pingPeer(node, peerId)
    pingFuts.add(fut)

  # A ping has no time limit of its own, and an unanswered one holds its stream.
  defer:
    for fut in pingFuts:
      fut.cancelSoon()

  # Wait for all pings to complete
  discard await allFutures(pingFuts).withTimeout(5.seconds)

  var successCount = 0
  for fut in pingFuts:
    if not fut.completed() or fut.failed():
      continue

    let res = fut.read()
    if res.isOk():
      successCount.inc()

  return successCount
