{.push raises: [].}

import chronos
import stew/byteutils
import
  logos_delivery/waku/waku_core/
    [topics/content_topic, message/message, message/digest, time]

export content_topic, message, digest, time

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

  MessageSource* {.pure.} = enum
    Live = "live" ## delivered as it was published, over relay or filter
    History = "history" ## recovered from a Store peer, at start or after a gap

  PeerConnInfo* = object ## structured connected-peer info for the api boundary
    peerId*: string
    protocols*: seq[string]
    addresses*: seq[string]

  TimeRange* = object
    startTime*: Timestamp ## inclusive, nanoseconds from the Unix epoch
    endTime*: Timestamp ## exclusive, nanoseconds from the Unix epoch

  HistoryPosition* = object ## The position of `queryHistory` on one shard.
    timestamp*: Timestamp
    messageHash*: WakuMessageHash
    done*: bool
      ## True once this shard has no more messages in the range.
      ## A shard is marked done only after every row it returned has been delivered.
      ## Single-shard topics return no cursor once finished, so `done` stays unused.
      ## Multi-shard topics (for example presets with `extraListenShards`) need it.
      ## One shard can finish while another still has pages left in the same range.
      ## Skipping done shards avoids redundant queries on every later page.
      ## It also stops a missing cursor on a finished shard from failing later pages.

  HistoryCursor* = object ## Returned by `queryHistory`. Pass it back for the next page.
    positions*: seq[HistoryPosition] ## One for each shard of the content topic.

  HistoryMessage* = object
    messageHash*: WakuMessageHash
    message*: WakuMessage

  HistoryPage* = object
    messages*: seq[HistoryMessage] ## oldest first
    cursor*: Opt[HistoryCursor] ## set when the range may have more messages

func init*(
    T: typedesc[SendError], kind: SendErrorKind, desc: string, retryAfter = ZeroDuration
): T =
  return T(kind: kind, desc: desc, retryAfter: retryAfter)

func `$`*(error: SendError): string =
  ## The text of the refusal, with its kind in parentheses at the end.
  return error.desc & " (" & $error.kind & ")"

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
