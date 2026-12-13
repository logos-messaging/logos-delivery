{.used.}

import results, testutils/unittests
import logos_delivery/conf/conf, logos_delivery/conf/adaptors/messaging_adaptor
from logos_delivery/api/conf/messaging_conf import MessagingClientConf
from logos_delivery/waku/factory/waku_conf import WakuConf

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
      net.discovery.rendezvous == Opt.some(false)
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
      net.rln.required
      net.rln.enabled.isNone()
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

  test "store sync without store is ignored, as the CLI does":
    var protocols = ProtocolsConf.core()
    protocols.store.sync.enabled = true
    check KernelConf.init(NetworkConf(), protocols, NodeConf()).isOk()

  test "a network must not repeat a shard":
    let net = NetworkConf(sharding: ShardingConf.autoSharding(@[1'u16, 1'u16]))
    check KernelConf.init(net, ProtocolsConf.core(), NodeConf()).isErr()

  test "Kademlia in a plugin needs the network's Kademlia":
    let node = NodeConf(discovery: DiscoveryNodeConf(kademliaInPlugin: true))
    check KernelConf.init(NetworkConf(), ProtocolsConf.core(), node).isErr()

  test "toWakuConf checks the KernelConf too":
    let node = NodeConf(discovery: DiscoveryNodeConf(kademliaInPlugin: true))
    let k = KernelConf(
      networkConf: NetworkConf(), protocolsConf: ProtocolsConf.core(), nodeConf: node
    )
    check k.toWakuConf().isErr()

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
      conf.storeServiceConf.get().retentionPolicies == @["time:172800"]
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

proc wakuConf(preset: string, protocols: ProtocolsConf): Result[WakuConf, string] =
  let net = ?NetworkConf.preset(preset)
  return KernelConf(networkConf: net, protocolsConf: protocols, nodeConf: NodeConf()).toWakuConf()

suite "Config types - a preset as the CLI expands it":
  test "a network without RLN leaves RLN to a host plugin":
    let net = NetworkConf.preset("logos.dev").valueOr:
      raiseAssert error
    check:
      net.rln.enabled.isNone()
      net.rln.dynamic
      net.rln.epochSizeSec == 1
      net.rln.userMessageLimit == 1
    let conf = wakuConf("logos.dev", ProtocolsConf.core()).valueOr:
      raiseAssert error
    check:
      conf.rlnRelay.isNone()
      conf.rlnEvmConf.isNone()

  test "a network's RLN is for its relay nodes only":
    let conf = wakuConf("twn", ProtocolsConf.edge()).valueOr:
      raiseAssert error
    check:
      conf.rlnRelay.isNone()
      conf.rlnEvmConf.isNone()
      not conf.rendezvous

  test "a relay node of an RLN network runs RLN":
    check wakuConf("twn", ProtocolsConf.core()).isErr() # it needs an eth client

  test "an edge node serves no Rendezvous":
    for preset in ["twn", "status.prod", "status.staging"]:
      let conf = wakuConf(preset, ProtocolsConf.edge()).valueOr:
        raiseAssert error
      check not conf.rendezvous

  test "a core node serves Rendezvous where the network has no Kademlia":
    let conf = wakuConf("status.prod", ProtocolsConf.core()).valueOr:
      raiseAssert error
    check conf.rendezvous

  test "a rotating mix key takes no static mix node":
    var net = NetworkConf.preset("logos.test").valueOr:
      raiseAssert error
    require net.mix.nodes.len > 0
    net.mix.keyRotation = true
    let conf = KernelConf(
      networkConf: net, protocolsConf: ProtocolsConf.all(), nodeConf: NodeConf()
    ).toWakuConf().valueOr:
      raiseAssert error
    check:
      conf.mixConf.get().keyRotation
      conf.mixConf.get().mixnodes.len == 0
