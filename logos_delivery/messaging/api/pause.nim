## Messaging layer API — pause and resume of an edge node, for a host whose app
## goes to the background and comes back.
import results, chronos, chronicles

import logos_delivery/messaging/messaging_client
import logos_delivery/waku/api/edge_pause
import logos_delivery/waku/api/events/node_events

logScope:
  topics = "messaging pause"

const DefaultPauseDisconnectDelay* = chronos.minutes(1)
  ## How long a paused node keeps receiving before it disconnects. A host that
  ## comes back within it finds the node as it left it.

proc pauseAfter(
    self: MessagingClient, delay: Duration, keepReceiving: bool
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  await sleepAsync(delay)
  # noCancel: a `resume` that comes now waits for the whole pause, then ends it.
  (await noCancel self.waku.pause(keepReceiving)).isOkOr:
    if delay > ZeroDuration:
      # The host's pause call returned long ago, so the event is its only notice.
      error "Failed to pause the node", error = error
      EventNodeError.emit(
        self.brokerCtx,
        NodeErrorKind.PauseFailed,
        "could not pause the node: " & error,
        @[("disconnectAfterMs", $delay.milliseconds)],
      )
    return err("could not disconnect the paused node: " & error)
  return ok()

proc pause*(
    self: MessagingClient,
    disconnectAfter = DefaultPauseDisconnectDelay,
    keepReceiving = false,
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Tells an edge node that its host needs no live messages for now. After
  ## `disconnectAfter` the node drops its filter subscriptions and closes every
  ## connection, so that its traffic no longer wakes the device. From then on
  ## it receives nothing, and a send is not delivered. A `resume` before
  ## `disconnectAfter` ends leaves the node untouched. A no-op on a node whose
  ## pause is under way.
  ##
  ## With no delay it returns once the node is disconnected, with the outcome
  ## of the disconnect. With a delay it returns at once; a disconnect that
  ## fails later is an `EventNodeError` of kind `PauseFailed`.
  ##
  ## With `keepReceiving` the node stays connected and subscribed after
  ## `disconnectAfter`, and stops only its own filter pings. The host then
  ## calls `heartbeat` from a clock that runs while the device sleeps, more
  ## often than the 300 s a filter service keeps an unpinged subscription.
  ?self.checkApiAvailability()
  if not self.waku.isEdge():
    return err("could not pause: only an edge node can be paused")
  if self.resuming:
    return err("could not pause: a resume is in progress")
  if not self.pauseFut.isNil():
    return ok()

  let pauseFut = self.pauseAfter(disconnectAfter, keepReceiving)
  self.pauseFut = pauseFut
  if disconnectAfter > ZeroDuration:
    return ok()

  # join: a `resume` that cancels the pause does not cancel this call.
  await pauseFut.join()
  if pauseFut.cancelled():
    return ok()
  return await pauseFut

proc resume*(self: MessagingClient): Future[Result[void, string]] {.async.} =
  ## Ends a pause: the node dials again and subscribes its content topics
  ## again. The receive service then fetches the messages of the pause from the
  ## Store. A no-op on a node that is not paused.
  ?self.checkApiAvailability()
  if self.pauseFut.isNil():
    return ok()

  self.resuming = true
  defer:
    self.resuming = false
  # Either the wait is cancelled, or a teardown under way runs to its end.
  await self.pauseFut.cancelAndWait()
  self.pauseFut = nil

  self.waku.resume().isOkOr:
    return err("could not resume: " & error)
  return ok()

proc heartbeat*(self: MessagingClient): Future[Result[void, string]] {.async.} =
  ## Pings the filter peers of an edge node now. A peer that fails is replaced
  ## at once, and the call ends when its replacement is subscribed, so that the
  ## host can let the device sleep after it. For a node paused with
  ## `keepReceiving`; a running node takes it as an extra ping. An error on a
  ## node paused without `keepReceiving`.
  ?self.checkApiAvailability()
  (await self.waku.heartbeat()).isOkOr:
    return err("heartbeat failed: " & error)
  return ok()
