import system, results, std/json
import stew/byteutils
import
  ../../logos_delivery/waku/common/base64,
  ../../logos_delivery/waku/waku_core/message,
  ../../logos_delivery/waku/waku_core/message/message,
  ../utils,
  ./json_base_event

type JsonMessage* = ref object # https://rfc.vac.dev/spec/36/#jsonmessage-type
  payload*: Base64String
  contentTopic*: string
  version*: uint
  timestamp*: int64
  ephemeral*: bool
  meta*: Base64String
  proof*: Base64String

func fromJsonNode*(
    T: type JsonMessage, jsonContent: JsonNode
): Result[JsonMessage, string] =
  # Visit https://rfc.vac.dev/spec/14/ for further details

  # Check if required fields exist
  if not jsonContent.hasKey("payload"):
    return err("Missing required field in WakuMessage: payload")
  if not jsonContent.hasKey("contentTopic"):
    return err("Missing required field in WakuMessage: contentTopic")

  ok(
    JsonMessage(
      payload: Base64String(jsonContent["payload"].getStr()),
      contentTopic: jsonContent["contentTopic"].getStr(),
      version: uint32(jsonContent{"version"}.getInt()),
      timestamp: (?jsonContent.getProtoInt64("timestamp")).get(0),
      ephemeral: jsonContent{"ephemeral"}.getBool(),
      meta: Base64String(jsonContent{"meta"}.getStr()),
      proof: Base64String(jsonContent{"proof"}.getStr()),
    )
  )

proc parse*(T: type JsonMessage, json: string): Result[JsonMessage, string] =
  JsonMessage.fromJsonNode(?parseJsonObject(json))

proc toWakuMessage*(self: JsonMessage): Result[WakuMessage, string] =
  let payload = base64.decode(self.payload).valueOr:
    return err("invalid payload format: " & error)

  let meta = base64.decode(self.meta).valueOr:
    return err("invalid meta format: " & error)

  let proof = base64.decode(self.proof).valueOr:
    return err("invalid proof format: " & error)

  ok(
    WakuMessage(
      payload: payload,
      meta: meta,
      contentTopic: self.contentTopic,
      version: uint32(self.version),
      timestamp: self.timestamp,
      ephemeral: self.ephemeral,
      proof: proof,
    )
  )

proc new*(T: type JsonMessage, msg: WakuMessage): T =
  ## Renders a WakuMessage in the RFC 36 shape, with the byte fields base64-encoded.
  JsonMessage(
    payload: base64.encode(msg.payload),
    contentTopic: msg.contentTopic,
    version: msg.version,
    timestamp: int64(msg.timestamp),
    ephemeral: msg.ephemeral,
    meta: base64.encode(msg.meta),
    proof: base64.encode(msg.proof),
  )

proc `%`*(value: Base64String): JsonNode =
  %(value.string)

proc `%`*(msg: WakuMessage): JsonNode =
  ## Serializes a WakuMessage in the RFC 36 shape, with byte fields base64-encoded.
  %JsonMessage.new(msg)

type JsonMessageEvent* = ref object of JsonEvent
  pubsubTopic*: string
  messageHash*: string
  wakuMessage*: JsonMessage

proc new*(T: type JsonMessageEvent, pubSubTopic: string, msg: WakuMessage): T =
  # Returns a WakuMessage event as indicated in
  # https://github.com/vacp2p/rfc/blob/master/content/docs/rfcs/36/README.md#jsonmessageevent-type

  let msgHash = computeMessageHash(pubSubTopic, msg)

  return JsonMessageEvent(
    eventType: "message",
    pubSubTopic: pubSubTopic,
    messageHash: msgHash.to0xHex(),
    wakuMessage: JsonMessage.new(msg),
  )

method `$`*(jsonMessage: JsonMessageEvent): string =
  $(%*jsonMessage)
