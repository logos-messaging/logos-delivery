import brokers/event_broker
import libp2p/switch

type WakuPeerEventKind* {.pure.} = enum
  EventConnected
  EventDisconnected
  EventIdentified
  EventMetadataUpdated

EventBroker:
  type WakuPeerEvent* = object
    peerId*: PeerId
    kind*: WakuPeerEventKind

# More peers share one IP than the IP colocation limit allows; the oldest of
# them are disconnected.
EventBroker:
  type EventIpColocationLimitExceeded* = object
    ip*: string
    peersBehindIp*: int
    colocationLimit*: int
    prunedPeers*: seq[PeerId]
