{.push raises: [].}

import results, libp2p/crypto/crypto
import
  logos_delivery/waku/waku_enr/capabilities,
  logos_delivery/conf/kernel_conf,
  logos_delivery/api/conf/node_lib_conf,
  tools/confutils/node_app_conf

export kernel_conf

proc resolveAll*(k: KernelConf): Result[KernelConf, string] =
  ## `k` as the kernel reads it: validated, with the node key set.
  var conf = k
  conf.nodeConf.ensureNodeKey(crypto.newRng()).isOkOr:
    return err("could not set the node key: " & error)
  conf.validate().isOkOr:
    return err("invalid kernel config: " & error)
  return ok(conf)

proc resolveAll*(n: NodeCliConf): Result[KernelConf, string] =
  let k = KernelConf.init(n).valueOr:
    return err("could not resolve the kernel config: " & error)
  return k.resolveAll()

proc resolveAll*(n: NodeLibConf): Result[KernelConf, string] =
  let k = KernelConf.init(n).valueOr:
    return err("could not resolve the kernel config: " & error)
  return k.resolveAll()

proc withCapabilities*(k: KernelConf, flags: CapabilitiesBitfield): KernelConf =
  ## `k` running the protocols whose capabilities `flags` lists.
  var conf = k
  conf.protocolsConf.relay = flags.supportsCapability(Capabilities.Relay)
  conf.protocolsConf.lightpush.enabled =
    flags.supportsCapability(Capabilities.Lightpush)
  conf.protocolsConf.filter.enabled = flags.supportsCapability(Capabilities.Filter)
  conf.protocolsConf.store.enabled = flags.supportsCapability(Capabilities.Store)
  conf.protocolsConf.store.sync =
    if flags.supportsCapability(Capabilities.Sync):
      Opt.some(StoreSyncConf(rangeSec: 3600, intervalSec: 300, relayJitterSec: 20))
    else:
      Opt.none(StoreSyncConf)
  conf.protocolsConf.mix.enabled = flags.supportsCapability(Capabilities.Mix)
  return conf
