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
    self: MessagingClient, delay: Duration
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  await sleepAsync(delay)
  # noCancel: a `resume` that comes now waits for the whole pause, then ends it.
  (await noCancel self.waku.pause()).isOkOr:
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
    self: MessagingClient, disconnectAfter = DefaultPauseDisconnectDelay
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## After `disconnectAfter`, drops the filter subscriptions and closes every
  ## connection, so the node's traffic no longer wakes the device. Until
  ## `resume` it receives nothing and sends are not delivered. A second pause
  ## is a no-op.
  ##
  ## With no delay it returns once disconnected. With a delay it returns at
  ## once; a later failure is an `EventNodeError` of kind `PauseFailed`.
  ?self.checkApiAvailability()
  if not self.waku.isEdge():
    return err("could not pause: only an edge node can be paused")
  if self.resuming:
    return err("could not pause: a resume is in progress")
  if not self.pauseFut.isNil():
    return ok()

  let pauseFut = self.pauseAfter(disconnectAfter)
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
