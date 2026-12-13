{.used.}

import results, testutils/unittests
import logos_delivery/conf/conf, logos_delivery/conf/adaptors/messaging_adaptor
from logos_delivery/api/conf/messaging_conf import MessagingClientConf

suite "Config types - network presets":
  test "a preset is a NetworkConf value":
    let net = NetworkConf.preset("logos.dev").valueOr:
      raiseAssert error
    check:
      net.clusterId == 3
      net.sharding.kind == AutoSharding
      net.sharding.shards.len == 8
      net.discovery.kademlia
      net.mix.keyRotation
      net.entryNodes.len > 0

  test "an unknown preset fails":
    check NetworkConf.preset("no.such.net").isErr()

suite "Config types - KernelConf.validate":
  func kernel(net = NetworkConf(), node = NodeConf()): KernelConf =
    KernelConf(
      networkConf: net, protocolsConf: ProtocolsConf(relay: true), nodeConf: node
    )

  test "defaults are valid":
    check kernel().validate().isOk()

  test "a subscribed shard must be a network shard":
    let net = NetworkConf(sharding: ShardingConf.autoSharding(numShards = 2))
    let node = NodeConf(subscriptions: SubscriptionsConf(shards: @[5'u16]))
    check kernel(net, node).validate().isErr()

  test "a network must not repeat a shard":
    let net = NetworkConf(sharding: ShardingConf.autoSharding(@[1'u16, 1'u16]))
    check:
      kernel(net).validate().isErr()
      kernel(net).toWakuConf().isErr()

  test "extip needs an address":
    let node = NodeConf(transport: TransportConf(nat: NatExtIp))
    check kernel(node = node).validate().isErr()

suite "Config types - messaging":
  test "messaging conf from MessagingClientConf":
    let m = MessagingClientConf(
      reliabilityEnabled: Opt.some(true),
      anonymityLevel: Opt.some(AnonymityLevel.Required),
    ).toMessagingConf()
    check:
      m.reliability
      m.anonymityLevel == AnonymityLevel.Required
      m.backfill == MessagingConf().backfill
