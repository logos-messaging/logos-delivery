{.used.}

import std/strutils, testutils/unittests, results
import logos_delivery/conf/conf
import
  logos_delivery/waku/common/utils/parse_size_units,
  logos_delivery/waku/factory/preset_registry,
  logos_delivery/waku/node/peer_manager/peer_manager,
  logos_delivery/waku/waku_core/message/default_values,
  tools/confutils/entry_nodes

suite "KernelConf - checks":
  test "a subscribed shard must be a network shard":
    let k = KernelConf(
      networkConf: NetworkConf(sharding: ShardingConf.autoSharding(numShards = 2)),
      nodeConf: NodeConf(subscriptions: SubscriptionsConf(shards: @[5'u16])),
    )
    check k.validate().isErr()

  test "the network may not repeat a shard":
    let k = KernelConf(
      networkConf: NetworkConf(
        sharding: ShardingConf.autoSharding(numShards = 2, shards = @[1'u16, 1'u16])
      )
    )
    check k.validate().isErr()

  test "a default KernelConf is valid":
    check KernelConf().validate().isOk()

  test "ext-multiaddr-only needs external multiaddresses":
    var k = KernelConf()
    k.nodeConf.transport.extMultiAddrsOnly = true
    check k.validate().isErr()

  test "ext-multiaddr-only refuses a zero port":
    var k = KernelConf()
    k.nodeConf.transport.extMultiAddrsOnly = true
    k.nodeConf.transport.extMultiAddrs = @["/ip4/203.0.113.9/tcp/0"]
    check k.validate().isErr()

  test "extra-listen-shard needs auto-sharding":
    var k = KernelConf()
    k.networkConf.sharding = ShardingConf(kind: StaticSharding)
    k.networkConf.extraListenShards = @[1'u16]
    check k.validate().isErr()

  test "an empty entry node fails":
    var k = KernelConf()
    k.networkConf.entryNodes = @[" "]
    check k.validate().isErr()

  test "blank optional string fields fail":
    var k = KernelConf()
    k.nodeConf.transport.dns4DomainName = " "
    check "dns4-domain-name" in k.validate().errorOr("")

    k = KernelConf()
    k.protocolsConf.filter.filterNode = " "
    check "filternode" in k.validate().errorOr("")

    k = KernelConf()
    k.networkConf.rln.enabled = Opt.some(true)
    k.nodeConf.rln.credPassword = " "
    check:
      "rln-relay-cred-password" in k.validate().errorOr("")
      "only whitespace" in k.validate().errorOr("")

  test "a blank RLN credential is ignored while RLN is off":
    var k = KernelConf()
    k.nodeConf.rln.credPassword = " "
    check k.validate().isOk()

  test "a malformed relay-service-ratio fails":
    for ratio in ["60:30", "60", "abc", "inf:0", "nan:100"]:
      var k = KernelConf()
      k.nodeConf.peerManager.relayServiceRatio = ratio
      check "relay-service-ratio" in k.validate().errorOr("")

  test "a relay node cannot turn off RLN on a contract-backed RLN network":
    var k = KernelConf(networkConf: NetworkConf.init(preset = "twn").get())
    k.protocolsConf.relay = true
    k.networkConf.rln.enabled = Opt.some(false)
    check "mandates RLN relay" in k.validate().errorOr("")

  test "an RLN epoch of zero seconds fails on a contract-backed network":
    var k = KernelConf(networkConf: NetworkConf.init(preset = "twn").get())
    k.protocolsConf.relay = true
    k.networkConf.rln.epochSizeSec = 0
    check "epoch size" in k.validate().errorOr("")

  test "a max message size whose read limit would overflow an int fails":
    var k = KernelConf()
    k.networkConf.maxMessageSizeBytes = uint64.high
    check "max message size out of range" in k.validate().errorOr("")

  test "the largest max message size whose read limit fits an int is valid":
    var k = KernelConf()
    k.networkConf.maxMessageSizeBytes =
      uint64(int.high - DefaultSafetyBufferProtocolOverhead)
    check k.validate().isOk()

procSuite "KernelConf - circuit relay hop":
  proc hopError(hop: CircuitRelayHopConf, relay = true): string =
    var k = KernelConf(protocolsConf: ProtocolsConf(relay: relay))
    k.nodeConf.transport.circuitRelayHop = hop
    return k.validate().errorOr("")

  test "a relay node serves hop by default, and only a relay node serves it":
    var k = KernelConf()
    check not k.circuitRelayHopEnabled()
    k.protocolsConf.relay = true
    check k.circuitRelayHopEnabled()
    k.nodeConf.transport.circuitRelayHop.enabled = false
    check not k.circuitRelayHopEnabled()

  test "a hop limit that is out of range fails while the node serves hop":
    for (hop, flag) in [
      (CircuitRelayHopConf(reservationTtlSec: 89), "reservation-ttl"),
      (CircuitRelayHopConf(reservationTtlSec: 86401), "reservation-ttl"),
      (CircuitRelayHopConf(limitDurationSec: 0), "limit-duration"),
      (CircuitRelayHopConf(limitDataBytes: 0), "limit-data"),
      (CircuitRelayHopConf(maxCircuits: 0), "max-circuits must"),
      (CircuitRelayHopConf(maxCircuits: int.high), "max-circuits must"),
      (CircuitRelayHopConf(maxCircuitsPerPeer: Opt.some(0)), "max-circuits-per-peer"),
      (CircuitRelayHopConf(maxCircuitsPerPeer: Opt.some(129)), "cannot exceed"),
    ]:
      checkpoint flag
      var disabled = hop
      disabled.enabled = false
      check:
        flag in hopError(hop)
        hopError(hop, relay = false) == ""
        hopError(disabled) == ""

  test "the limits of the hop ranges are valid":
    for hop in [
      CircuitRelayHopConf(reservationTtlSec: 90),
      CircuitRelayHopConf(reservationTtlSec: 86400),
      CircuitRelayHopConf(maxCircuits: 1),
      CircuitRelayHopConf(maxCircuitsPerPeer: Opt.some(128)),
    ]:
      check hopError(hop) == ""

  test "a low circuit limit also lowers the default limit of one peer":
    check:
      CircuitRelayHopConf().circuitsPerPeer() == 16
      CircuitRelayHopConf(maxCircuits: 8).circuitsPerPeer() == 8
      CircuitRelayHopConf(maxCircuitsPerPeer: Opt.some(4)).circuitsPerPeer() == 4

suite "KernelConf - circuit relay client":
  test "a node that serves peers or uses Mix is a relay client by default":
    for protocols in [
      ProtocolsConf(relay: true),
      ProtocolsConf(store: StoreConf(enabled: true)),
      ProtocolsConf(filter: FilterConf(enabled: true)),
      ProtocolsConf(mix: MixConf(enabled: true)),
    ]:
      check KernelConf(protocolsConf: protocols).circuitRelayClientEnabled()

  test "an Edge node that only sends requests is no relay client by default":
    var k = KernelConf(protocolsConf: ProtocolsConf.edge())
    k.nodeConf.discovery.peerExchange = true
    check not k.circuitRelayClientEnabled()
    k.nodeConf.transport.circuitRelayClient = Opt.some(true)
    check k.circuitRelayClientEnabled()

  test "only a relay client needs at least one relay":
    proc clientError(client: bool, maxRelays: int): string =
      var k = KernelConf()
      k.nodeConf.transport.circuitRelayClient = Opt.some(client)
      k.nodeConf.transport.circuitRelayMaxRelays = maxRelays
      return k.validate().errorOr("")

    check:
      clientError(true, 1) == ""
      "circuit-relay-max-relays must be between 1 and" in clientError(true, 0)
      "circuit-relay-max-relays must be between 1 and" in clientError(true, high(int))
      clientError(false, 0) == ""

suite "NetworkConf - presets":
  test "twn requires RLN of its relay nodes":
    let net = NetworkConf.init(preset = "twn").get()
    check:
      net.clusterId == 1
      net.sharding.kind == AutoSharding
      net.sharding.shards.len == 8
      net.rln.required
      net.rln.enabled.isNone()
      not net.mix.enabled
      net.discovery.discv5

  test "logos.dev runs Mix with key rotation and Kademlia":
    let net = NetworkConf.init(preset = "logos.dev").get()
    check:
      net.clusterId == 3
      not net.rln.required
      net.mix.enabled
      net.mix.keyRotation
      net.discovery.kademlia
      not net.discovery.discv5

  test "logos.test runs Mix and Kademlia":
    let net = NetworkConf.init(preset = "logos.test").get()
    check:
      net.clusterId == 2
      net.mix.enabled
      net.discovery.kademlia
      net.discovery.kadBootstrapNodes.len > 0

  test "an alias names the same preset":
    check NetworkConf.init(preset = "logostest").get().clusterId ==
      NetworkConf.init(preset = "logos.test").get().clusterId

  test "an unknown or empty preset fails with a clear error":
    check:
      "no.such.net" in NetworkConf.init(preset = "no.such.net").errorOr("")
      "empty" in NetworkConf.init(preset = "").errorOr("")

  test "a malformed preset entry node fails under Kademlia":
    let bad = NetworkPresetConf(
      maxMessageSize: "1KiB",
      shardingConf: ShardingConf.autoSharding(numShards = 1),
      enableKadDiscovery: true,
      entryNodes: @["not-a-node"],
    )
    check "invalid entry node" in NetworkConf.init(bad).errorOr("")

  test "a preset is a value the caller may edit":
    var net = NetworkConf.init(preset = "logos.test").get()
    net.mix.enabled = false
    check NetworkConf.init(preset = "logos.test").get().mix.enabled

  test "every built-in preset field reaches NetworkConf":
    for name in ["twn", "logos.dev", "logos.test", "status.prod", "status.staging"]:
      let
        preset = lookupPreset(name).get().get()
        net = NetworkConf.init(preset = name).get()
        kadNodes =
          if preset.enableKadDiscovery:
            preset.kadBootstrapNodes & processEntryNodes(preset.entryNodes).get()[2]
          else:
            preset.kadBootstrapNodes
      check:
        net.maxMessageSizeBytes == parseMsgSize(preset.maxMessageSize).get()
        $net.sharding.shards == $preset.shardingConf.shards
        net.extraListenShards == preset.extraListenShards
        net.entryNodes == preset.entryNodes
        net.storeNodes == preset.storeNodes
        net.discovery.rendezvous == preset.rendezvous
        net.discovery.kadBootstrapNodes == kadNodes
        net.rln.validation != preset.rlnDisableValidation
      if preset.rlnRelay:
        check:
          net.rln.ethContractAddress == preset.rlnRelayEthContractAddress
          net.rln.chainId == preset.rlnRelayChainId
          net.rln.epochSizeSec == preset.rlnEpochSizeSec
          net.rln.userMessageLimit == preset.rlnRelayUserMessageLimit

  test "preset fields that differ from the type defaults reach NetworkConf":
    let preset = NetworkPresetConf(
      clusterId: 9,
      maxMessageSize: "1KiB",
      shardingConf: ShardingConf.autoSharding(numShards = 1),
      rlnRelay: true,
      rlnRelayDynamic: false,
      discv5Discovery: false,
      discv5BootstrapNodes: @["enr:-x"],
      enableKadDiscovery: true,
      mix: true,
      mixnodes: lookupPreset("logos.dev").get().get().mixnodes[0 .. 0],
      mixKeyRotation: true,
    )
    let net = NetworkConf.init(preset).get()
    check:
      net.clusterId == 9
      net.rln.required
      not net.rln.dynamic
      not net.discovery.discv5
      net.discovery.discv5BootstrapNodes == @["enr:-x"]
      net.discovery.kademlia
      net.mix.enabled
      net.mix.nodes.len == 1
      net.mix.keyRotation

  test "RLN may be off without a contract, or without relay":
    var k = KernelConf()
    k.protocolsConf.relay = true
    k.networkConf.rln.required = true
    k.networkConf.rln.enabled = Opt.some(false)
    check k.validate().isOk()

    k = KernelConf(networkConf: NetworkConf.init(preset = "twn").get())
    k.protocolsConf.relay = false
    k.networkConf.rln.enabled = Opt.some(false)
    check k.validate().isOk()

  test "type defaults match the kernel constants":
    check:
      PeerManagerConf().colocationLimit == DefaultColocationLimit
