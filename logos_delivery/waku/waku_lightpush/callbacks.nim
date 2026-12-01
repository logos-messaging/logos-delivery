{.push raises: [].}

import results, chronos, chronicles

import ../waku_core, ../waku_relay, ./common

import libp2p/peerid

proc getNilPushHandler*(): PushMessageHandler =
  return proc(
      pubsubTopic: string, message: WakuMessage
  ): Future[WakuLightPushResult] {.async.} =
    return lightpushResultInternalError(
      "no waku relay found", PublishLocalErrorCode.RelayUnavailable
    )

type RelayPublish = proc(
  w: WakuRelay, pubsubTopic: PubsubTopic, wakuMessage: WakuMessage
): Future[Result[int, PublishOutcome]] {.async, nimcall.}

proc relayPushHandler(wakuRelay: WakuRelay, publish: RelayPublish): PushMessageHandler =
  return proc(
      pubsubTopic: string, message: WakuMessage
  ): Future[WakuLightPushResult] {.async.} =
    let messageSizeBytes = message.encode().len
    if messageSizeBytes > wakuRelay.maxEncodedMessageSize:
      return lighpushErrorResult(
        LightPushErrorCode.PAYLOAD_TOO_LARGE,
        "Message size exceeded maximum of: " & $wakuRelay.maxEncodedMessageSize &
          " bytes",
        PublishLocalErrorCode.RelayMessageTooLarge,
      )

    (await wakuRelay.validateMessage(pubSubTopic, message)).isOkOr:
      let desc = $error
      return lighpushErrorResult(
        LightPushErrorCode.INVALID_MESSAGE,
        desc,
        if isRlnValidatorRejection(LightPushErrorCode.INVALID_MESSAGE, desc):
          PublishLocalErrorCode.RlnRejectedLocally
        else:
          PublishLocalErrorCode.RelayValidationFailed,
      )

    let published = await publish(wakuRelay, pubsubTopic, message)
    let publishedResult = published.valueOr:
      let msgHash = computeMessageHash(pubsubTopic, message).to0xHex()
      debug "Lightpush request has not been published to any peers",
        msg_hash = msgHash, reason = $error
      return mapPubishingErrorToPushResult(error, wakuRelay.maxEncodedMessageSize)

    return lightpushSuccessResult(publishedResult.uint32)

proc getRelayPushHandler*(wakuRelay: WakuRelay): PushMessageHandler =
  ## Publishes the messages of this node.
  return relayPushHandler(wakuRelay, publish)

proc getRelayServerPushHandler*(
    wakuRelay: WakuRelay, selfPeerId: PeerId
): PushRequestHandler =
  ## Publishes the messages a lightpush server receives from its clients, so
  ## its own subscribers receive them too (see `WakuRelay.publishForPeer`). A
  ## request this node makes to itself publishes its own message.
  let ownPush = relayPushHandler(wakuRelay, publish)
  let peerPush = relayPushHandler(wakuRelay, publishForPeer)
  return proc(
      peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
  ): Future[WakuLightPushResult] {.async.} =
    if peerId == selfPeerId:
      return await ownPush(pubsubTopic, message)
    return await peerPush(pubsubTopic, message)
