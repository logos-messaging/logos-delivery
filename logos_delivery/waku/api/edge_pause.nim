## Waku layer API — pause and resume of an edge node.
##
## A paused edge node holds no connection and sends nothing, so that its
## traffic does not wake a phone whose app is in the background. It receives
## nothing either: the layers above fetch the messages of the pause from the
## Store once the node resumes. A node paused with `keepReceiving` stays
## subscribed instead, and pings its filter peers every 180 s of a clock that
## counts the time the device sleeps. It keeps at most `MaxPausedConnections`,
## its filter peers always among them.
{.push raises: [].}

import std/[sequtils, sets], results, chronos

import logos_delivery/waku/waku
import
  logos_delivery/waku/node/
    [waku_node, peer_manager, delivery_dialer, subscription_manager],
  logos_delivery/waku/node/health_monitor/[node_health_monitor, online_monitor]
import logos_delivery/waku/waku_core/codecs

const MaxPausedConnections* = 3
  ## The most connections of a node paused with `keepReceiving`. Its filter
  ## peers count against it but are never refused, so the subscriptions last.

func isEdge*(self: Waku): bool =
  ## True for a node that receives through filter service peers, not relay.
  return self.node.wakuRelay.isNil() and not self.node.wakuFilterClient.isNil()

proc pause*(
    self: Waku, keepReceiving = false
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Stops the filter subscriptions, closes every connection and refuses new
  ## dials until `resume`. With `keepReceiving` it only stretches the filter
  ## pings, and closes every connection but the filter peers'. A no-op on a
  ## paused node.
  if not self.isEdge():
    return err("could not pause: only an edge node can be paused")

  if keepReceiving:
    await self.node.subscriptionManager.stretchEdgeFilterPings()
    self.node.switch.capConnections(MaxPausedConnections, @[WakuFilterSubscribeCodec])
    # Each other peer sends traffic that wakes the device.
    let filterPeers = self.node.subscriptionManager.edgeFilterPeerIds()
    let (inPeers, outPeers) = self.node.peerManager.connectedPeers()
    await allFutures(
      concat(inPeers, outPeers).filterIt(it notin filterPeers).mapIt(
        self.node.peerManager.disconnectNode(it)
      )
    )
    return ok()

  # The loops stop first, or they would subscribe again as the peers leave.
  await self.node.subscriptionManager.pauseEdgeFilter()
  # The other loops keep running. With every dial refused they send nothing.
  self.node.switch.abortDials()
  # With no peer connected, the online monitor probes DNS every 5 s.
  if not self.healthMonitor.isNil() and not self.healthMonitor.onlineMonitor.isNil():
    await self.healthMonitor.onlineMonitor.stopOnlineMonitor()

  try:
    await self.node.peerManager.disconnectAllPeers()
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    return err("could not disconnect the peers at pause: " & exc.msg)

  return ok()

proc resume*(self: Waku): Result[void, string] =
  ## Allows dials again and subscribes the wanted content topics through filter
  ## service peers. A no-op on a node that is not paused.
  if not self.isEdge():
    return err("could not resume: only an edge node can be paused")

  self.node.switch.resumeDials()
  self.node.switch.uncapConnections()
  if not self.healthMonitor.isNil() and not self.healthMonitor.onlineMonitor.isNil():
    self.healthMonitor.onlineMonitor.startOnlineMonitor()
  self.node.subscriptionManager.resumeEdgeFilter().isOkOr:
    return err("could not resume the filter subscriptions: " & error)

  return ok()
