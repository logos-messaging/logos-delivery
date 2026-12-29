import brokers/event_broker

export event_broker

type NodeErrorKind* {.pure.} = enum
  ## More peers share one IP than the IP colocation limit allows; the oldest
  ## of them are disconnected.
  IpColocationLimitExceeded
  ## A pause could not disconnect the node after its delay. It still dials no
  ## peer and runs no filter subscription, until `resume`.
  PauseFailed

# Errors the node reports to the application. A new error is a new
# `NodeErrorKind`, so apps listen to one event for all of them.
EventBroker:
  type EventNodeError* = object
    kind*: NodeErrorKind
    message*: string
    details*: seq[(string, string)]
