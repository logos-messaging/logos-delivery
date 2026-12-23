{.used.}

## The named protocol sets of `ProtocolsConf`.

import results, testutils/unittests
import
  tools/confutils/node_app_conf,
  logos_delivery/api/conf/modes,
  logos_delivery/conf/kernel_conf,
  logos_delivery/api/conf/kernel_conf_from_flat

func services(p: ProtocolsConf): (bool, bool, bool, bool, bool) =
  return
    (p.relay, p.lightpush.enabled, p.filter.enabled, p.store.enabled, p.mix.enabled)

suite "ProtocolsConf - named sets":
  test "an edge node serves nothing":
    check ProtocolsConf.edge().services() == (false, false, false, false, false)

  test "a core node serves relay, lightpush and filter":
    let core = ProtocolsConf.core()
    check:
      core.services() == (true, true, true, false, false)
      core.lightpushService()

  test "a store node is a core node that serves store":
    check ProtocolsConf.storeNode().services() == (true, true, true, true, false)

  test "a store node syncs its store, with the CLI's defaults":
    var cli = defaultKernelConf().expect("the default flags")
    cli.store = Opt.some(true)
    cli.storeSync = true
    let mapped = KernelConf.init(cli).expect("the mapped config").protocolsConf
    check:
      mapped.store.sync.isSome()
      ProtocolsConf.core().store.sync.isNone()
      ProtocolsConf.storeNode().store.sync == mapped.store.sync
      ProtocolsConf.all().store.sync == mapped.store.sync

  test "all runs every service, mix too":
    check ProtocolsConf.all().services() == (true, true, true, true, true)

  test "a mode gives the set and peer-exchange default the CLI mapping gives for it":
    for mode in LogosDeliveryMode:
      var cli = defaultKernelConf(ModeProtocolFlags()).expect("the default flags")
      cli.applyMode(mode)
      let mapped = KernelConf.init(cli).expect("the mapped config")
      let built = KernelConf(protocolsConf: ProtocolsConf.init(mode))
      check:
        built.protocolsConf.services() == mapped.protocolsConf.services()
        built.nodeConf.discovery.peerExchange == mapped.nodeConf.discovery.peerExchange

  test "every named set validates on an auto-sharded network, and storeNode needs a shard":
    let net = NetworkConf(sharding: ShardingConf.autoSharding(numShards = 1))
    for p in [
      ProtocolsConf.edge(),
      ProtocolsConf.core(),
      ProtocolsConf.storeNode(),
      ProtocolsConf.all(),
    ]:
      check KernelConf(networkConf: net, protocolsConf: p).validate().isOk()
    check KernelConf(protocolsConf: ProtocolsConf.storeNode()).validate().isErr()
