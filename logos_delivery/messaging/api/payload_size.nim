## Messaging layer API — maximum payload size calculation.
{.push raises: [].}

import std/unicode, results
import
  logos_delivery/api/[types, conf/modes],
  logos_delivery/messaging/messaging_client,
  logos_delivery/waku/[waku, api/publish, waku_core/message/codec, waku_core/time]

proc maxPayloadSize*(
    self: MessagingClient,
    contentTopic: ContentTopic,
    anonymityLevel: AnonymityLevel,
    ephemeral = true,
    metaLen = 0,
): Result[int, string] =
  ## Returns the largest payload in bytes for `contentTopic` and `anonymityLevel`.
  ## `None` and `Preferred` return the non-mix limit from `maxMessageSizeBytes`.
  ## `Required` returns the mix packet limit, capped by `maxMessageSizeBytes`.
  ## `send` enforces the node's level; `Preferred` sends above `Required` skip mix.
  ## Budgets for `ephemeral = true` and worst-case timestamp width by default.
  ## Works before `start` and after `stop` from max message size, sharding, and RLN.
  if self.isNil() or self.waku.isNil():
    return err("MessagingClient is not initialized")
  if contentTopic.len == 0:
    return err("content topic must not be empty")
  if validateUtf8(contentTopic) != -1:
    return err("content topic is not valid UTF-8")
  if metaLen < 0 or metaLen > MaxMetaAttrLength:
    return err("meta length out of range: " & $metaLen)

  let pubsubTopic = self.waku.resolvePubsubTopic(contentTopic).valueOr:
    return err("failed to resolve shard for content topic: " & error)

  # Worst-case 10-byte `sint64` timestamp width, independent of the system clock.
  let probe = WakuMessage(
    contentTopic: contentTopic,
    timestamp: high(Timestamp),
    ephemeral: ephemeral,
    meta:
      if metaLen > 0:
        newSeq[byte](metaLen)
      else:
        @[],
  )
  let sized = self.waku.messageForSizeCheck(probe).valueOr:
    return err("failed to determine the RLN proof size: " & $error)

  let rawLimit = self.waku.maxMessageSizeBytes()
  if rawLimit > uint64(int.high):
    return err("maximum message size out of range: " & $rawLimit)
  let plainLimit = int(rawLimit)

  case anonymityLevel
  of AnonymityLevel.None, AnonymityLevel.Preferred:
    if plainLimit <= 0:
      return err("maximum message size is not configured")
    return maxWakuMessagePayloadSize(sized, plainLimit)
  of AnonymityLevel.Required:
    let mixMax = ?self.waku.mixLightpushMaxPayloadSize(pubsubTopic, sized)
    if plainLimit <= 0:
      return ok(mixMax)
    let plainMax = ?maxWakuMessagePayloadSize(sized, plainLimit)
    return ok(min(plainMax, mixMax))
