## What is this node's own: identity, transport, storage, credentials, log.

{.push raises: [].}

import std/net, results, libp2p/crypto/crypto
import
  logos_delivery/waku/persistency/persistency,
  logos_delivery/waku/common/rate_limit/setting
from logos_delivery/waku/factory/waku_conf import WebSocketSecureConf
from logos_delivery/waku/factory/waku_conf_parts import nodeKey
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

proc rateLimit*(self: NodeConf): Result[ProtocolRateLimitSettings, string] =
  let settings = ProtocolRateLimitSettings.parse(withDefaultRateLimits(self.rateLimits)).valueOr:
    return err("Invalid rate limits settings: " & $error)
  return ok(settings)

proc ensureNodeKey*(self: var NodeConf, rng: crypto.Rng): Result[void, string] =
  ## Fills an unset node key with a new identity.
  let key = nodeKey(self.nodeKey, rng).valueOr:
    return err("could not get the node key: " & error)
  key.getPublicKey().isOkOr:
    return err("nodekey param is invalid")
  self.nodeKey = Opt.some(key)
  return ok()

{.pop.}
