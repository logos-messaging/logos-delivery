## What is this node's own: identity, transport, storage, credentials, log.

{.push raises: [].}

import std/net, results, libp2p/crypto/crypto
import logos_delivery/waku/persistency/persistency
from logos_delivery/waku/factory/waku_conf import WebSocketSecureConf
from logos_delivery/waku/node/waku_metrics import MetricsServerConf
from rest/rest_server_conf import RestServerConf
import
  ./[
    transport_conf, peer_manager_conf, subscriptions_conf, archive_conf,
    discovery_node_conf, rln_conf, log_conf,
  ]

export
  net, crypto, WebSocketSecureConf, MetricsServerConf, RestServerConf, transport_conf,
  peer_manager_conf, subscriptions_conf, archive_conf, discovery_node_conf, rln_conf,
  log_conf

type NodeConf* = object
  nodeKey*: Opt[PrivateKey] ## Unset: a new identity.
  transport*: TransportConf
  peerManager*: PeerManagerConf
  subscriptions*: SubscriptionsConf
  archive*: ArchiveConf
  rateLimits*: seq[string]
  discovery*: DiscoveryNodeConf
  rln*: RlnConf
  storagePath*: string = DefaultStoragePath
  rest*: Opt[RestServerConf] ## Unset: no REST server.
  metrics*: Opt[MetricsServerConf] ## Unset: no metrics server.
  log*: LogConf

{.pop.}
