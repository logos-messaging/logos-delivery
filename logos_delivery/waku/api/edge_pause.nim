## Waku layer API — pause and resume of an edge node.
##
## A paused edge node holds no connection and sends nothing, so that its
## traffic does not wake a phone whose app is in the background. It receives
## nothing either: the layers above fetch the messages of the pause from the
## Store once the node resumes. A node paused with `keepReceiving` stays
## subscribed instead, and pings its filter peers only on `heartbeat`.
{.push raises: [].}

import results, chronos

import logos_delivery/waku/waku
import
  logos_delivery/waku/node/
    [waku_node, peer_manager, delivery_dialer, subscription_manager]

func isEdge*(self: Waku): bool =
  ## True for a node that receives through filter service peers, not relay.
  return self.node.wakuRelay.isNil() and not self.node.wakuFilterClient.isNil()

proc pause*(
    self: Waku, keepReceiving = false
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Stops the filter subscriptions, closes every connection and refuses new
  ## dials until `resume`. With `keepReceiving` it stops only the periodic
  ## filter pings. A no-op on a paused node.
  if not self.isEdge():
    return err("could not pause: only an edge node can be paused")

  if keepReceiving:
    await self.node.subscriptionManager.holdEdgeFilterPings()
    return ok()

  # The loops stop first, or they would subscribe again as the peers leave.
  await self.node.subscriptionManager.pauseEdgeFilter()
  # The other loops keep running. With every dial refused they send nothing.
  self.node.switch.abortDials()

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
  self.node.subscriptionManager.resumeEdgeFilter().isOkOr:
    return err("could not resume the filter subscriptions: " & error)

  return ok()

proc heartbeat*(
    self: Waku
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Pings the filter peers now, and replaces at once those that fail. It ends
  ## once the replacements are subscribed.
  if not self.isEdge():
    return err("could not run the heartbeat: only an edge node has filter peers")

  (await self.node.subscriptionManager.edgeFilterHeartbeat()).isOkOr:
    return err("could not run the heartbeat: " & error)
  return ok()
