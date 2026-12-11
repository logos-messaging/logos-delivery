{.used.}

import results, testutils/unittests
import logos_delivery/conf/conf, logos_delivery/api/conf/messaging_conf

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

suite "Config types - network presets":
  test "a preset is a NetworkConf value":
    let net = NetworkConf.preset("logos.dev").valueOr:
      raiseAssert error
    check:
      net.clusterId == 3
      net.sharding.kind == AutoSharding
      net.sharding.shards.len == 8
      net.discovery.kademlia
      not net.discovery.rendezvous
      net.mix.keyRotation
      net.mix.nodes.len == 0 # a rotating node takes mix keys from discovery
      not net.rln.validation
      net.entryNodes.len > 0
      net.storeNodes.len > 0

  test "a caller may edit a preset":
    var net = NetworkConf.preset("twn").valueOr:
      raiseAssert error
    net.discovery.discv5 = false
    check:
      net.rln.enabled == Opt.some(true)
      not net.discovery.discv5

  test "an unknown preset fails":
    check NetworkConf.preset("no.such.net").isErr()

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

suite "Config types - adaptors":
  test "a KernelConf builds a WakuConf":
    let net = NetworkConf.preset("logos.test").valueOr:
      raiseAssert error
    let kernel = KernelConf.init(net, ProtocolsConf.storeNode(), NodeConf()).valueOr:
      raiseAssert error
    let conf = kernel.toWakuConf().valueOr:
      raiseAssert error
    check:
      conf.clusterId == 2
      conf.relay
      conf.storeServiceConf.isSome()
      conf.storeServiceConf.get().storeSyncConf.isSome()
      conf.mixConf.isNone()

  test "messaging conf from MessagingClientConf":
    let m = MessagingClientConf(
      reliabilityEnabled: Opt.some(true),
      anonymityLevel: Opt.some(AnonymityLevel.Required),
    ).toMessagingConf()
    check:
      m.reliability
      m.anonymityLevel == AnonymityLevel.Required
      m.backfill == MessagingConf().backfill
