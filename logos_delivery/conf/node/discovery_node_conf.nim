## This node's own discovery settings: ports, intervals and what it serves.

{.push raises: [].}

import std/net

export net

type DiscoveryNodeConf* = object
  discv5UdpPort*: Port = Port(9000)
  enrTreeUrl*: string ## DNS discovery from this `enrtree:` URL instead of the network's.
  discv5EnrAutoUpdate*: bool
  kademliaInPlugin*: bool
    ## Kademlia runs in the host's plugin instead of in this process.
  kademliaRandomLookupIntervalSec*: uint32 ## 0: no random lookups.
  kademliaServiceLookupIntervalSec*: uint32 = 60 ## 0: 60 s.
  peerExchange*: bool ## Serve peer exchange.
  peerExchangeNode*: string

{.pop.}
