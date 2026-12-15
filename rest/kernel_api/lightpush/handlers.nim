{.push raises: [].}

import
  std/strformat,
  std/options,
  results,
  stew/byteutils,
  chronicles,
  json_serialization,
  json_serialization/pkg/results,
  presto/route,
  presto/common

import
  logos_delivery/waku/node/peer_manager,
  logos_delivery/waku/waku_core,
  logos_delivery/waku/waku_lightpush/common,
  logos_delivery/waku/waku_node,
  rest/discovery_handler,
  rest/serdes,
  rest/responses,
  rest/rest_serdes,
  rest/kernel_api/lightpush/types

export types

logScope:
  topics = "waku node rest lightpush api"

const FutTimeoutForPushRequestProcessing* = 5.seconds
const LocalPushSafetyTimeout = FutTimeoutForPushRequestProcessing + 5.seconds
  ## Outer fallback bound strictly above `FutTimeoutForPushRequestProcessing` so
  ## local phases (self-hosted relay or RLN proof attachment) cannot hold the
  ## HTTP handler indefinitely without racing the inner remote deadline.

proc publishWithBound(
    node: WakuNode,
    pubsubTopic: Opt[PubsubTopic],
    msg: WakuMessage,
    toPeer: Opt[RemotePeerInfo],
): Future[WakuLightPushResult] {.async.} =
  let pushFut = node.lightpushPublish(
    pubsubTopic, msg, toPeer, timeout = Opt.some(FutTimeoutForPushRequestProcessing)
  )
  if not await pushFut.withTimeout(LocalPushSafetyTimeout):
    return lightpushResultServiceUnavailable(
      "Lightpush request timed out after: " & $LocalPushSafetyTimeout,
      PublishLocalErrorCode.OtherError,
    )
  return await pushFut

const NoPeerNoDiscoError = "No suitable service peer & no discovery method"
const NoPeerNoneFoundError = "No suitable service peer & none discovered"

proc useSelfHostedLightPush(node: WakuNode): bool =
  return not node.wakuLightPush.isNil()

proc convertErrorKindToHttpStatus(statusCode: LightPushStatusCode): HttpCode =
  ## Other lightpush codes reach HTTP unchanged for compatibility, although some
  ## (421, 504, 505) have unrelated HTTP meanings. Only INVALID_MESSAGE (420), which
  ## is not an HTTP status, is mapped, to 400.
  if statusCode.int == LightPushErrorCode.INVALID_MESSAGE.int:
    return Http400
  return toHttpCode(statusCode.int).get(Http500)

proc makeRestResponse(status: HttpCode, response: PushResponse): RestApiResponse =
  if status.toInt() >= 500:
    error "Lightpush REST request failed",
      status = status.toInt(), error = response.statusDesc.get($status.toInt())
  let restResp = RestApiResponse.jsonResponse(response, status = status).valueOr:
    error "An error occurred while building the json response: ", error = error
    return RestApiResponse.internalServerError(
      fmt("An error occurred while building the json response: {error}")
    )

  return restResp

proc makeRestErrorResponse(status: HttpCode, desc: string): RestApiResponse =
  return makeRestResponse(status, PushResponse(statusDesc: Opt.some(desc)))

#### Request handlers
const ROUTE_LIGHTPUSH = "/lightpush/v3/message"

proc installLightPushRequestHandler*(
    router: var RestRouter,
    node: WakuNode,
    discHandler: Opt[DiscoveryHandler] = Opt.none(DiscoveryHandler),
) =
  router.api(MethodPost, ROUTE_LIGHTPUSH) do(
    contentBody: Option[ContentBody]
  ) -> RestApiResponse:
    ## Send a request to push a waku message
    debug "post received", ROUTE_LIGHTPUSH
    trace "content body", ROUTE_LIGHTPUSH, contentBody

    let req: PushRequest = decodeJsonBody[PushRequest](contentBody).valueOr:
      return makeRestErrorResponse(Http400, "Invalid push request! " & $error)

    let msg = req.message.toWakuMessage().valueOr:
      return makeRestErrorResponse(Http400, "Invalid message! " & $error)

    var toPeer = Opt.none(RemotePeerInfo)
    if not useSelfHostedLightPush(node):
      let aPeer = node.peerManager.selectPeer(WakuLightPushCodec).valueOr:
        let handler = discHandler.valueOr:
          return makeRestErrorResponse(Http503, NoPeerNoDiscoError)

        let peerOp = (await handler()).valueOr:
          return makeRestErrorResponse(Http500, "No value in peerOp: " & $error)

        peerOp.valueOr:
          return makeRestErrorResponse(Http503, NoPeerNoneFoundError)
      toPeer = Opt.some(aPeer)

    var pushResult = await publishWithBound(node, req.pubsubTopic, msg, toPeer)

    # Retry once after lightpushPublish calls the proof refresh hook.
    if pushResult.isErr() and
        pushResult.error.localErrorCode == PublishLocalErrorCode.RlnRefreshScheduled:
      pushResult = await publishWithBound(node, req.pubsubTopic, msg, toPeer)

    let relayPeerCount = pushResult.valueOr:
      return makeRestResponse(
        convertErrorKindToHttpStatus(error.code), PushResponse(statusDesc: error.desc)
      )
    return
      makeRestResponse(Http200, PushResponse(relayPeerCount: Opt.some(relayPeerCount)))
