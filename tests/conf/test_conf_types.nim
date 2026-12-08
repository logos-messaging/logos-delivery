{.used.}

import results, testutils/unittests
import logos_delivery/conf/conf

suite "Config types - protocol sets":
  test "edge runs no service":
    check ProtocolsConf.edge() == ProtocolsConf()

  test "each set adds to the one below":
    let core = ProtocolsConf.core()
    check:
      core.relay and core.lightpush.enabled and core.filter.enabled
      not core.store.enabled and not core.mix.enabled

    let withStore = ProtocolsConf.storeNode()
    check:
      withStore.relay and withStore.store.enabled and withStore.store.sync.enabled
      not withStore.mix.enabled
      ProtocolsConf.all().mix.enabled

  test "init(mode) maps a mode to its set":
    check:
      ProtocolsConf.init(LogosDeliveryMode.Edge) == ProtocolsConf.edge()
      ProtocolsConf.init(LogosDeliveryMode.Core) == ProtocolsConf.core()

suite "Config types - KernelConf.init":
  test "defaults are valid":
    check KernelConf.init(NetworkConf(), ProtocolsConf.core(), NodeConf()).isOk()

  test "a subscribed shard must be a network shard":
    let net = NetworkConf(sharding: ShardingConf.autoSharding(numShards = 2))
    let node = NodeConf(subscriptions: SubscriptionsConf(shards: @[5'u16]))
    check KernelConf.init(net, ProtocolsConf.core(), node).isErr()

  test "extip needs an address":
    let node = NodeConf(transport: TransportConf(nat: NatExtIp))
    check KernelConf.init(NetworkConf(), ProtocolsConf.core(), node).isErr()

  test "store sync needs store":
    var protocols = ProtocolsConf.core()
    protocols.store.sync.enabled = true
    check KernelConf.init(NetworkConf(), protocols, NodeConf()).isErr()
