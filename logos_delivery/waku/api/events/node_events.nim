import brokers/event_broker

export event_broker

type NodeErrorKind* {.pure.} = enum
  ## More peers share one IP than the IP colocation limit allows; the oldest
  ## of them are disconnected.
  IpColocationLimitExceeded
  ## A delayed pause failed to flush or checkpoint local persistence.
  ## The node stays paused until `resume` or `stop`, and `pause` retries the flush.
  PauseFailed

# Errors the node reports to the application. A new error is a new
# `NodeErrorKind`, so apps listen to one event for all of them.
EventBroker:
  type EventNodeError* = object
    kind*: NodeErrorKind
    message*: string
    details*: seq[(string, string)]
