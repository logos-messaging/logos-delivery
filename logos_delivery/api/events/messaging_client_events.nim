import brokers/event_broker

import logos_delivery/api/types as api_types

export event_broker, api_types

type MessageErrorKind* {.pure.} = enum
  NotPropagated ## No peer took the message within the delivery window.
  NotStored ## No Store node reported the propagated message within its window.

EventBroker:
  # Event emitted when a store node confirms a message, or, for a send over mix,
  # when the mix exit replies or the message comes back to this node from the network.
  # Only with the `reliability` option on, and never for an ephemeral message.
  # `anonymized` is true when the message left this node over mix only.
  type MessageSentEvent* = object
    messageHash*: string
    anonymized*: bool

EventBroker:
  # Event emitted when a message that `send` accepted fails.
  type MessageErrorEvent* = object
    messageHash*: string
    kind*: MessageErrorKind
    error*: string

EventBroker:
  # Confirmation that a message has been correctly delivered to some neighbouring nodes.
  # `anonymized` is true when the message left this node over mix only.
  type MessagePropagatedEvent* = object
    messageHash*: string
    anonymized*: bool

EventBroker:
  # Event emitted when either a message belongs to Live communication or
  # recovered from Store. The source field has this information.
  type MessageReceivedEvent* = object
    messageHash*: string
    message*: WakuMessage
    source*: MessageSource
