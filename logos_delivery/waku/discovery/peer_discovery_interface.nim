{.push raises: [].}

## IPeerDiscovery — abstract peer-discovery interface.
##
## Backends (discv5, kad service discovery, external service discovery)
## implement it with `BrokerImplement`; each instance gets its own
## BrokerContext, so multiple backends run isolated side by side.
##
## Peer flow stays internal to the backends: discovered peers are fed to the
## PeerManager by the wrapped entities themselves. The `PeersDiscovered` event
## is an observability hook (logging, user info, metrics); the lookup verbs
## serve on-demand consumers (e.g. the ServicePeersRequest provider).
##
## Criteria keys are opaque, convention-prefixed strings:
##   "service:<serviceId>"      libp2p service id (kad backends)
##   "topic:<pubsubTopic>"      relay shard, e.g. topic:/waku/2/rs/<cluster>/<shard>
##   "cap:<capability>"         node capability
##   ""                         no criteria / random sample

import chronos, results
import brokers/[broker_interface, event_broker, request_broker]

export chronos, results, broker_interface, event_broker, request_broker

const
  ServiceKind* = "service"
    ## Criteria-key kind for a service id; see `DiscoveryBackendInfo.keyKinds`.
  ServiceKeyPrefix* = ServiceKind & ":"

const LogosDeliveryServiceId* = "/logos/delivery"
  ## The service every participating node advertises itself under, so that
  ## nodes of this network can find each other independently of which
  ## protocols they happen to run.

type DiscoveredService* = object
  id*: string ## service id / capability tag
  data*: seq[byte] ## advertised payload, byte-exact (e.g. mix pubkey)

type DiscoveredPeer* = object
  peerId*: string ## base58 peer id
  addrs*: seq[string] ## multiaddr strings
  enr*: string ## discv5 only, lossless ENR passthrough; "" otherwise
  seqNo*: uint64
  services*: seq[DiscoveredService]

type DiscoveryBackendInfo* = object
  id*: string ## "discv5" | "kad" | "kad-ext"
  running*: bool
  keyKinds*: seq[string] ## supported criteria key prefixes, e.g. @["service", ""]
  boundPorts*: seq[uint16] ## e.g. discv5 UDP port after auto-port; empty if n/a

# BrokerInterface derives a proc from each broker's verb, so a Capitalized
# verb collides with the broker type and the naming warning cannot be
# silenced the way RequestBroker suggests.
{.push warning[User]: off.}
BrokerInterface(IPeerDiscovery):
  EventBroker:
    # Observability hook — peers already reached the PeerManager internally.
    type PeersDiscovered* = object
      origin*: string ## backend id
      key*: string ## criteria that produced them; "" for background/random
      peers*: seq[DiscoveredPeer]

  RequestBroker:
    proc backendInfo(): Future[Result[DiscoveryBackendInfo, string]] {.async.}

  RequestBroker:
    proc startDiscovery(): Future[Result[void, string]] {.async.}

  RequestBroker:
    proc stopDiscovery(): Future[Result[void, string]] {.async.}

  RequestBroker:
    # One-shot pull for a criteria key; limit <= 0 lets the backend decide.
    # (WakuKademlia: lookupServicePeers; libp2p-module: discoLookup)
    proc lookupServicePeers(
      key: string, limit: int
    ): Future[Result[seq[DiscoveredPeer], string]] {.async.}

  RequestBroker:
    # Unfiltered random sample of the backend's peer space.
    # (libp2p ServiceDiscovery: lookupRandom; libp2p-module: discoRandomLookup)
    proc lookupRandom(): Future[Result[seq[DiscoveredPeer], string]] {.async.}

  RequestBroker:
    # Make this node findable under `key`. `data` is the advertised payload,
    # opaque bytes. What is published, and under whose identity, is the
    # backend's business: the in-process host lets libp2p sign a record from
    # this node's switch; the plugin host signs one itself (its switch is not
    # this node); discv5 mutates our ENR for topic: keys.
    # `extraServices` are further services listed in the same record. The record
    # is registered and found under `key` only; a reader of it sees them all.
    # The mix key is one of them (`/mix/1.0.0`), because `data` has no room for it.
    # libp2p limits the data of each service to `MaxServiceDataSize` and the signed
    # record to `MaxXPRSize`. Only the Kademlia backends publish them, and discv5
    # ignores them.
    # (WakuKademlia: addServiceToAdvertise; libp2p-module: discoStartAdvertising)
    proc startAdvertising(
      key: string, data: seq[byte], extraServices: seq[DiscoveredService]
    ): Future[Result[void, string]] {.async.}

  RequestBroker:
    # (WakuKademlia: removeServiceToAdvertise; libp2p-module: discoStopAdvertising)
    proc stopAdvertising(key: string): Future[Result[void, string]] {.async.}

  RequestBroker:
    # Track/pre-warm a key so later lookups are fast.
    # (libp2p ServiceDiscovery / libp2p-module: registerInterest;
    #  WakuKademlia: addServiceToDiscover)
    proc registerInterest(key: string): Future[Result[void, string]] {.async.}

  RequestBroker:
    proc unregisterInterest(key: string): Future[Result[void, string]] {.async.}

  RequestBroker:
    # Runtime bootstrap injection; entries are backend-native strings
    # (ENR URIs for discv5, full multiaddrs with /p2p/ for kad).
    proc addBootstrapEntries(
      entries: seq[string]
    ): Future[Result[void, string]] {.async.}

proc startDiscoveryCancellable*(
    discovery: IPeerDiscovery
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## Runs `startDiscovery` while propagating caller `CancelledError`.
  # TODO: workaround nim-brokers BrokerInterface swallows CancelledError.
  let fut = discovery.startDiscovery()
  try:
    await fut.join()
  except CancelledError as exc:
    await noCancel fut.cancelAndWait()
    raise exc
  return fut.value()

{.pop.}
