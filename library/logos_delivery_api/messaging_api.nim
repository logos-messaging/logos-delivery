import std/json
import chronos, results, ffi
from ../events/json_message_event import `%`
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
    self: LogosDelivery, disconnectAfterMs: uint32
): Future[Result[string, string]] {.ffi.} =
  ## For a host whose app goes to the background. `disconnectAfterMs` is how
  ## long the edge node keeps receiving before it disconnects.
  requireMessaging(self, "Pause"):
    return err(errMsg)

  (await self.messagingClient.pause(chronos.milliseconds(int64(disconnectAfterMs)))).isOkOr:
    return err("Pause failed: " & error)

  return ok("")

proc logosdelivery_resume(self: LogosDelivery): Future[Result[string, string]] {.ffi.} =
  requireMessaging(self, "Resume"):
    return err(errMsg)

  (await self.messagingClient.resume()).isOkOr:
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

func encodeHistoryMessages(messages: openArray[HistoryMessage]): JsonNode =
  var messagesNode = newJArray()
  for item in messages:
    messagesNode.add(
      %*{"messageHash": item.messageHash.to0xHex(), "message": %item.message}
    )
  return messagesNode

func encodeHistoryPage(page: HistoryPage): string =
  var root = %*{"messages": encodeHistoryMessages(page.messages)}
  if page.cursor.isSome():
    let c = page.cursor.get()
    root["cursor"] =
      %*{"timestamp": c.timestamp, "messageHash": c.messageHash.to0xHex()}
  return $root

proc logosdelivery_query_history(
    self: LogosDelivery,
    contentTopic: string,
    startTime: int64,
    endTime: int64,
    cursorTimestamp: int64,
    cursorHash: string,
): Future[Result[string, string]] {.ffi.} =
  ## Fetches one oldest-first page of historical messages for a topic and range.
  ## Timestamps are nanoseconds from the Unix epoch.
  ## Pass `cursorTimestamp = 0` and null or empty `cursorHash` for the first page.
  ## Replies with JSON `{"messages": [...], "cursor": ...}` (`cursor` omitted at end).
  requireMessaging(self, "QueryHistory"):
    return err(errMsg)

  self.messagingClient.checkApiAvailability().isOkOr:
    return err("QueryHistory failed: " & error)

  var cursor = Opt.none(HistoryCursor)
  if cursorHash.len > 0:
    let parsedHash = cursorHash.hexToHash().valueOr:
      return err("QueryHistory failed: invalid cursorHash: " & error)
    cursor = Opt.some(
      HistoryCursor(timestamp: Timestamp(cursorTimestamp), messageHash: parsedHash)
    )
  elif cursorTimestamp != 0:
    return err("QueryHistory failed: cursorTimestamp requires cursorHash")

  let page = (
    await self.messagingClient.queryHistory(
      ContentTopic(contentTopic),
      TimeRange(startTime: Timestamp(startTime), endTime: Timestamp(endTime)),
      cursor,
    )
  ).valueOr:
    return err("QueryHistory failed: " & error)

  return ok(encodeHistoryPage(page))
