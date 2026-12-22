{.push raises: [].}

import chronos, results
import stew/byteutils
import
  logos_delivery/waku/waku_core/
    [topics/content_topic, message/message, message/digest, time]

export content_topic, message, digest, results

type
  MessageEnvelope* = object
    contentTopic*: ContentTopic
    payload*: seq[byte]
    ephemeral*: bool
    meta*: seq[byte]
      ## Opaque wire-format marker carried on the underlying WakuMessage.
      ## Higher layers can stamp this so peers can route ingress traffic to
      ## their corresponding layer. Empty by default.

  SendErrorKind* {.pure.} = enum
    ## Why `send` refused a message. A refused message gets no event.
    NotStarted ## The messaging client is not started.
    NotConnected
      ## The node has no connected peer and knows no lightpush peer for the shard
      ## of the message.
    NoShardMapsContentTopic ## The content topic maps to no shard of this node.
    QueueFull ## The node has its maximum of 50 sends with no last event.
    RateLimited ## The rate-limit budget of the epoch is spent, see `retryAfter`.
    TooLarge ## The message, with its RLN proof, exceeds the maximum message size.
    RateLimitNotReady
      ## The rate-limit backend cannot serve sends yet, see `SendAvailability`.

  SendError* = object
    kind*: SendErrorKind
    desc*: string
    retryAfter*: Duration
      ## For `RateLimited`: the time until the next epoch, or 1 s when the RLN
      ## backend does not state the length of its epoch.

  ConnectionStatus* {.pure.} = enum
    Disconnected
    PartiallyConnected
    Connected

  UnavailableReason* {.pure.} = enum
    ## Why the node cannot send or receive.
    NoPeers = "no_peers"
    RateLimitPending = "rate_limit_pending"
      ## The rate-limit backend is getting ready and needs nothing from the user.
    RateLimitActionRequired = "rate_limit_action_required"
      ## The rate-limit backend stays unready until the user does something.
    RateLimitExhausted = "rate_limit_exhausted" ## The budget of the epoch is spent.
    RateLimitFailed = "rate_limit_failed"
      ## The rate-limit backend does not work. It validates no message either.

  RateLimitBudget* = object
    limit*: uint64 ## Messages per epoch.
    remaining*: uint64 ## Messages left in the current epoch.
    resetsAt*: Opt[uint64]
      ## Unix seconds, when `remaining` is `limit` again. None when not known.

  SendAvailability* = object
    reason*: Opt[UnavailableReason] ## None while the node can send.
    detail*: string ## The rate-limit backend's own words. Can be empty.
    budget*: Opt[RateLimitBudget] ## None while nothing limits the sends.

  ReceiveAvailability* = object
    reason*: Opt[UnavailableReason] ## None while the node can receive.
    detail*: string ## As in `SendAvailability`.

  ConnectionState* = object
    ## The connection status, and whether the node can send and receive.
    status*: ConnectionStatus
    send*: SendAvailability
    receive*: ReceiveAvailability

  MessageSource* {.pure.} = enum
    Live = "live" ## delivered as it was published, over relay or filter
    History = "history" ## recovered from a Store peer, at start or after a gap

  PeerConnInfo* = object ## structured connected-peer info for the api boundary
    peerId*: string
    protocols*: seq[string]
    addresses*: seq[string]

func init*(
    T: typedesc[SendError], kind: SendErrorKind, desc: string, retryAfter = ZeroDuration
): T =
  return T(kind: kind, desc: desc, retryAfter: retryAfter)

func `$`*(error: SendError): string =
  ## The text of the refusal, with its kind in parentheses at the end.
  return error.desc & " (" & $error.kind & ")"

func available*(self: SendAvailability | ReceiveAvailability): bool =
  return self.reason.isNone()

func sameAvailability*(a, b: ConnectionState): bool =
  ## True when `a` and `b` differ in `send.budget` at most.
  return
    a.status == b.status and a.send.reason == b.send.reason and
    a.send.detail == b.send.detail and a.receive == b.receive

proc init*(
    T: type MessageEnvelope,
    contentTopic: ContentTopic,
    payload: seq[byte] | string,
    ephemeral: bool = false,
    meta: seq[byte] = @[],
): MessageEnvelope =
  when payload is seq[byte]:
    MessageEnvelope(
      contentTopic: contentTopic, payload: payload, ephemeral: ephemeral, meta: meta
    )
  else:
    MessageEnvelope(
      contentTopic: contentTopic,
      payload: payload.toBytes(),
      ephemeral: ephemeral,
      meta: meta,
    )

proc toWakuMessage*(envelope: MessageEnvelope, timestamp: Timestamp): WakuMessage =
  ## Convert a MessageEnvelope to a WakuMessage with `timestamp`.
  var wm = WakuMessage(
    contentTopic: envelope.contentTopic,
    payload: envelope.payload,
    ephemeral: envelope.ephemeral,
    meta: envelope.meta,
    timestamp: timestamp,
  )

  ## The send path (attachRlnProof) attaches the proof; its epoch derives from this timestamp.
  return wm

{.pop.}
