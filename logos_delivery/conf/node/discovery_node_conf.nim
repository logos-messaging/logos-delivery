## This node's own discovery settings: ports, intervals and what it serves.

{.push raises: [].}

import std/net, chronos

export net

type DiscoveryNodeConf* = object
  discv5UdpPort*: Port = Port(9000)
  enrTreeUrl*: string ## DNS discovery from this `enrtree:` URL instead of the network's.
  discv5EnrAutoUpdate*: bool
  kademliaInPlugin*: bool
    ## Kademlia runs in the host's plugin instead of in this process.
  kademliaRandomLookupIntervalSec*: uint32 ## 0: no random lookups.
  kademliaServiceLookupIntervalSec*: uint32 = 60 ## 0: 60 s.
  peerExchange*: bool = true ## Serve peer exchange, matching Core and Edge modes.
  peerExchangeNode*: string

const DefaultKadServiceLookupInterval* = chronos.seconds(60)

func lookupIntervals*(
    self: DiscoveryNodeConf
): tuple[random: Duration, service: Duration] =
  ## How long Kademlia waits between two lookups of each kind:
  ## - `random`: a lookup of a random peer id, which keeps the routing table
  ##   filled. `kademliaRandomLookupIntervalSec = 0` turns these lookups off.
  ## - `service`: a lookup of the peers that serve each service this node
  ##   wants, after the first eager rounds. `kademliaServiceLookupIntervalSec = 0`
  ##   keeps `DefaultKadServiceLookupInterval`.
  let service =
    if self.kademliaServiceLookupIntervalSec > 0:
      chronos.seconds(int64(self.kademliaServiceLookupIntervalSec))
    else:
      DefaultKadServiceLookupInterval
  return (
    random: chronos.seconds(int64(self.kademliaRandomLookupIntervalSec)),
    service: service,
  )

{.pop.}
