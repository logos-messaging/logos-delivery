{.push raises: [].}

## Notice that the REST /lightpush requests normally assume that the node
## is acting as a lightpush-client that will trigger the service provider node
## to relay the message.
## In this module, we allow that a lightpush service node (full node) can be
## triggered directly through the  REST /lightpush endpoint.
## The typical use case for that is when using `nwaku-compose`,
## which spawn a full service Waku node
## that could be used also as a lightpush client, helping testing and development.

import results, chronos, chronicles, metrics, libp2p/switch
import
  ../waku_core,
  ./protocol,
  ./common,
  ./rpc,
  ./rpc_codec,
  ./protocol_metrics,
  ../utils/requests

proc handleSelfLightPushRequest*(
    self: WakuLightPush, pubSubTopic: Opt[PubsubTopic], message: WakuMessage
): Future[WakuLightPushResult] {.async.} =
  ## Handles the lightpush requests made by the node to itself.
  ## Normally used in REST-lightpush requests
  ## On success, returns the number of relay peers.

  try:
    # provide self peerId as now this node is used directly, thus there is no light client sender peer.
    let selfPeerId = self.peerManager.switch.peerId

    let req = LightpushRequest(
      requestId: generateRequestId(self.rng), pubSubTopic: pubSubTopic, message: message
    )

    req.validateLightPushRequest().isOkOr:
      let desc = decodeRpcFailure & ": " & $error
      let code = LightPushErrorCode.BAD_REQUEST
      debug "Failed to validate self-hosted Lightpush request", error = desc
      logos_delivery_lightpush_v3_errors.inc(labelValues = [statusLabel(code)])
      return lighpushErrorResult(code, desc, PublishLocalErrorCode.None)

    let outcome = await self.handleRequest(selfPeerId, req)
    if outcome.isOk() and outcome.get() == 0:
      return err(ErrorStatus(code: LightPushErrorCode.NO_PEERS_TO_RELAY))
    return outcome
  except Exception:
    return lightPushResultInternalError(
      "exception in handleSelfLightPushRequest: " & getCurrentExceptionMsg(),
      PublishLocalErrorCode.SelfHostedRequestFailed,
    )
