## Waku Message module: encoding and decoding
# See:
# - RFC 14: https://rfc.vac.dev/spec/14/
# - Proto definition: https://github.com/vacp2p/waku/blob/main/waku/message/v1/message.proto
{.push raises: [].}

import std/unicode
import results
import ../../common/protobuf, ./message

const
  WakuMessagePayloadFieldNumber = 1
  WakuMessagePayloadTagSize =
    computeSize(FieldHeader.init(WakuMessagePayloadFieldNumber, WireKind.LengthDelim))

proc validateWakuMessageFields*(msg: WakuMessage): ProtobufResult[void] =
  ## Refuses a missing message, a message without a valid content topic, and
  ## a `meta` above `MaxMetaAttrLength`. Codecs call it for a nested
  ## `WakuMessage`, and the relay calls it before a send. At decode, the
  ## library refuses a `string` that is not valid UTF-8 before this proc runs,
  ## so the UTF-8 check of this proc has an effect only before a send.
  if msg == default(WakuMessage):
    return err(ProtobufError.missingRequiredField("message"))
  if msg.contentTopic.len == 0:
    return err(ProtobufError.missingRequiredField("content_topic"))
  if validateUtf8(msg.contentTopic) != -1:
    return err(ProtobufError.decodeFailure("content_topic is not valid UTF-8"))
  if msg.meta.len > MaxMetaAttrLength:
    return err(ProtobufError.invalidLengthField("meta"))
  ok()

protobufCodec(WakuMessage, validateWakuMessageFields)

func encodedWakuMessageSize*(baseMsgLen, payloadLen: int): uint64 =
  ## Byte size of a `WakuMessage` whose other fields encode to `baseMsgLen` bytes.
  doAssert baseMsgLen >= 0 and payloadLen >= 0
  if payloadLen == 0:
    return uint64(baseMsgLen)
  return
    uint64(baseMsgLen) + uint64(WakuMessagePayloadTagSize) +
    uint64(computeSize(puint64(payloadLen))) + uint64(payloadLen)

func findMaxPayload*(
    hi: int,
    limit: uint64,
    encodedSize: proc(payloadLen: int): uint64 {.noSideEffect, gcsafe, raises: [].},
): int =
  ## Largest payload in `0 .. hi` with monotonic `encodedSize <= limit`.
  ## Callers must check that payload length 0 fits within `limit`.
  doAssert encodedSize(0) <= limit
  if hi <= 0:
    return 0
  var lo = 0
  var high = hi
  while lo < high:
    let mid = lo + ((high - lo) shr 1) + ((high - lo) and 1)
    if encodedSize(mid) <= limit:
      lo = mid
    else:
      high = mid - 1
  return lo

func maxWakuMessagePayloadSize*(
    baseMessage: WakuMessage, maxMessageSizeBytes: int
): Result[int, string] =
  ## Largest payload for `baseMessage` whose encoding fits in `maxMessageSizeBytes`.
  if maxMessageSizeBytes <= 0:
    return err("maximum message size is not positive")
  var emptyPayloadMsg = baseMessage
  emptyPayloadMsg.payload = @[]
  let baseMsgLen = Protobuf.computeSize(emptyPayloadMsg)
  let limit = uint64(maxMessageSizeBytes)
  if uint64(baseMsgLen) > limit:
    return err("message overhead exceeds the maximum message size")

  return ok(
    findMaxPayload(
      maxMessageSizeBytes - baseMsgLen,
      limit,
      func (payloadLen: int): uint64 =
        encodedWakuMessageSize(baseMsgLen, payloadLen),
    )
  )
