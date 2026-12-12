## Flags of a `KernelConfCLI` that the resolved `KernelConf` ignores, because
## the feature they configure is off.

{.push raises: [].}

import std/[sequtils], results, chronicles, stint
import tools/confutils/cli_args, ../kernel_conf, ./[waku_conf_adaptor]

func ignoredFlagWarnings*(
    n: KernelConfCLI, defaults: KernelConfCLI, k: KernelConf
): seq[string] =
  ## Flags that differ from `defaults` while the feature they configure is off
  ## in `k`, the effective config (CLI, mode and preset applied).
  template changed(field: untyped): bool =
    n.field != defaults.field

  let
    (p, net, t) = (k.protocolsConf, k.networkConf, k.nodeConf.transport)
    store = p.store.enabled
    storeSync = store and p.store.sync.enabled
    filter = p.filter.enabled
    rest = k.nodeConf.rest.enabled
    metrics = k.nodeConf.metrics.enabled
    discv5 = net.discovery.discv5
    webSocket = t.websocket.enabled or t.websocket.secure
    webSocketSecure = t.websocket.secure
    quic = t.quic
    mix = p.mix.enabled
    kad = net.discovery.kademlia
    kadParent = "enable-kad-discovery or --plugin-kad-discovery"
    rln =
      k.rlnEnabled().get(false) and
      (net.rln.ethContractAddress != "" or k.nodeConf.rln.credPath != "")

  # (flag, parent flag, parent enabled, flag set)
  let dependentFlags = [
    (
      "store-message-retention-policy",
      "store",
      store,
      changed(storeMessageRetentionPolicy),
    ),
    ("store-message-db-url", "store", store, changed(storeMessageDbUrl)),
    ("store-message-db-vacuum", "store", store, changed(storeMessageDbVacuum)),
    ("store-message-db-migration", "store", store, changed(storeMessageDbMigration)),
    ("store-max-num-db-connections", "store", store, changed(storeMaxNumDbConnections)),
    ("store-resume", "store", store, changed(storeResume)),
    ("store-sync", "store", store, changed(storeSync)),
    ("store-sync-interval", "store-sync", storeSync, changed(storeSyncInterval)),
    ("store-sync-range", "store-sync", storeSync, changed(storeSyncRange)),
    ("store-sync-relay-jitter", "store-sync", storeSync, changed(storeSyncRelayJitter)),
    (
      "filter-subscription-timeout",
      "filter",
      filter,
      changed(filterSubscriptionTimeout),
    ),
    ("filter-max-peers-to-serve", "filter", filter, changed(filterMaxPeersToServe)),
    ("filter-max-criteria", "filter", filter, changed(filterMaxCriteria)),
    ("rest-address", "rest", rest, changed(restAddress)),
    ("rest-port", "rest", rest, changed(restPort)),
    ("rest-relay-cache-capacity", "rest", rest, changed(restRelayCacheCapacity)),
    ("rest-messaging-cache-capacity", "rest", rest, changed(restMessagingCacheCapacity)),
    ("rest-admin", "rest", rest, changed(restAdmin)),
    ("rest-allow-origin", "rest", rest, changed(restAllowOrigin)),
    ("metrics-server-address", "metrics-server", metrics, changed(metricsServerAddress)),
    ("metrics-server-port", "metrics-server", metrics, changed(metricsServerPort)),
    ("discv5-udp-port", "discv5-discovery", discv5, changed(discv5UdpPort)),
    ("discv5-bootstrap-node", "discv5-discovery", discv5, changed(discv5BootstrapNodes)),
    ("discv5-enr-auto-update", "discv5-discovery", discv5, changed(discv5EnrAutoUpdate)),
    ("discv5-table-ip-limit", "discv5-discovery", discv5, changed(discv5TableIpLimit)),
    ("discv5-bucket-ip-limit", "discv5-discovery", discv5, changed(discv5BucketIpLimit)),
    ("discv5-bits-per-hop", "discv5-discovery", discv5, changed(discv5BitsPerHop)),
    ("websocket-port", "websocket-support", webSocket, changed(websocketPort)),
    (
      "websocket-secure-support",
      "websocket-support",
      webSocket,
      changed(websocketSecureSupport),
    ),
    (
      "websocket-secure-key-path",
      "websocket-secure-support",
      webSocketSecure,
      changed(websocketSecureKeyPath),
    ),
    (
      "websocket-secure-cert-path",
      "websocket-secure-support",
      webSocketSecure,
      changed(websocketSecureCertPath),
    ),
    ("quic-port", "quic-support", quic, changed(quicPort)),
    ("mixkey", "mix", mix, changed(mixkey)),
    ("mixnode", "mix", mix, n.mixnodes.len > 0),
    ("mix-allow-all-addresses", "mix", mix, changed(mixAllowAllAddresses)),
    ("mix-key-rotation", "mix", mix, changed(mixKeyRotation)),
    ("kad-bootstrap-node", kadParent, kad, changed(kadBootstrapNodes)),
    ("kad-random-lookup-interval", kadParent, kad, changed(kadRandomLookupIntervalSec)),
    (
      "kad-service-lookup-interval",
      kadParent,
      kad,
      changed(kadServiceLookupIntervalSec),
    ),
    ("rln-relay-cred-path", "rln-relay", rln, changed(rlnRelayCredPath)),
    ("rln-relay-cred-password", "rln-relay", rln, changed(rlnRelayCredPassword)),
    (
      "rln-relay-eth-client-address",
      "rln-relay",
      rln,
      n.ethClientUrls.mapIt(string(it)) != defaults.ethClientUrls.mapIt(string(it)),
    ),
    (
      "rln-relay-eth-contract-address",
      "rln-relay",
      rln,
      changed(rlnRelayEthContractAddress),
    ),
    ("rln-relay-chain-id", "rln-relay", rln, changed(rlnRelayChainId)),
    (
      "rln-relay-user-message-limit",
      "rln-relay",
      rln,
      changed(rlnRelayUserMessageLimit),
    ),
    ("rln-relay-epoch-sec", "rln-relay", rln, changed(rlnEpochSizeSec)),
    ("rln-relay-membership-index", "rln-relay", rln, changed(rlnRelayCredIndex)),
  ]

  var warnings: seq[string]
  for (flag, parent, parentEnabled, isSet) in dependentFlags:
    if isSet and not parentEnabled:
      warnings.add("--" & flag & " is ignored: --" & parent & " is not enabled")
  return warnings

proc logConfigWarnings*(n: KernelConfCLI, k: KernelConf) =
  let defaults = defaultKernelConf(ModeProtocolFlags()).valueOr:
    return
  for msg in ignoredFlagWarnings(n, defaults, k):
    warn "configuration flag ignored", detail = msg

{.pop.}
