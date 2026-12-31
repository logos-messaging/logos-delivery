import chronos, results
import brokers/[request_broker, broker_context]
import logos_delivery/api/types as api_types

export api_types, request_broker, broker_context

# Structural API contract for a messaging client (ops in `messaging/api/*`).
type MessagingApi* = concept c
  subscribe(c, contentTopic = ContentTopic) is Future[Result[void, string]]
  unsubscribe(c, contentTopic = ContentTopic) is Result[void, string]
  send(c, envelope = MessageEnvelope) is Future[Result[WakuMessageHash, SendError]]
  pause(c, disconnectAfter = Duration) is Future[Result[void, string]]
  resume(c) is Future[Result[void, string]]
  queryHistory(
    c, contentTopic = ContentTopic, timeRange = TimeRange, cursor = Opt[HistoryCursor]
  ) is Future[Result[HistoryPage, string]]
  queryMessage(c, messageHash = WakuMessageHash, contentTopic = Opt[ContentTopic]) is
    Future[Result[Opt[WakuMessage], string]]
  queryMessages(
    c, messageHashes = seq[WakuMessageHash], contentTopic = Opt[ContentTopic]
  ) is Future[Result[seq[HistoryMessage], string]]
  maxPayloadSize(c, contentTopic = ContentTopic) is Result[int, string]

# Semi detached MessagingClient send interface.
# Can be used without MessagingClient, under the same context of MessagingClient instance.
# A broker error is a string, so a refusal arrives as the text of its `SendError`.
RequestBroker:
  proc MessagingSend(
    envelope: MessageEnvelope
  ): Future[Result[WakuMessageHash, string]] {.async.}

# Semi detached MessagingClient subscription interface, same pattern as MessagingSend.
RequestBroker(sync):
  proc MessagingSubscribe(contentTopic: ContentTopic): Result[void, string]

RequestBroker(sync):
  proc MessagingUnsubscribe(contentTopic: ContentTopic): Result[void, string]
