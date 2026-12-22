import brokers/event_broker

import logos_delivery/api/types
import logos_delivery/waku/waku_core/topics/[pubsub_topic, content_topic]
import logos_delivery/waku/waku_core/message
import logos_delivery/waku/rln/types as rln_types

export event_broker, pubsub_topic, content_topic, message, rln_types

EventBroker:
  # Internal event emitted when a message arrives from the network via any protocol
  type MessageSeenEvent* = object
    topic*: PubsubTopic
    message*: WakuMessage

# Emitted when a content topic becomes subscribed on a shard.
EventBroker:
  type ContentTopicSubscribedEvent* = object
    shard*: PubsubTopic
    contentTopic*: ContentTopic

# Emitted when a content topic stops being subscribed on a shard.
EventBroker:
  type ContentTopicUnsubscribedEvent* = object
    shard*: PubsubTopic
    contentTopic*: ContentTopic

# Emitted when this node's Mix RLN membership becomes usable or ends.
EventBroker:
  type MixMembershipChangedEvent* = object
    usable*: bool

# Emitted when the status of this node's rate-limit backend changes.
EventBroker:
  type RateLimitStatusChangedEvent* = object
    status*: RateLimitStatus

# Emitted by the health monitor when the node's connectivity changes, or when it
# becomes able or unable to send or receive. A change of `send.budget` alone emits none.
EventBroker:
  type EventConnectionStatusChange* = object
    connectionStatus*: ConnectionStatus
    send*: SendAvailability
    receive*: ReceiveAvailability
