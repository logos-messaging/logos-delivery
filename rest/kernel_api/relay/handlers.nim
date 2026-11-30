{.push raises: [].}

import
  std/sequtils,
  std/options,
  stew/byteutils,
  results,
  chronicles,
  json_serialization,
  json_serialization/pkg/results,
  presto/route,
  presto/common
import
  logos_delivery/waku/waku_node,
  logos_delivery/waku/waku_relay/protocol,
  logos_delivery/waku/rln,
  logos_delivery/waku/rln/rln_plugin,
  logos_delivery/waku/node/waku_node,
  rest/message_cache,
  rest/discovery_handler,
  rest/serdes,
  rest/responses,
  rest/rest_serdes,
  rest/kernel_api/relay/types
from logos_delivery/waku/rln/types import RlnErrorKind

export types

logScope:
  topics = "waku node rest relay_api"

##### Topic cache

const futTimeout* = 5.seconds # Max time to wait for futures

#### Request handlers

const ROUTE_RELAY_SUBSCRIPTIONSV1* = "/relay/v1/subscriptions"
const ROUTE_RELAY_MESSAGESV1* = "/relay/v1/messages/{pubsubTopic}"
const ROUTE_RELAY_AUTO_SUBSCRIPTIONSV1* = "/relay/v1/auto/subscriptions"
const ROUTE_RELAY_AUTO_MESSAGESV1* = "/relay/v1/auto/messages/{contentTopic}"
const ROUTE_RELAY_AUTO_MESSAGESV1_NO_TOPIC* = "/relay/v1/auto/messages"

proc validatePubSubTopics(
    node: WakuNode, topics: seq[PubsubTopic]
): Result[void, RestApiResponse] =
  let badPubSubTopics = topics.filterIt(RelayShard.parseStaticSharding(it).isErr())
  if badPubSubTopics.len > 0:
    error "Invalid pubsub topic(s)", PubSubTopics = $badPubSubTopics
    return
      err(RestApiResponse.badRequest("Invalid pubsub topic(s): " & $badPubSubTopics))

  let outOfNodeShards = topics.filterIt(node.validateShardOfNode(it).isErr())
  if outOfNodeShards.len > 0:
    debug "Pubsub topic(s) outside the node's cluster or shards",
      PubSubTopics = $outOfNodeShards
    return err(
      RestApiResponse.badRequest(
        "Pubsub topic(s) outside the node's cluster or shards: " & $outOfNodeShards
      )
    )

  return ok()

type
  RlnPublishErrorKind = enum
    ProofGenFailed ## Local proof generation failed — server-side (500).
    ValidationRejected
      ## Validator rejected the message, or proof generation refused it as
      ## Permanent — client-side (400).
    StaleProofSuspected ## RLN rejection; backend refresh scheduled — retry (503).

  RlnPublishError = object
    kind: RlnPublishErrorKind
    desc: string

proc attachRlnProofAndValidate(
    plugin: RlnPlugin,
    wakuRelay: WakuRelay,
    pubsubTopic: PubsubTopic,
    message: WakuMessage,
): Future[Result[WakuMessage, RlnPublishError]] {.async.} =
  ## Attaches an RLN proof to `message` unless the client supplied one, and
  ## validates it via `wakuRelay`. Publishing a client's own proof uses none
  ## of the node's proof quota and works without a node membership. If the
  ## validator rejects a node-generated proof as RLN-invalid (error contains
  ## RlnValidatorErrorMsg) and the backend can refresh what proofs are built
  ## against, schedules that refresh and fails early with StaleProofSuspected;
  ## the caller decides whether to retry. A rejected client proof is
  ## ValidationRejected: no refresh on the node can make it valid. So is a
  ## Permanent proof generation failure, such as a timestamp outside the
  ## validators' bound: it comes from the request, and resending it unchanged
  ## fails the same way.
  let hasClientProof = message.proof.len > 0
  let msg = (await attachProof(Opt.some(plugin), message)).valueOr:
    let kind =
      if error.kind == RlnErrorKind.Permanent: ValidationRejected else: ProofGenFailed
    return err(
      RlnPublishError(
        kind: kind, desc: "error appending RLN proof to message: " & $error
      )
    )

  let validateResult = await wakuRelay.validateMessage(pubsubTopic, msg)
  if validateResult.isOk():
    return ok(msg)
  if hasClientProof or not validateResult.error.desc.contains(RlnValidatorErrorMsg):
    return
      err(RlnPublishError(kind: ValidationRejected, desc: validateResult.error.desc))
  if not Opt.some(plugin).notifyProofRejected():
    # no refresh to wait for, so a retry would fail the same way
    return
      err(RlnPublishError(kind: ValidationRejected, desc: validateResult.error.desc))

  debug "relay publish rejected as RLN-invalid; RLN proof refresh scheduled"
  return err(
    RlnPublishError(
      kind: StaleProofSuspected,
      desc: RlnProofRefreshScheduledMsg & ": " & validateResult.error.desc,
    )
  )

proc installRelayApiHandlers*(
    router: var RestRouter, node: WakuNode, cache: MessageCache
) =
  router.api(MethodOptions, ROUTE_RELAY_SUBSCRIPTIONSV1) do() -> RestApiResponse:
    return RestApiResponse.ok()

  router.api(MethodPost, ROUTE_RELAY_SUBSCRIPTIONSV1) do(
    contentBody: Option[ContentBody]
  ) -> RestApiResponse:
    ## Subscribes a node to a list of PubSub topics

    debug "post_waku_v2_relay_v1_subscriptions"

    # Check the request body
    if contentBody.isNone():
      return RestApiResponse.badRequest()

    let req: seq[PubsubTopic] = decodeRequestBody[seq[PubsubTopic]](contentBody).valueOr:
      return error

    node.validatePubSubTopics(req).isOkOr:
      return error

    # Only subscribe to topics for which we have no subscribed topic handlers yet
    let newTopics = req.filterIt(not cache.isPubsubSubscribed(it))

    for pubsubTopic in newTopics:
      cache.pubsubSubscribe(pubsubTopic)

      node.subscribe((kind: PubsubSub, topic: pubsubTopic), messageCacheHandler(cache)).isOkOr:
        let errorMsg = "Subscribe failed:" & $error
        error "SUBSCRIBE failed", error = errorMsg
        return RestApiResponse.internalServerError(errorMsg)

    return RestApiResponse.ok()

  router.api(MethodDelete, ROUTE_RELAY_SUBSCRIPTIONSV1) do(
    contentBody: Option[ContentBody]
  ) -> RestApiResponse:
    # ## Subscribes a node to a list of PubSub topics
    # info "delete_waku_v2_relay_v1_subscriptions"

    # Check the request body
    if contentBody.isNone():
      return RestApiResponse.badRequest()

    let req: seq[PubsubTopic] = decodeRequestBody[seq[PubsubTopic]](contentBody).valueOr:
      return error

    node.validatePubSubTopics(req).isOkOr:
      return error

    # Unsubscribe all handlers from requested topics
    for pubsubTopic in req:
      cache.pubsubUnsubscribe(pubsubTopic)
      node.unsubscribe((kind: PubsubUnsub, topic: pubsubTopic)).isOkOr:
        let errorMsg = "Unsubscribe failed:" & $error
        error "UNSUBSCRIBE failed", error = errorMsg
        return RestApiResponse.internalServerError(errorMsg)

    # Successfully unsubscribed from all requested topics
    return RestApiResponse.ok()

  router.api(MethodOptions, ROUTE_RELAY_MESSAGESV1) do(
    pubsubTopic: string
  ) -> RestApiResponse:
    return RestApiResponse.ok()

  router.api(MethodGet, ROUTE_RELAY_MESSAGESV1) do(
    pubsubTopic: string
  ) -> RestApiResponse:
    # ## Returns all WakuMessages received on a PubSub topic since the
    # ## last time this method was called
    # ## TODO: ability to specify a return message limit
    # info "get_waku_v2_relay_v1_messages", topic=topic

    let pubSubTopic = pubsubTopic.valueOr:
      return RestApiResponse.badRequest()

    let messages = cache.getMessages(pubSubTopic, clear = true).valueOr:
      debug "Not subscribed to topic", topic = pubSubTopic
      return RestApiResponse.notFound()

    let data = RelayGetMessagesResponse(messages.map(toRelayWakuMessage))
    let resp = RestApiResponse.jsonResponse(data, status = Http200).valueOr:
      error "An error occurred while building the json response", error = error
      return RestApiResponse.internalServerError()

    return resp

  router.api(MethodPost, ROUTE_RELAY_MESSAGESV1) do(
    pubsubTopic: string, contentBody: Option[ContentBody]
  ) -> RestApiResponse:
    let pubSubTopic = pubsubTopic.valueOr:
      return RestApiResponse.badRequest()

    # ensure the node is subscribed to the topic. otherwise it risks publishing
    # to a topic with no connected peers
    if pubSubTopic notin node.wakuRelay.subscribedTopics():
      return RestApiResponse.badRequest(
        "Failed to publish: Node not subscribed to topic: " & pubsubTopic
      )

    # Check the request body
    if contentBody.isNone():
      return RestApiResponse.badRequest()

    let reqWakuMessage: RelayWakuMessage = decodeRequestBody[RelayWakuMessage](
      contentBody
    ).valueOr:
      return error

    var message: WakuMessage = reqWakuMessage.toWakuMessage(version = 0).valueOr:
      return RestApiResponse.badRequest($error)

    let rlnPlugin = node.rlnPlugin
    if rlnPlugin.isSome() and not rlnPlugin.get().generateProof.isNil():
      message = (
        await attachRlnProofAndValidate(
          rlnPlugin.get(), node.wakuRelay, pubsubTopic, message
        )
      ).valueOr:
        case error.kind
        of ProofGenFailed:
          return RestApiResponse.internalServerError("Failed to publish: " & error.desc)
        of ValidationRejected:
          return RestApiResponse.badRequest("Failed to publish: " & error.desc)
        of StaleProofSuspected:
          return RestApiResponse.serviceUnavailable("Failed to publish: " & error.desc)
    else:
      (await node.wakuRelay.validateMessage(pubsubTopic, message)).isOkOr:
        return RestApiResponse.badRequest("Failed to publish: " & error.desc)

    # Log for message tracking purposes
    logMessageInfo(node.wakuRelay, "rest", pubsubTopic, "none", message, onRecv = true)

    # if we reach here its either a non-RLN message or a RLN message with a valid proof
    debug "Publishing message", pubSubTopic = pubSubTopic, rln = node.rlnPlugin.isSome()
    if not (await node.publish(Opt.some(pubSubTopic), message).withTimeout(futTimeout)):
      error "Failed to publish message to topic", pubSubTopic = pubSubTopic
      return RestApiResponse.internalServerError("Failed to publish: timedout")

    return RestApiResponse.ok()

  # Autosharding API

  router.api(MethodOptions, ROUTE_RELAY_AUTO_SUBSCRIPTIONSV1) do() -> RestApiResponse:
    return RestApiResponse.ok()

  router.api(MethodPost, ROUTE_RELAY_AUTO_SUBSCRIPTIONSV1) do(
    contentBody: Option[ContentBody]
  ) -> RestApiResponse:
    ## Subscribes a node to a list of content topics.

    debug "post_waku_v2_relay_v1_auto_subscriptions"

    let req: seq[ContentTopic] = decodeRequestBody[seq[ContentTopic]](contentBody).valueOr:
      return error

    # Only subscribe to topics for which we have no subscribed topic handlers yet
    let newTopics = req.filterIt(not cache.isContentSubscribed(it))

    for contentTopic in newTopics:
      cache.contentSubscribe(contentTopic)

      node.subscribe(
        (kind: ContentSub, topic: contentTopic), messageCacheHandler(cache)
      ).isOkOr:
        let errorMsg = "Subscribe failed:" & $error
        error "SUBSCRIBE failed", error = errorMsg
        return RestApiResponse.internalServerError(errorMsg)

    return RestApiResponse.ok()

  router.api(MethodDelete, ROUTE_RELAY_AUTO_SUBSCRIPTIONSV1) do(
    contentBody: Option[ContentBody]
  ) -> RestApiResponse:
    ## Unsubscribes a node from a list of content topics.

    debug "delete_waku_v2_relay_v1_auto_subscriptions"

    let req: seq[ContentTopic] = decodeRequestBody[seq[ContentTopic]](contentBody).valueOr:
      return error

    for contentTopic in req:
      cache.contentUnsubscribe(contentTopic)
      node.unsubscribe((kind: ContentUnsub, topic: contentTopic)).isOkOr:
        let errorMsg = "Unsubscribe failed:" & $error
        error "UNSUBSCRIBE failed", error = errorMsg
        return RestApiResponse.internalServerError(errorMsg)

    return RestApiResponse.ok()

  router.api(MethodOptions, ROUTE_RELAY_AUTO_MESSAGESV1) do(
    contentTopic: string
  ) -> RestApiResponse:
    return RestApiResponse.ok()

  router.api(MethodGet, ROUTE_RELAY_AUTO_MESSAGESV1) do(
    contentTopic: string
  ) -> RestApiResponse:
    ## Returns all WakuMessages received on a content topic since the
    ## last time this method was called.

    debug "get_waku_v2_relay_v1_auto_messages", contentTopic = contentTopic

    let contentTopic = contentTopic.valueOr:
      return RestApiResponse.badRequest($error)

    let messages = cache.getAutoMessages(contentTopic, clear = true).valueOr:
      debug "Not subscribed to topic", topic = contentTopic
      return RestApiResponse.notFound(contentTopic)

    let data = RelayGetMessagesResponse(messages.map(toRelayWakuMessage))

    return RestApiResponse.jsonResponse(data, status = Http200).valueOr:
      error "An error occurred while building the json response", error = error
      return RestApiResponse.internalServerError($error)

  router.api(MethodOptions, ROUTE_RELAY_AUTO_MESSAGESV1_NO_TOPIC) do() -> RestApiResponse:
    return RestApiResponse.ok()

  router.api(MethodPost, ROUTE_RELAY_AUTO_MESSAGESV1_NO_TOPIC) do(
    contentBody: Option[ContentBody]
  ) -> RestApiResponse:
    # Check the request body
    if contentBody.isNone():
      return RestApiResponse.badRequest()

    let req: RelayWakuMessage = decodeRequestBody[RelayWakuMessage](contentBody).valueOr:
      return error

    if req.contentTopic.isNone():
      return RestApiResponse.badRequest()

    var message: WakuMessage = req.toWakuMessage(version = 0).valueOr:
      return RestApiResponse.badRequest()

    if node.wakuAutoSharding.isNone():
      let msg = "Autosharding is disabled"
      error "publish error", err = msg
      return RestApiResponse.badRequest("Failed to publish. " & msg)

    let pubsubTopic = node.wakuAutoSharding.get().getShard(message.contentTopic).valueOr:
        let msg = "Autosharding error: " & error
        error "publish error", err = msg
        return RestApiResponse.badRequest("Failed to publish. " & msg)

    let rlnPlugin = node.rlnPlugin
    if rlnPlugin.isSome() and not rlnPlugin.get().generateProof.isNil():
      message = (
        await attachRlnProofAndValidate(
          rlnPlugin.get(), node.wakuRelay, pubsubTopic, message
        )
      ).valueOr:
        case error.kind
        of ProofGenFailed:
          return RestApiResponse.internalServerError("Failed to publish: " & error.desc)
        of ValidationRejected:
          return RestApiResponse.badRequest("Failed to publish: " & error.desc)
        of StaleProofSuspected:
          return RestApiResponse.serviceUnavailable("Failed to publish: " & error.desc)
    else:
      (await node.wakuRelay.validateMessage(pubsubTopic, message)).isOkOr:
        return RestApiResponse.badRequest("Failed to publish: " & error.desc)

    # Log for message tracking purposes
    logMessageInfo(node.wakuRelay, "rest", pubsubTopic, "none", message, onRecv = true)

    # if we reach here its either a non-RLN message or a RLN message with a valid proof
    debug "Publishing message",
      contentTopic = message.contentTopic, rln = node.rlnPlugin.isSome()

    var publishFut = node.publish(Opt.some($pubsubTopic), message)
    if not await publishFut.withTimeout(futTimeout):
      return RestApiResponse.internalServerError("Failed to publish: timedout")

    publishFut.read().isOkOr:
      return RestApiResponse.badRequest("Failed to publish: " & error)

    return RestApiResponse.ok()
