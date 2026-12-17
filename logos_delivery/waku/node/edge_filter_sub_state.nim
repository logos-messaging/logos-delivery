{.push raises: [].}

import std/[sets, tables]
import chronos, libp2p/peerid
import ../waku_core, ./health_monitor/topic_health

type EdgeFilterSubState* = object
  peers*: seq[RemotePeerInfo]
  pending*: seq[Future[void]]
  pendingPeers*: HashSet[PeerId]
  failedPeers*: Table[PeerId, Moment]
    ## Peers that failed a filter RPC or liveness ping on this shard, mapped to
    ## the failure time.
    ## Deprioritized behind healthy peers for `edgeFilterFailedPeerTtl`, cleared on
    ## a successful subscribe for this shard, pruned on expiry or peer-store
    ## eviction, and cleared on `stopEdgeFilterLoops`.
  currentHealth*: TopicHealth
  staticFilterPeerTries*: int
    ## The number of failed tries to filter-subscribe through the configured
    ## filter peer, for the shard that is the key of this state in
    ## `edgeFilterSubStates`. Each tick of `edgeFilterConnectionLoop` that finds
    ## that shard with fewer than `HealthyThreshold` peers resets it, and so
    ## does `stopEdgeFilterLoops`.

{.pop.}
