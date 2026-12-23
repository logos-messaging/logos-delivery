## What is this node's own: identity, transport, storage, credentials, log.

{.push raises: [].}

import std/net, chronicles, results, libp2p/crypto/crypto
import
  logos_delivery/waku/persistency/persistency,
  logos_delivery/waku/common/rate_limit/setting
from logos_delivery/waku/node/waku_metrics import MetricsServerConf
from rest/rest_server_conf import RestServerConf
import
  ./[
    transport_conf, peer_manager_conf, subscriptions_conf, archive_conf,
    discovery_node_conf, rln_conf, log_conf,
  ]

export
  net, crypto, MetricsServerConf, RestServerConf, transport_conf, peer_manager_conf,
  subscriptions_conf, archive_conf, discovery_node_conf, rln_conf, log_conf

logScope:
  topics = "waku conf"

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
  if self.nodeKey.isNone():
    notice "No node key provided, generated a new one; identity will not persist across restarts"
    let generated = crypto.PrivateKey.random(Secp256k1, rng).valueOr:
      return err("could not generate a node key: " & $error)
    self.nodeKey = Opt.some(generated)
  let key = self.nodeKey.get()
  key.getPublicKey().isOkOr:
    return err("nodekey param is invalid")
  if key.scheme != PKScheme.Secp256k1:
    return err("the node key must be a Secp256k1 key, got: " & $key.scheme)
  return ok()

{.pop.}
