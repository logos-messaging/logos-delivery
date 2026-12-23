{.used.}

## `KernelConf` as the kernel validates it, and the values it derives: from the CLI and
## library flags (`FlatKernelConf`), where a network preset is expanded, or from a `KernelConf`.

import
  libp2p/crypto/[crypto, secp],
  libp2p/crypto/curve25519,
  libp2p/multiaddress,
  nimcrypto/utils,
  chronos/timer,
  std/[net, random, sequtils, strutils],
  results,
  testutils/unittests
import
  tools/confutils/node_app_conf,
  logos_delivery/waku/factory/[networks_config, preset_registry],
  logos_delivery/waku/waku_mix,
  logos_delivery/waku/waku_enr/capabilities,
  logos_delivery/waku/common/rate_limit/setting,
  logos_delivery/waku/common/utils/parse_size_units,
  logos_delivery/waku/waku_core/message/default_values,
  logos_delivery/conf/kernel_conf,
  logos_delivery/conf/network/network_conf,
  logos_delivery/api/conf/kernel_conf_from_flat
import ../testlib/resolved_conf

const EthClientUrl = EthRpcUrl("https://my_eth_rpc_url/")

proc cliConf(preset = ""): FlatKernelConf =
  ## The flags' defaults, with no protocol flag set, as a library caller gets.
  var n = defaultKernelConf(ModeProtocolFlags()).expect("the default flags")
  n.preset = preset
  return n

proc build(n: FlatKernelConf): KernelConf =
  return n.resolveAll().valueOr:
    raiseAssert "Conf build failed: " & error

proc build(k: KernelConf): KernelConf =
  return k.resolveAll().valueOr:
    raiseAssert "Conf build failed: " & error

suite "Waku Conf - build with cluster conf":
  test "ext-multiaddr-only fails conf build without ext-multiaddrs":
    var k = KernelConf.init(cliConf()).get()
    k.nodeConf.transport.extMultiAddrsOnly = true
    check k.resolveAll().isErr()

  test "ext-multiaddr-only fails conf build on a zero port":
    var k = KernelConf.init(cliConf()).get()
    k.nodeConf.transport.extMultiAddrsOnly = true
    k.nodeConf.transport.extMultiAddrs = @["/ip4/203.0.113.9/tcp/0"]
    check k.resolveAll().isErr()

  test "Cluster Conf is passed and relay is enabled":
    ## Setup
    let networkPresetConf = NetworkPresetConf.TheWakuNetworkConf()
    var n = cliConf("twn")
    # Mount all shards in network
    let expectedShards = toSeq[0.uint16 .. 7.uint16]
    let userMessageLimit = rand(1 .. 1000).uint64

    ## Given
    n.ethClientUrls = @[EthClientUrl]
    n.relay = Opt.some(true)
    n.rlnRelayUserMessageLimit = Opt.some(userMessageLimit)

    ## When
    let conf = build(n)

    ## Then
    check conf.networkConf.clusterId == networkPresetConf.clusterId
    check conf.networkConf.sharding.kind == networkPresetConf.shardingConf.kind
    check conf.networkConf.sharding.numShards == networkPresetConf.shardingConf.numShards
    check conf.subscribeShards().get() == expectedShards
    check conf.networkConf.maxMessageSizeBytes ==
      uint64(parseCorrectMsgSize(networkPresetConf.maxMessageSize))
    check conf.discv5Conf().get().get().bootstrapNodes ==
      networkPresetConf.discv5BootstrapNodes

    if networkPresetConf.rlnRelay:
      assert conf.rlnEvmConf().get().isSome(), "RLN Relay conf is disabled"

      let rlnEvmConf = conf.rlnEvmConf().get().get()
      check rlnEvmConf.ethContractAddress.string ==
        networkPresetConf.rlnRelayEthContractAddress
      check rlnEvmConf.dynamic == networkPresetConf.rlnRelayDynamic
      check rlnEvmConf.chainId == networkPresetConf.rlnRelayChainId
      check rlnEvmConf.epochSizeSec == networkPresetConf.rlnEpochSizeSec
      check rlnEvmConf.userMessageLimit == userMessageLimit.uint

  test "Cluster Conf is passed, but relay is disabled":
    ## Setup
    let networkPresetConf = NetworkPresetConf.TheWakuNetworkConf()
    var n = cliConf("twn")
    # Mount all shards in network
    let expectedShards = toSeq[0.uint16 .. 7.uint16]

    ## Given
    n.ethClientUrls = @[EthClientUrl]
    n.relay = Opt.some(false)

    ## When
    let conf = build(n)

    ## Then
    check conf.networkConf.clusterId == networkPresetConf.clusterId
    check conf.networkConf.sharding.kind == networkPresetConf.shardingConf.kind
    check conf.networkConf.sharding.numShards == networkPresetConf.shardingConf.numShards
    check conf.subscribeShards().get() == expectedShards
    check conf.networkConf.maxMessageSizeBytes ==
      uint64(parseCorrectMsgSize(networkPresetConf.maxMessageSize))
    check conf.discv5Conf().get().get().bootstrapNodes ==
      networkPresetConf.discv5BootstrapNodes

    assert conf.rlnEvmConf().get().isNone

  test "Cluster Conf is passed, but rln relay is disabled":
    ## Setup
    let networkPresetConf = NetworkPresetConf.TheWakuNetworkConf()
    var n = cliConf("twn")
    let # Mount all shards in network
      expectedShards = toSeq[0.uint16 .. 7.uint16]

    ## Given
    n.ethClientUrls = @[EthClientUrl]
    n.rlnRelay = Opt.some(false)
    # Relay is on by default, and twn does not relay without RLN.
    n.relay = Opt.some(false)

    ## When
    let conf = build(n)

    ## Then
    check conf.networkConf.clusterId == networkPresetConf.clusterId
    check conf.networkConf.sharding.kind == networkPresetConf.shardingConf.kind
    check conf.networkConf.sharding.numShards == networkPresetConf.shardingConf.numShards
    check conf.subscribeShards().get() == expectedShards
    check conf.networkConf.maxMessageSizeBytes ==
      uint64(parseCorrectMsgSize(networkPresetConf.maxMessageSize))
    check conf.discv5Conf().get().get().bootstrapNodes ==
      networkPresetConf.discv5BootstrapNodes
    assert conf.rlnEvmConf().get().isNone

  test "Cluster Conf is passed and valid shards are specified":
    ## Setup
    let networkPresetConf = NetworkPresetConf.TheWakuNetworkConf()
    var n = cliConf("twn")
    let shards = @[2.uint16, 3.uint16]

    ## Given
    n.ethClientUrls = @[EthClientUrl]
    n.shards = shards

    ## When
    let conf = build(n)

    ## Then
    check conf.networkConf.clusterId == networkPresetConf.clusterId
    check conf.networkConf.sharding.kind == networkPresetConf.shardingConf.kind
    check conf.networkConf.sharding.numShards == networkPresetConf.shardingConf.numShards
    check conf.subscribeShards().get() == shards
    check conf.networkConf.maxMessageSizeBytes ==
      uint64(parseCorrectMsgSize(networkPresetConf.maxMessageSize))
    check conf.discv5Conf().get().get().bootstrapNodes ==
      networkPresetConf.discv5BootstrapNodes

  test "Content topics add their autoshards to the subscribed shards":
    ## Given shards 1 and 3, and content topics mapping to shards 3 and 4
    var n = cliConf("twn")
    n.ethClientUrls = @[EthClientUrl]
    n.shards = @[1.uint16, 3.uint16]
    n.contentTopics = @["/toychat/2/huilong/proto", "/app/1/chat/proto"]

    ## When
    let conf = build(n)

    ## Then
    check conf.subscribeShards().get() == @[1.uint16, 3.uint16, 4.uint16]

  test "Content topics do not add shards under static sharding":
    var n = cliConf()
    n.clusterId = Opt.some(99'u16)
    n.shards = @[1.uint16]
    n.contentTopics = @["/toychat/2/huilong/proto"]

    check build(n).subscribeShards().get() == @[1.uint16]

  test "Cluster Conf is passed and invalid shards are specified":
    var n = cliConf("twn")
    n.ethClientUrls = @[EthClientUrl]
    n.shards = @[2.uint16, 10.uint16]

    assert n.resolveAll().isErr(), "Invalid shard was accepted"

  test "Cluster Conf mandating RLN fails conf build if user disables rln relay":
    let networkPresetConf = NetworkPresetConf.TheWakuNetworkConf()
    var n = cliConf("twn")
    n.relay = Opt.some(true)
    n.rlnRelay = Opt.some(false)

    assert networkPresetConf.rlnRelay, "precondition: preset must mandate RLN"
    assert n.resolveAll().isErr(), "relay with rln relay disabled was accepted"

  test "Cluster Conf mandating RLN fails conf build if user overrides the rln contract":
    let networkPresetConf = NetworkPresetConf.TheWakuNetworkConf()
    var n = cliConf("twn")
    # otherwise-valid RLN, so only the security gate can fail the build
    n.ethClientUrls = @[EthClientUrl]
    n.relay = Opt.some(true)
    n.rlnRelayEthContractAddress = networkPresetConf.rlnRelayEthContractAddress & "0"

    assert networkPresetConf.rlnRelay, "precondition: preset must mandate RLN"
    assert n.resolveAll().isErr(), "relay with an overridden rln contract was accepted"

  test "Cluster Conf mandating RLN fails conf build if user overrides the rln chain id":
    let networkPresetConf = NetworkPresetConf.TheWakuNetworkConf()
    var n = cliConf("twn")
    n.ethClientUrls = @[EthClientUrl]
    n.relay = Opt.some(true)
    n.rlnRelayChainId = 1 # chain id 1 differs from the preset's

    assert networkPresetConf.rlnRelay, "precondition: preset must mandate RLN"
    assert n.resolveAll().isErr(), "relay with an overridden rln chain id was accepted"

  test "Cluster Conf mandating RLN fails conf build if user overrides the rln epoch size":
    let networkPresetConf = NetworkPresetConf.TheWakuNetworkConf()
    var n = cliConf("twn")
    n.ethClientUrls = @[EthClientUrl]
    n.relay = Opt.some(true)
    n.rlnEpochSizeSec = Opt.some(networkPresetConf.rlnEpochSizeSec + 1'u64)

    assert networkPresetConf.rlnRelay, "precondition: preset must mandate RLN"
    assert n.resolveAll().isErr(),
      "relay with an overridden rln epoch size was accepted"

  test "num-shards-in-network > 0 overrides preset":
    let networkPresetConf = NetworkPresetConf.LogosDevConf()

    # Sanity check
    check networkPresetConf.shardingConf.kind == AutoSharding
    check networkPresetConf.shardingConf.numShards > 1

    ## Given: preset says >1 shards but user explicitly sets 1
    var n = cliConf("logos.dev")
    n.numShardsInNetwork = 1

    ## Then: user value wins, not preset
    let conf = build(n)
    check conf.networkConf.sharding.kind == AutoSharding
    check conf.networkConf.sharding.numShards == 1

  test "num-shards-in-network == 0 does not override preset":
    ## --num-shards-in-network=0 and omitting the switch are the same, so an
    ## AutoSharding preset cannot be overridden with StaticSharding (no use case).
    let networkPresetConf = NetworkPresetConf.LogosDevConf()
    let conf = build(cliConf("logos.dev"))
    check conf.networkConf.sharding.kind == networkPresetConf.shardingConf.kind
    check conf.networkConf.sharding.numShards == networkPresetConf.shardingConf.numShards

suite "Waku Conf - node key":
  test "Node key is generated":
    let conf = build(KernelConf())
    assert getPublicKey(conf.nodeConf.nodeKey.get()).isOk()

  test "Passed node key is used":
    let nodeKeyStr =
      "0011223344556677889900aabbccddeeff0011223344556677889900aabbccddeeff"
    let nodeKey = block:
      let key = SkPrivateKey.init(utils.fromHex(nodeKeyStr)).tryGet()
      crypto.PrivateKey(scheme: Secp256k1, skkey: key)
    var k = KernelConf()
    k.nodeConf.nodeKey = Opt.some(nodeKey)

    let conf = build(k)
    assert utils.toHex(conf.nodeConf.nodeKey.get().getRawBytes().get()) ==
      utils.toHex(nodeKey.getRawBytes().get()),
      "Passed node key isn't in config:" & $nodeKey & $conf.nodeConf.nodeKey.get()

suite "Waku Conf - store sync":
  test "Store sync sets the Sync capability":
    var k = KernelConf()
    k.protocolsConf.store = StoreConf(
      enabled: true,
      sync:
        Opt.some(StoreSyncConf(intervalSec: 300, rangeSec: 3600, relayJitterSec: 20)),
    )
    k.nodeConf.subscriptions.shards = @[0'u16] # sync runs on a shard

    let conf = build(k)

    check:
      conf.wakuFlags().supportsCapability(Capabilities.Store)
      conf.wakuFlags().supportsCapability(Capabilities.Sync)

suite "Waku Conf - extMultiaddrs":
  test "Valid multiaddresses are passed and accepted":
    let multiaddrs =
      @["/ip4/127.0.0.1/udp/9090/quic", "/ip6/::1/tcp/3217", "/dns4/foo.com/tcp/80"]
    var k = KernelConf()
    k.nodeConf.transport.extMultiAddrs = multiaddrs

    let conf = build(k)
    check multiaddrs.len ==
      conf.nodeConf.transport.endpointConf().get().extMultiAddrs.len
    let resMultiaddrs =
      conf.nodeConf.transport.endpointConf().get().extMultiAddrs.mapIt($it)
    for m in multiaddrs:
      check m in resMultiaddrs

suite "Waku Conf - rate limits":
  proc rateLimits(entries: seq[string]): ProtocolRateLimitSettings =
    var k = KernelConf()
    k.nodeConf.rateLimits = entries
    return build(k).nodeConf.rateLimit().get()

  test "Valid rate limit passed via string":
    var k = KernelConf()
    k.nodeConf.rateLimits = @["lightpush:2/2ms", "10/2m", "store: 3/3s"]
    check k.resolveAll().isOk()

  test "Unset rate limits fall back to the default service limits":
    let limits = rateLimits(@[])
    check:
      limits.getSetting(FILTER) == (100, 1.seconds)
      limits.getSetting(LIGHTPUSH) == (5, 1.seconds)
      limits.getSetting(PEEREXCHG) == (5, 1.seconds)
      limits.getSetting(STOREV3) == UnlimitedRateLimit

  test "A protocol entry keeps the defaults of the other protocols":
    let limits = rateLimits(@["lightpush:100/1s"])
    check:
      limits.getSetting(LIGHTPUSH) == (100, 1.seconds)
      limits.getSetting(FILTER) == (100, 1.seconds)
      limits.getSetting(PEEREXCHG) == (5, 1.seconds)

  test "A global entry replaces the defaults of the protocols it does not name":
    let limits = rateLimits(@["200/1s", "px:7/1s"])
    check:
      limits.getSetting(FILTER) == (200, 1.seconds)
      limits.getSetting(LIGHTPUSH) == (200, 1.seconds)
      limits.getSetting(STOREV3) == (200, 1.seconds)
      limits.getSetting(PEEREXCHG) == (7, 1.seconds)

  test "A zero volume switches a default limit off":
    let limits = rateLimits(@["lightpush:0/1s"])
    check:
      limits.getSetting(LIGHTPUSH).isUnlimited()
      limits.getSetting(FILTER) == (100, 1.seconds)

suite "Waku Conf - mix nodes from a network preset":
  ## A preset that turns mix on seeds at least `MinMixPoolSize` nodes, the fewest
  ## that a path can use.

  test "the presets that enable mix ship a pool that can build a path":
    for preset in [NetworkPresetConf.LogosDevConf(), NetworkPresetConf.LogosTestConf()]:
      check:
        preset.mix
        preset.mixnodes.len >= MinMixPoolSize
        # count distinct nodes, so a duplicate line counts once
        preset.mixnodes.mapIt(parseMixNode(it).get().multiAddr).deduplicate().len >=
          MinMixPoolSize

  test "a preset's mix nodes are its entry nodes":
    ## The mix list and the entry list name the same fleet nodes, so an edit to
    ## one list fails this test until the other matches.
    for preset in [NetworkPresetConf.LogosDevConf(), NetworkPresetConf.LogosTestConf()]:
      for entry in preset.mixnodes:
        check parseMixNode(entry).get().multiAddr in preset.entryNodes

  test "every mix node a preset ships parses":
    for preset in [NetworkPresetConf.LogosDevConf(), NetworkPresetConf.LogosTestConf()]:
      for entry in preset.mixnodes:
        check parseMixNode(entry).isOk()

  test "the presets that do not enable mix ship no mix nodes":
    for preset in [
      NetworkPresetConf.TheWakuNetworkConf(),
      NetworkPresetConf.StatusProdConf(),
      NetworkPresetConf.StatusStagingConf(),
    ]:
      check:
        not preset.mix
        preset.mixnodes.len == 0

  test "without key rotation a preset's mix nodes reach the built conf":
    var n = cliConf("logos.dev")
    n.mix = Opt.some(true)
    # logos.dev rotates the mix key unless the node says otherwise.
    n.mixKeyRotation = Opt.some(false)

    let conf = build(n)

    check conf.protocolsConf.mix.enabled
    check conf.mixNodes().len == NetworkPresetConf.LogosDevConf().mixnodes.len

  test "with mix key rotation a preset's mix nodes stay out of the built conf":
    var n = cliConf("logos.dev")
    n.mix = Opt.some(true)
    # logos.dev turns rotation on by itself.

    let conf = build(n)

    check conf.networkConf.mix.keyRotation
    check conf.mixNodes().len == 0

  test "mix nodes given by the user are kept alongside the preset's":
    let extra = MixNodePubInfo(
      multiAddr:
        "/ip4/203.0.113.9/tcp/30303/p2p/" &
        "16Uiu2HAmTUbnxLGT9JvV6mu9oPyDjqHK4Phs1VDJNUgESgNSkuby",
      pubKey: intoCurve25519Key(
        utils.fromHex(
          "c288a425a6209c74ec07e2e8b6816e9b6995d1cd59b1ab482317c3dfb3ba200f"
        )
      ),
    )
    var n = cliConf("logos.dev")
    n.mix = Opt.some(true)
    n.mixKeyRotation = Opt.some(false)
    n.mixnodes = @[extra]

    let conf = build(n)

    check conf.mixNodes().len == NetworkPresetConf.LogosDevConf().mixnodes.len + 1

  test "with mix key rotation the user's mix nodes are ignored too":
    var n = cliConf("logos.dev")
    n.mix = Opt.some(true)
    n.mixnodes = @[
      MixNodePubInfo(
        multiAddr:
          "/ip4/203.0.113.9/tcp/30303/p2p/" &
          "16Uiu2HAmTUbnxLGT9JvV6mu9oPyDjqHK4Phs1VDJNUgESgNSkuby",
        pubKey: intoCurve25519Key(
          utils.fromHex(
            "c288a425a6209c74ec07e2e8b6816e9b6995d1cd59b1ab482317c3dfb3ba200f"
          )
        ),
      )
    ]

    let conf = build(n)

    check conf.networkConf.mix.keyRotation
    check conf.mixNodes().len == 0

suite "Waku Conf - mix node entries":
  const Key = "c288a425a6209c74ec07e2e8b6816e9b6995d1cd59b1ab482317c3dfb3ba200f"
  const PeerId = "16Uiu2HAmTUbnxLGT9JvV6mu9oPyDjqHK4Phs1VDJNUgESgNSkuby"

  test "a name is accepted, because a preset pins names":
    ## The fleets publish `dns4`; the node resolves the names after the mount.
    check parseMixNode(
      "/dns4/delivery-01.do-ams3.logos.dev.status.im/tcp/30303/p2p/" & PeerId & ":" & Key
    )
      .isOk()

  test "a literal address is accepted too":
    check parseMixNode("/ip4/203.0.113.9/tcp/30303/p2p/" & PeerId & ":" & Key).isOk()

  test "a malformed entry is rejected rather than raised on":
    check:
      parseMixNode("no-separator").isErr()
      # a key with a valid hex prefix and trailing junk must fail
      parseMixNode("/ip4/203.0.113.9/tcp/30303/p2p/" & PeerId & ":" & Key & "zz").isErr()
      parseMixNode("/ip4/203.0.113.9/tcp/30303/p2p/" & PeerId & ":" & Key & "00").isErr()
      # a multiaddress without a /p2p/<peer id> must fail at parse
      parseMixNode("/ip4/203.0.113.9/tcp/30303:" & Key).isErr()
      parseMixNode("/ip4/203.0.113.9/tcp/30303:" & Key & ":extra").isErr()
      parseMixNode("not-a-multiaddress:" & Key).isErr()
      parseMixNode("/ip4/203.0.113.9/tcp/30303/p2p/" & PeerId & ":abcd").isErr()

  test "an entry on a transport mix cannot route is refused, with the reason":
    ## The peer info parser takes WebSocket, IPv6, dns6, dns and dnsaddr, and the
    ## pool routes none of them, so the entry fails at config.
    for address in [
      "/ip4/203.0.113.9/tcp/30303/ws", "/ip6/2001:db8::1/tcp/30303",
      "/dns6/delivery-01.example.invalid/tcp/30303",
      "/dns/delivery-01.example.invalid/tcp/30303",
      "/dnsaddr/delivery-01.example.invalid/tcp/30303",
    ]:
      let res = parseMixNode(address & "/p2p/" & PeerId & ":" & Key)
      check:
        res.isErr()
        res.error.contains("IPv4")

  test "a circuit relay over a routable transport is accepted, as the pool routes it":
    ## The pool matches the base transport with the `/p2p/<relay>/p2p-circuit`
    ## suffix stripped, and the encoder carries the relay id; the parser judges
    ## the relay's address the same way.
    const RelayId = "16Uiu2HAmMK7PYygBtKUQ8EHp7EfaD3bCEsJrkFooK8RQ2PVpJprH"
    check:
      parseMixNode(
        "/ip4/203.0.113.9/tcp/30303/p2p/" & RelayId & "/p2p-circuit/p2p/" & PeerId & ":" &
          Key
      )
        .isOk()
      parseMixNode(
        "/ip4/203.0.113.9/udp/30303/quic-v1/p2p/" & RelayId & "/p2p-circuit/p2p/" &
          PeerId & ":" & Key
      )
        .isOk()

  test "a dns4 name over QUIC-v1 is accepted too":
    check parseMixNode(
      "/dns4/delivery-01.example.invalid/udp/30303/quic-v1/p2p/" & PeerId & ":" & Key
    )
      .isOk()

  test "a QUIC-v1 entry is accepted, because mix routes QUIC-v1":
    ## The peer info parser and the mix pool both take QUIC-v1.
    check parseMixNode("/ip4/203.0.113.9/udp/30303/quic-v1/p2p/" & PeerId & ":" & Key)
      .isOk()

  test "an entry on a transport the peer info parser refuses is refused with its reason":
    ## The error carries the peer info parser's own reason.
    let res = parseMixNode("/ip4/203.0.113.9/udp/30303/p2p/" & PeerId & ":" & Key)
    check:
      res.isErr()
      res.error.contains("no supported transport")

suite "Waku Conf - the Mix capability follows the mount":
  ## The ENR `Mix` bit follows the mix conf, which mounts mix.

  test "a preset that runs mix mounts it and advertises Mix":
    let conf = build(cliConf("logos.dev"))

    check:
      conf.protocolsConf.mix.enabled
      conf.wakuFlags().supportsCapability(Capabilities.Mix)

  test "a node that mounts mix without a preset advertises Mix":
    var n = cliConf("")
    n.relay = Opt.some(true)
    n.mix = Opt.some(true)

    let conf = build(n)

    check:
      conf.protocolsConf.mix.enabled
      conf.wakuFlags().supportsCapability(Capabilities.Mix)

  test "the user turning mix off on a preset that enables it keeps the bit off":
    var n = cliConf("logos.dev")
    n.mix = Opt.some(false)

    let conf = build(n)

    check:
      not conf.protocolsConf.mix.enabled
      not conf.wakuFlags().supportsCapability(Capabilities.Mix)

suite "Waku Conf - shard count limit":
  test "accepts up to MaxAllowedSubscribedShard shards":
    let conf = ShardingConf.autoSharding(numShards = 64)
    let shards = toSeq(0'u16 ..< uint16(MaxAllowedSubscribedShard))
    check conf.validateShards(shards).isOk()

  test "rejects more than MaxAllowedSubscribedShard shards":
    let conf = ShardingConf.autoSharding(numShards = 64)
    let shards = toSeq(0'u16 ..< uint16(MaxAllowedSubscribedShard + 1))
    let res = conf.validateShards(shards)
    check:
      res.isErr()
      "too many shards" in res.error

suite "Waku Conf - all the shard ids":
  test "a node subscribes to some of all the shard ids":
    var n = cliConf()
    n.relay = Opt.some(true)
    n.clusterId = Opt.some(42'u16)
    n.numShardsInNetwork = uint16.high
    n.shards = @[5'u16, 65534]

    let conf = build(n)

    check:
      conf.networkConf.sharding.numShards == 65535
      $conf.networkConf.sharding.shards == "[0..65534]"
      conf.subscribeShards().get() == @[5'u16, 65534]

  test "num-shards-in-network overrides a preset with all the shard ids":
    let allShards = toSeq(0 .. MaxShardIdCount.int - 1).mapIt($it).join(", ")
    require registerPreset(
      "test.all-shards",
      """{"clusterId": 42, "maxMessageSize": "150KiB", "shardingConf": [""" & allShards &
        "]}",
    )
      .isOk()
    var n = cliConf("test.all-shards")
    n.relay = Opt.some(true)
    n.numShardsInNetwork = 1

    let conf = build(n)

    check:
      lookupPreset("test.all-shards").get().get().shardingConf.numShards == 65536
      conf.networkConf.sharding.numShards == 1

suite "Waku Conf - max message size range":
  # Protocols read up to the max message size plus DefaultSafetyBufferProtocolOverhead
  # as an int, so that sum must not overflow.
  test "a max message size whose read limit would overflow an int fails the build":
    var k = KernelConf()
    k.networkConf.maxMessageSizeBytes = uint64.high
    let res = k.resolveAll()
    check:
      res.isErr()
      "max message size out of range" in res.error

  test "the largest max message size whose read limit fits an int builds":
    var k = KernelConf()
    k.networkConf.maxMessageSizeBytes =
      uint64(int.high - DefaultSafetyBufferProtocolOverhead)
    check k.resolveAll().isOk()

  test "a huge max message size given as a string fails the build":
    var n = cliConf()
    n.maxMessageSize = "99999999999999999999999 B"
    let res = n.resolveAll()
    check:
      res.isErr()
      "too large" in res.error

suite "Waku Conf - DNS name servers":
  test "DNS name servers default to none, meaning the host's resolver":
    check build(KernelConf()).nodeConf.transport.dnsNameServers.len == 0

suite "Network presets":
  test "every preset lists its store nodes as multiaddrs with a peer id":
    for preset in [
      NetworkPresetConf.TheWakuNetworkConf(),
      NetworkPresetConf.LogosDevConf(),
      NetworkPresetConf.LogosTestConf(),
      NetworkPresetConf.StatusProdConf(),
      NetworkPresetConf.StatusStagingConf(),
    ]:
      check preset.storeNodes.len > 0
      for storeNode in preset.storeNodes:
        check:
          MultiAddress.init(storeNode).isOk()
          "/p2p/16Uiu2" in storeNode

suite "Waku Conf - Rendezvous and the Mix capability":
  test "unset, Rendezvous runs on a relay node without service discovery":
    var n = cliConf()
    n.relay = Opt.some(true)

    let conf = build(n)

    check:
      conf.kademliaConf().get().isNone()
      conf.rendezvousEnabled()

  test "unset, Rendezvous is off on a node without relay":
    ## `mountRendezvous` also mounts the server, and a node without relay
    ## (Edge) stores no other peers' registrations.
    var n = cliConf()
    n.relay = Opt.some(false)

    let conf = build(n)

    check:
      conf.kademliaConf().get().isNone()
      not conf.rendezvousEnabled()

  test "unset, Rendezvous is off with service discovery":
    let conf = build(cliConf("logos.dev"))

    check:
      conf.kademliaConf().get().isSome()
      not conf.rendezvousEnabled()

  test "an explicit Rendezvous runs with service discovery":
    var n = cliConf("logos.dev")
    n.rendezvous = Opt.some(true)

    let conf = build(n)

    check:
      conf.kademliaConf().get().isSome()
      conf.rendezvousEnabled()

  test "a node with mix and relay claims the Mix capability":
    var n = cliConf()
    n.relay = Opt.some(true)
    n.mix = Opt.some(true)

    check build(n).wakuFlags().supportsCapability(Capabilities.Mix)

  test "a node with mix and without relay does not claim the Mix capability":
    ## A node without relay (Edge) mounts mix to send through it and is no hop.
    var n = cliConf()
    n.relay = Opt.some(false)
    n.mix = Opt.some(true)

    let conf = build(n)

    check:
      conf.protocolsConf.mix.enabled
      not conf.wakuFlags().supportsCapability(Capabilities.Mix)

suite "Waku Conf - logos.dev preset":
  proc devConf(relay: bool): FlatKernelConf =
    var n = cliConf("logos.dev")
    n.relay = Opt.some(relay)
    return n

  test "relay RLN is left unset, for a relay node and an Edge node":
    let core = build(devConf(relay = true))
    check:
      core.rlnEnabled().isNone()
      core.rlnEvmConf().get().isNone()
    check build(devConf(relay = false)).rlnEnabled().isNone()

  test "a relay node without a plugin may turn relay RLN off":
    var n = devConf(relay = true)
    n.rlnRelay = Opt.some(false)
    check build(n).rlnEnabled() == Opt.some(false)

  test "RLN validation is off unless the node turns it on":
    check not build(devConf(relay = true)).networkConf.rln.validation

    var n = devConf(relay = true)
    n.rlnDisableValidation = Opt.some(false)
    check build(n).networkConf.rln.validation

  test "discv5 and Rendezvous are off, mix key rotation on":
    var n = devConf(relay = true)
    n.mix = Opt.some(true)
    let conf = build(n)
    check:
      conf.discv5Conf().get().isNone()
      not conf.rendezvousEnabled()
      conf.networkConf.mix.keyRotation

  test "Rendezvous stays off without service discovery":
    var n = devConf(relay = true)
    n.enableKadDiscovery = Opt.some(false)
    let conf = build(n)
    check:
      conf.kademliaConf().get().isNone()
      not conf.rendezvousEnabled()

  test "a node's own Rendezvous and key rotation settings win":
    var n = devConf(relay = true)
    n.rendezvous = Opt.some(true)
    n.mix = Opt.some(true)
    n.mixKeyRotation = Opt.some(false)
    let conf = build(n)
    check:
      conf.rendezvousEnabled()
      not conf.networkConf.mix.keyRotation

  test "the other presets keep validation on and the Rendezvous rule":
    var n = cliConf("logos.test")
    n.relay = Opt.some(true)
    n.enableKadDiscovery = Opt.some(false)
    let conf = build(n)
    check:
      conf.networkConf.rln.validation
      conf.rendezvousEnabled()
      conf.protocolsConf.mix.enabled
      not conf.networkConf.mix.keyRotation

suite "Waku Conf - static nodes and the DNS discovery URL":
  test "a DNS discovery URL that is no enrtree is kept for DNS discovery":
    var n = cliConf()
    n.dnsDiscoveryUrl = "/dns4/example.org/tcp/30303"
    let conf = build(n)
    check:
      conf.dnsDiscoveryConf().get().get().enrTreeUrl == n.dnsDiscoveryUrl
      conf.staticNodes().get().len == 0

  test "the node's DNS discovery URL wins over the preset's":
    var n = cliConf("twn")
    n.dnsDiscoveryUrl =
      "enrtree://AOGYWMBYOUIMOENHXCHILPKY3ZRFEULMFI4DOM442QSZ73TT2A7VI@custom.example.org"
    let conf = build(n)
    check conf.dnsDiscoveryConf().get().get().enrTreeUrl == n.dnsDiscoveryUrl

  test "a blank DNS discovery URL fails":
    var n = cliConf()
    n.dnsDiscoveryUrl = "   "
    check n.resolveAll().isErr()

suite "Waku Conf - a NetworkConf preset built directly":
  # The direct KernelConf path must build what --preset builds on the CLI, except
  # Mix: only `protocolsConf.mix.enabled` mounts it, and the CLI mapping sets that.
  proc presetConf(preset: string, relay: bool): Result[KernelConf, string] =
    let net = ?NetworkConf.init(preset = preset)
    let protocols = ProtocolsConf(relay: relay)
    return KernelConf(networkConf: net, protocolsConf: protocols).resolveAll()

  test "a network without RLN leaves RLN to a host plugin":
    let conf = presetConf("logos.dev", relay = true).valueOr:
      raiseAssert error
    check:
      conf.rlnEnabled().isNone()
      conf.rlnEvmConf().get().isNone()

  test "a network's RLN is for its relay nodes only":
    let conf = presetConf("twn", relay = false).valueOr:
      raiseAssert error
    check:
      conf.rlnEnabled().isNone()
      conf.rlnEvmConf().get().isNone()

  test "a relay node of an RLN network runs RLN":
    let noClient = presetConf("twn", relay = true)
    check:
      noClient.isErr()
      "ethClientUrls" in noClient.error

    var k = KernelConf(networkConf: NetworkConf.init(preset = "twn").get())
    k.protocolsConf.relay = true
    k.nodeConf.rln.ethClientUrls = @[string(EthClientUrl)]
    let conf = build(k)
    check:
      conf.rlnEnabled() == Opt.some(true)
      conf.rlnEvmConf().get().isSome()

  test "a network that runs mix mounts none until the protocols enable it":
    for preset in ["logos.dev", "logos.test"]:
      var k = KernelConf(networkConf: NetworkConf.init(preset = preset).get())
      k.protocolsConf.relay = true
      check:
        k.networkConf.mix.enabled
        not build(k).wakuFlags().supportsCapability(Capabilities.Mix)
      k.protocolsConf.mix.enabled = true
      check build(k).wakuFlags().supportsCapability(Capabilities.Mix)

  test "every built-in preset gives the same values directly as on the CLI":
    for preset in ["twn", "logos.dev", "logos.test", "status.prod", "status.staging"]:
      for relay in [false, true]:
        var n = cliConf(preset)
        n.relay = Opt.some(relay)
        n.ethClientUrls = @[EthClientUrl]
        let cli = build(n)

        var k = KernelConf(networkConf: NetworkConf.init(preset = preset).get())
        k.protocolsConf.relay = relay
        k.nodeConf.rln.ethClientUrls = @[string(EthClientUrl)]
        let direct = build(k)

        check:
          cli.networkConf.clusterId == direct.networkConf.clusterId
          cli.networkConf.maxMessageSizeBytes == direct.networkConf.maxMessageSizeBytes
          cli.subscribeShards().get() == direct.subscribeShards().get()
          cli.staticNodes().get() == direct.staticNodes().get()
          cli.networkConf.storeNodes == direct.networkConf.storeNodes
          cli.networkConf.discovery.discv5 == direct.networkConf.discovery.discv5
          cli.networkConf.discovery.kadBootstrapNodes ==
            direct.networkConf.discovery.kadBootstrapNodes
          cli.rendezvousEnabled() == direct.rendezvousEnabled()
          cli.rlnEnabled() == direct.rlnEnabled()
          cli.rlnEvmConf().get().isSome() == direct.rlnEvmConf().get().isSome()

  test "an edge node serves no Rendezvous":
    for preset in ["twn", "status.prod", "status.staging"]:
      let conf = presetConf(preset, relay = false).valueOr:
        raiseAssert error
      check not conf.rendezvousEnabled()

  test "a relay node serves Rendezvous where the network has no Kademlia":
    let conf = presetConf("status.prod", relay = true).valueOr:
      raiseAssert error
    check conf.rendezvousEnabled()

  test "a rotating mix key takes no static mix node":
    var k = KernelConf(networkConf: NetworkConf.init(preset = "logos.test").get())
    require k.networkConf.mix.nodes.len > 0
    k.networkConf.mix.keyRotation = true
    k.protocolsConf.relay = true
    k.protocolsConf.mix.enabled = true
    let conf = build(k)
    check:
      conf.networkConf.mix.keyRotation
      conf.mixNodes().len == 0
