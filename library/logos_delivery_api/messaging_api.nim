import std/json
import chronos, results, ffi
import
  logos_delivery, logos_delivery/waku/common/base64, ../declare_lib, ../json_history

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

proc logosdelivery_query_history(
    self: LogosDelivery,
    contentTopic: string,
    startTime: int64,
    endTime: int64,
    cursor: string,
): Future[Result[string, string]] {.ffi.} =
  ## Fetches one oldest-first page of historical messages for a topic and range.
  ## Timestamps are nanoseconds from the Unix epoch.
  ## Pass a null or empty `cursor` for the first page, then the `cursor` of each reply.
  ## Replies with JSON `{"messages": [...], "cursor": "0x..."}`.
  ## The reply of the last page has no `cursor`.
  requireMessaging(self, "QueryHistory"):
    return err(errMsg)

  self.messagingClient.checkApiAvailability().isOkOr:
    return err("QueryHistory failed: " & error)

  var position = Opt.none(HistoryCursor)
  if cursor.len > 0:
    let parsed = cursor.hexToHistoryCursor().valueOr:
      return err("QueryHistory failed: invalid cursor: " & error)
    position = Opt.some(parsed)

  let page = (
    await self.messagingClient.queryHistory(
      ContentTopic(contentTopic),
      TimeRange(startTime: Timestamp(startTime), endTime: Timestamp(endTime)),
      position,
    )
  ).valueOr:
    return err("QueryHistory failed: " & error)

  return ok(encodeHistoryPage(page))

proc logosdelivery_query_messages(
    self: LogosDelivery, messageHashes: seq[string], contentTopic: string
): Future[Result[string, string]] {.ffi.} =
  ## Fetches 1 to 100 messages by hash.
  ## `messageHashes` must be non-null (and `data` non-null when `len > 0`).
  ## Pass null or empty `contentTopic` to omit topic shard routing and shard checks.
  ## Replies with JSON `{"messages": [{"messageHash": "0x...", "message": {...}}]}`.
  requireMessaging(self, "QueryMessages"):
    return err(errMsg)

  self.messagingClient.checkApiAvailability().isOkOr:
    return err("QueryMessages failed: " & error)

  if messageHashes.len > MaxQueryMessageHashes:
    return err(
      "QueryMessages failed: messageHashes exceeds the maximum: " &
        $MaxQueryMessageHashes
    )

  var parsedHashes = newSeqOfCap[WakuMessageHash](messageHashes.len)
  for rawHash in messageHashes:
    let parsedHash = rawHash.hexToHash().valueOr:
      return err("QueryMessages failed: invalid messageHash: " & error)
    parsedHashes.add(parsedHash)

  let topic =
    if contentTopic.len > 0:
      Opt.some(ContentTopic(contentTopic))
    else:
      Opt.none(ContentTopic)

  let messages = (await self.messagingClient.queryMessages(parsedHashes, topic)).valueOr:
    return err("QueryMessages failed: " & error)

  return ok($(%*{"messages": encodeHistoryMessages(messages)}))
