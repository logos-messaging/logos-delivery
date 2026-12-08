{.push raises: [].}

import std/strutils, results, chronos, libp2p/peerid
import
  ../waku_core,
  ./rpc,
  ../waku_relay/protocol,
  ../rln/markers,
  ../waku_core/publish_errors

from ../waku_core/codecs import WakuLightPushCodec
export WakuLightPushCodec
export LightPushStatusCode, publish_errors

const LightPushSuccessCode* = (SUCCESS: LightPushStatusCode(200))

const LightPushErrorCode* = (
  BAD_REQUEST: LightPushStatusCode(400),
  PAYLOAD_TOO_LARGE: LightPushStatusCode(413),
  INVALID_MESSAGE: LightPushStatusCode(420),
  UNSUPPORTED_PUBSUB_TOPIC: LightPushStatusCode(421),
  TOO_MANY_REQUESTS: LightPushStatusCode(429),
  INTERNAL_SERVER_ERROR: LightPushStatusCode(500),
  SERVICE_NOT_AVAILABLE: LightPushStatusCode(503),
  OUT_OF_RLN_PROOF: LightPushStatusCode(504),
  NO_PEERS_TO_RELAY: LightPushStatusCode(505),
)

func statusLabel*(code: LightPushStatusCode): string =
  for known in LightPushErrorCode.fields:
    if code == known:
      return $known
  return OtherLabel

type ErrorStatus* = object
  code*: LightPushStatusCode
  desc*: Opt[string]
  localErrorCode*: PublishLocalErrorCode

type WakuLightPushResult* = Result[uint32, ErrorStatus]

type PushMessageHandler* = proc(
  pubsubTopic: PubsubTopic, message: WakuMessage
): Future[WakuLightPushResult] {.async.}

type PushRequestHandler* = proc(
  peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
): Future[WakuLightPushResult] {.async.}
  ## Handles the push request of `peerId`, this node's own id for a request
  ## the node makes to itself.

const TooManyRequestsMessage* = "Request rejected due to too many requests"

const DuplicateMessageDesc* = "Dropping already-seen message"
  ## Part of the lightpush reply wire contract. Senders match this exact text on
  ## `INVALID_MESSAGE` replies to detect duplicate messages already on the network;
  ## do not change this text.

## requestId a service answers with when it rejects a request before reading it
const UnknownRequestId* = "N/A"

func isSuccess*(response: LightPushResponse): bool =
  return response.statusCode == LightPushSuccessCode.SUCCESS

func isRlnValidatorRejection*(code: LightPushStatusCode, desc: string): bool =
  return
    code == LightPushErrorCode.INVALID_MESSAGE and desc.contains(RlnValidatorErrorMsg)

func isDuplicateRejection(code: LightPushStatusCode, desc: string): bool =
  ## True when a service node refused the message because its relay already has it.
  return code == LightPushErrorCode.INVALID_MESSAGE and desc == DuplicateMessageDesc

func toPushResult*(response: LightPushResponse): WakuLightPushResult =
  if isSuccess(response):
    let relayPeerCount = response.relayPeerCount.get(0)
    if relayPeerCount > 0:
      return ok(relayPeerCount)

    # A successful reply with zero relay peers is still a failed publish.
    return err(
      ErrorStatus(
        code: LightPushErrorCode.NO_PEERS_TO_RELAY,
        desc: response.statusDesc,
        localErrorCode: PublishLocalErrorCode.None,
      )
    )

  return err(
    ErrorStatus(
      code: response.statusCode,
      desc: response.statusDesc,
      localErrorCode:
        if isRlnValidatorRejection(response.statusCode, response.statusDesc.get("")):
          PublishLocalErrorCode.RlnRejectedByService
        elif isDuplicateRejection(response.statusCode, response.statusDesc.get("")):
          PublishLocalErrorCode.DuplicateMessageByService
        else:
          PublishLocalErrorCode.None,
    )
  )

func lightpushSuccessResult*(relayPeerCount: uint32): WakuLightPushResult =
  return ok(relayPeerCount)

func lighpushErrorResult*(
    statusCode: LightPushStatusCode, desc: string, localErrorCode: PublishLocalErrorCode
): WakuLightPushResult =
  return err(
    ErrorStatus(code: statusCode, desc: Opt.some(desc), localErrorCode: localErrorCode)
  )

func lightpushResultInternalError*(
    msg: string, localErrorCode: PublishLocalErrorCode
): WakuLightPushResult =
  return
    lighpushErrorResult(LightPushErrorCode.INTERNAL_SERVER_ERROR, msg, localErrorCode)

func lightpushResultServiceUnavailable*(
    msg: string, localErrorCode: PublishLocalErrorCode
): WakuLightPushResult =
  return
    lighpushErrorResult(LightPushErrorCode.SERVICE_NOT_AVAILABLE, msg, localErrorCode)

func mapPubishingErrorToPushResult*(
    publishOutcome: PublishOutcome, maxMessageSize: int
): WakuLightPushResult =
  ## `maxMessageSize` is the max size of an encoded message, for the
  ## `MessageTooLarge` text.
  case publishOutcome
  of NoTopicSpecified:
    return lighpushErrorResult(
      LightPushErrorCode.INVALID_MESSAGE, "Empty topic, skipping publish",
      PublishLocalErrorCode.EmptyPubsubTopic,
    )
  of DuplicateMessage:
    return lighpushErrorResult(
      LightPushErrorCode.INVALID_MESSAGE, DuplicateMessageDesc,
      PublishLocalErrorCode.DuplicateMessage,
    )
  of NoPeersToPublish:
    return lighpushErrorResult(
      LightPushErrorCode.NO_PEERS_TO_RELAY, "No peers for topic, skipping publish",
      PublishLocalErrorCode.NoRelayPeer,
    )
  of CannotGenerateMessageId:
    return lighpushErrorResult(
      LightPushErrorCode.INTERNAL_SERVER_ERROR,
      "Error generating message id, skipping publish",
      PublishLocalErrorCode.MessageIdGenerationFailed,
    )
  of InvalidMessage:
    return lighpushErrorResult(
      LightPushErrorCode.INVALID_MESSAGE, "Invalid message, skipping publish",
      PublishLocalErrorCode.InvalidMessage,
    )
  of MessageTooLarge:
    return lighpushErrorResult(
      LightPushErrorCode.PAYLOAD_TOO_LARGE,
      "Message size exceeded maximum of: " & $maxMessageSize & " bytes",
      PublishLocalErrorCode.RelayMessageTooLarge,
    )
