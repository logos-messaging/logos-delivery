{.push raises: [].}

import metrics

declarePublicCounter logos_delivery_lightpush_v3_errors,
  "number of lightpush protocol errors", ["type"]
declarePublicCounter logos_delivery_lightpush_v3_messages,
  "number of lightpush messages received", ["type"]

# Error types (metric label values)
const
  dialFailure* = "dial_failure"
  writeFailure* = "write_failure"
  readFailure* = "read_failure"
  decodeRpcFailure* = "decode_rpc_failure"
  peerNotFoundFailure* = "peer_not_found_failure"
  emptyRequestBodyFailure* = "empty_request_body_failure"
  emptyResponseBodyFailure* = "empty_response_body_failure"
  messagePushFailure* = "message_push_failure"
  requestLimitReachedFailure* = "request_limit_reached_failure"
  notPublishedAnyPeer* = "not_published_to_any_peer"
