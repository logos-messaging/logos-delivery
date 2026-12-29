{.push raises: [].}

## Node-state getter brokers.
##
## Discovery backends (and other loosely-coupled components) resolve node
## state through these instead of constructor injection, so their wiring does
## not depend on initialization order. Providers are installed by the `Waku`
## factory object as each piece of state becomes available.
##
## Sync brokers: these are plain state reads, no suspension needed.
##
## In-process, single-thread lane only — several getters return `ref` types
## (Switch, PeerManager); this pattern is deliberately NOT extended to the
## FFI/MT lanes.

import chronos, results
import libp2p/[multiaddress, switch, peerinfo, crypto/crypto]
import brokers/request_broker
import
  logos_delivery/waku/waku_core,
  logos_delivery/waku/waku_enr,
  logos_delivery/waku/node/peer_manager/peer_manager

export request_broker

RequestBroker(sync):
  proc GetNodeSwitch(): Result[Switch, string]

RequestBroker(sync):
  proc GetNodePeerManager(): Result[PeerManager, string]

RequestBroker(sync):
  # The switch's own PeerInfo: peer id, announced addresses, private key.
  # (The external discovery backend signs this node's records with it.)
  proc GetNodePeerInfo(): Result[PeerInfo, string]

RequestBroker(sync):
  # The addresses that the node `peerId` publishes in its records.
  # They leave out addresses that no peer can dial, and false relay routes.
  # The answer is an error when this context belongs to another node.
  proc GetNodeDiscoveryAddresses(peerId: PeerId): Result[seq[MultiAddress], string]

RequestBroker(sync):
  # The node's current ENR (final after setupNode; refreshed on updateEnr).
  proc GetNodeEnr(): Result[enr.Record, string]

RequestBroker(sync):
  # The node's libp2p private key (discv5 signs its ENR with it).
  proc GetNodeKey(): Result[crypto.PrivateKey, string]

type DiscoveryRequirements* = object
  ## What a host must set up before starting the node: whether service
  ## discovery is expected from an external plugin, and the DHT bootstrap
  ## peers (/p2p/ multiaddrs) resolved from the node's configuration.
  isExternalServiceDiscoveryProvided*: bool
  bootstrapNodes*: seq[string]

RequestBroker(sync):
  proc GetDiscoveryRequirements(): Result[DiscoveryRequirements, string]

RequestBroker(sync):
  # DNS-discovery (or otherwise dynamically obtained) bootstrap peers;
  # empty until retrieval succeeded.
  proc GetDynamicBootstrapNodes(): Result[seq[RemotePeerInfo], string]
