import std/[json]
import chronos, results, ffi
import logos_delivery, logos_delivery/waku/common/base64, ../declare_lib

proc logosdelivery_subscribe(
    self: LogosDelivery, contentTopicStr: string
): Future[Result[string, string]] {.ffi.} =
  requireMessaging(self, "Subscribe"):
    return err(errMsg)

  # ContentTopic is just a string type alias
  let contentTopic = ContentTopic(contentTopicStr)

  (await self.messagingClient.subscribe(contentTopic)).isOkOr:
    let errMsg = $error
    return err("Subscribe failed: " & errMsg)

  return ok("")

proc logosdelivery_unsubscribe(
    self: LogosDelivery, contentTopicStr: string
): Future[Result[string, string]] {.ffi.} =
  requireMessaging(self, "Unsubscribe"):
    return err(errMsg)

  # ContentTopic is just a string type alias
  let contentTopic = ContentTopic(contentTopicStr)

  self.messagingClient.unsubscribe(contentTopic).isOkOr:
    let errMsg = $error
    return err("Unsubscribe failed: " & errMsg)

  return ok("")

proc logosdelivery_pause(
    self: LogosDelivery, disconnectAfterMs: uint32, keepReceiving: bool
): Future[Result[string, string]] {.ffi.} =
  ## Pauses an edge node when the app moves to the background.
  ## With `keepReceiving == true`, keeps filter peers subscribed over TCP.
  ## Pings filter peers every 180 s on `CLOCK_BOOTTIME` while other loops stop.
  ## With `disconnectAfterMs == 0`, waits for teardown, drain, and flush.
  ## A flush failure returns an error while leaving the node paused.
  ## With a positive delay, schedules teardown and replies right away.
  ## A delayed transition or flush failure emits `onNodeError` of kind `PauseFailed`.
  ## Returns an error on a non-edge, kernel-only, or stopped node, or if superseded.
  requireMessaging(self, "Pause"):
    return err(errMsg)

  (await self.pause(chronos.milliseconds(int64(disconnectAfterMs)), keepReceiving)).isOkOr:
    return err("Pause failed: " & error)

  return ok("")

proc logosdelivery_resume(self: LogosDelivery): Future[Result[string, string]] {.ffi.} =
  ## Resumes a paused edge node when the app returns to the foreground.
  ## Restarts transports, discovery, and background services.
  ## No-op on a running node that is not paused.
  ## Returns an error on a kernel-only or stopped node, restart failure, or cancel.
  requireMessaging(self, "Resume"):
    return err(errMsg)

  (await self.resume()).isOkOr:
    return err("Resume failed: " & error)

  return ok("")

proc logosdelivery_send(
    self: LogosDelivery, messageJson: string
): Future[Result[string, string]] {.ffi.} =
  requireMessaging(self, "Send"):
    return err(errMsg)

  ## Parse the message JSON and send the message
  var jsonNode: JsonNode
  try:
    jsonNode = parseJson(messageJson)
  except Exception as e:
    return err("Failed to parse message JSON: " & e.msg)

  # Extract content topic
  if not jsonNode.hasKey("contentTopic"):
    return err("Missing contentTopic field")

  # ContentTopic is just a string type alias
  let contentTopic = ContentTopic(jsonNode["contentTopic"].getStr())

  # Extract payload (expect base64 encoded string)
  if not jsonNode.hasKey("payload"):
    return err("Missing payload field")

  let payloadStr = jsonNode["payload"].getStr()
  let payload = base64.decode(Base64String(payloadStr)).valueOr:
    return err("invalid payload format: " & error)

  # Extract ephemeral flag
  let ephemeral = jsonNode.getOrDefault("ephemeral").getBool(false)

  # Create message envelope
  let envelope = MessageEnvelope.init(
    contentTopic = contentTopic, payload = payload, ephemeral = ephemeral
  )

  # Send the message via the messaging layer's own API. The caller gets the hex
  # message hash, which keys every event of the message.
  let msgHash = (await self.messagingClient.send(envelope)).valueOr:
    return err("Send failed: " & $error)

  return ok(msgHash.to0xHex())

proc logosdelivery_max_payload_size(
    self: LogosDelivery, contentTopicStr: string
): Future[Result[string, string]] {.ffi.} =
  ## Returns the largest payload in bytes as a decimal string for a topic.
  ## Callable before `start_node` and after `stop_node`.
  requireMessaging(self, "MaxPayloadSize"):
    return err(errMsg)

  let maxSize = self.messagingClient.maxPayloadSize(ContentTopic(contentTopicStr)).valueOr:
    return err("MaxPayloadSize failed: " & error)

  return ok($maxSize)
