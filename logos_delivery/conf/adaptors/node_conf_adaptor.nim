## The `KernelConfCLI` of the CLI and of the library JSON to a `KernelConf`. The
## network preset is expanded here: a set flag wins, and the preset's lists
## follow the node's own.

{.push raises: [].}

import results
import
  logos_delivery/waku/factory/waku_conf,
  tools/confutils/cli_args,
  ../kernel_conf,
  ./waku_conf_adaptor
import ./[cli_network_adaptor, cli_node_adaptor, flag_warnings]

export flag_warnings

func toProtocolsConf(n: KernelConfCLI): ProtocolsConf =
  ProtocolsConf(
    relay: n.relay.get(false),
    lightpush:
      LightpushConf(enabled: n.lightpush.get(false), lightpushNode: n.lightpushnode),
    filter: FilterConf(
      enabled: n.filter.get(false),
      subscriptionTimeoutSec: n.filterSubscriptionTimeout,
      maxPeersToServe: n.filterMaxPeersToServe,
      maxCriteria: n.filterMaxCriteria,
      filterNode: n.filternode,
    ),
    store: StoreConf(
      enabled: n.store.get(false),
      configuredStoreNodesOnly: n.configuredStoreNodesOnly,
      sync: kernel_conf.StoreSyncConf(
        enabled: n.storeSync,
        intervalSec: n.storeSyncInterval,
        rangeSec: n.storeSyncRange,
        relayJitterSec: n.storeSyncRelayJitter,
      ),
      resume: n.storeResume,
      storeNode: n.storenode,
    ),
    mix: kernel_conf.MixConf(
      enabled: n.mix.get(false),
      mixKey: n.mixkey,
      allowAllAddresses: n.mixAllowAllAddresses,
      rlnRegistryId: n.mixRlnRegistryId,
    ),
  )

proc toKernelConf*(n: KernelConfCLI): Result[KernelConf, string] =
  let preset = toNetworkPresetConf(n.preset, n.clusterId).valueOr:
    return err("Error determining cluster from preset: " & $error)
  return ok(
    KernelConf(
      networkConf: ?n.toNetworkConf(preset),
      protocolsConf: n.toProtocolsConf(),
      nodeConf: ?n.toNodeConf(),
    )
  )

proc resolveKernelConf*(n: KernelConfCLI): Result[KernelConf, string] =
  ## The `KernelConf` of `n`, warning about each flag it ignores.
  let k = n.toKernelConf().valueOr:
    return err("invalid kernel config: " & error)
  logConfigWarnings(n, k)
  return ok(k)

proc toWakuConf*(n: KernelConfCLI): Result[WakuConf, string] =
  return (?n.resolveKernelConf()).toWakuConf()

{.pop.}
