{.used.}

## What the kernel derives from a `KernelConf`.

import
  std/[sequtils, strutils],
  chronos,
  libp2p/crypto/[crypto, curve25519, secp],
  libp2p/multiaddress,
  nimcrypto/utils,
  results,
  stint,
  testutils/unittests
import
  logos_delivery/conf/kernel_conf,
  logos_delivery/conf/network/network_conf,
  logos_delivery/waku/factory/preset_registry,
  logos_delivery/waku/waku_enr/capabilities

proc validated(k: KernelConf): KernelConf =
  var conf = k
  conf.nodeConf.ensureNodeKey(crypto.newRng()).isOkOr:
    raiseAssert "ensureNodeKey failed: " & error
  conf.validate().isOkOr:
    raiseAssert "validate failed: " & error
  return conf

suite "KernelConf - node key":
  test "a node key is generated when none is given":
    check getPublicKey(validated(KernelConf()).nodeConf.nodeKey.get()).isOk()

  test "the given node key is used":
    let key = block:
      let sk = SkPrivateKey
        .init(
          utils.fromHex(
            "0011223344556677889900aabbccddeeff0011223344556677889900aabbccddeeff"
          )
        )
        .tryGet()
      crypto.PrivateKey(scheme: Secp256k1, skkey: sk)
    var k = KernelConf()
    k.nodeConf.nodeKey = Opt.some(key)
    check validated(k).nodeConf.nodeKey.get().getRawBytes().get() ==
      key.getRawBytes().get()

  test "a node key that is not Secp256k1 is refused":
    var k = KernelConf()
    k.nodeConf.nodeKey =
      Opt.some(crypto.PrivateKey.random(PKScheme.Ed25519, crypto.newRng()).get())
    check "Secp256k1" in k.nodeConf.ensureNodeKey(crypto.newRng()).errorOr("")

suite "KernelConf - capabilities":
  test "relay and lightpush set their flags":
    var k = KernelConf()
    k.protocolsConf.relay = true
    k.protocolsConf.lightpush.enabled = true
    let conf = validated(k)
    check:
      conf.protocolsConf.lightpushService()
      conf.wakuFlags().supportsCapability(Capabilities.Relay)
      conf.wakuFlags().supportsCapability(Capabilities.Lightpush)

  test "lightpush is served over relay only":
    var k = KernelConf()
    k.protocolsConf.lightpush.enabled = true
    check not validated(k).protocolsConf.lightpushService()

  test "store sync sets the Sync capability":
    var k = KernelConf()
    k.protocolsConf.store = StoreConf(
      enabled: true,
      sync:
        Opt.some(StoreSyncConf(intervalSec: 300, rangeSec: 3600, relayJitterSec: 20)),
    )
    k.nodeConf.subscriptions.shards = @[0'u16]
    let conf = validated(k)
    check:
      conf.storeServiceConf().get().isSome()
      conf.wakuFlags().supportsCapability(Capabilities.Store)
      conf.wakuFlags().supportsCapability(Capabilities.Sync)

suite "KernelConf - endpoint":
  test "valid external multiaddresses are kept":
    let addrs =
      @["/ip4/127.0.0.1/udp/9090/quic", "/ip6/::1/tcp/3217", "/dns4/foo.com/tcp/80"]
    var k = KernelConf()
    k.nodeConf.transport.extMultiAddrs = addrs
    let kept =
      validated(k).nodeConf.transport.endpointConf().get().extMultiAddrs.mapIt($it)
    check kept.len == addrs.len
    for a in addrs:
      check a in kept

suite "KernelConf - derived rules and error branches":
  test "lookupIntervals keeps the default service interval when zero and disables random when zero":
    let d = DiscoveryNodeConf(
      kademliaRandomLookupIntervalSec: 0, kademliaServiceLookupIntervalSec: 0
    )
    check:
      d.lookupIntervals().random == ZeroDuration
      d.lookupIntervals().service == DefaultKadServiceLookupInterval
    let custom = DiscoveryNodeConf(
      kademliaRandomLookupIntervalSec: 12, kademliaServiceLookupIntervalSec: 34
    )
    check:
      custom.lookupIntervals().random == chronos.seconds(12)
      custom.lookupIntervals().service == chronos.seconds(34)

  test "quicConf follows tcpPort when unset and honors an explicit quicPort":
    var t = TransportConf(tcpPort: Port(60010), quic: true)
    check t.quicConf().get().port == Port(60010)
    t.quicPort = Opt.some(Port(60020))
    check t.quicConf().get().port == Port(60020)
    t.quic = false
    check t.quicConf().isNone()

  test "configuredStoreNodes appends own storeNode once":
    var k = KernelConf()
    k.networkConf.storeNodes = @["/ip4/1.2.3.4/tcp/60000/p2p/A"]
    k.protocolsConf.store.storeNode = "/ip4/1.2.3.4/tcp/60000/p2p/A"
    check k.configuredStoreNodes().len == 1
    k.protocolsConf.store.storeNode = "/ip4/5.6.7.8/tcp/60000/p2p/B"
    check k.configuredStoreNodes().len == 2

  test "validate rejects invalid RLN, Mix-RLN, store, and zero REST capacities":
    var k = KernelConf()
    k.networkConf.rln.enabled = Opt.some(true)
    k.nodeConf.rln.credPath = "/keys.json"
    check "Password is not specified" in k.validate().errorOr("")

    k = KernelConf()
    k.networkConf.rln.enabled = Opt.some(true)
    k.networkConf.rln.ethContractAddress = "0x01"
    check "Chain Id is not specified" in k.validate().errorOr("")

    k = KernelConf()
    k.networkConf.rln.enabled = Opt.some(true)
    k.networkConf.rln.ethContractAddress = "0x01"
    k.networkConf.rln.chainId = 1.u256
    check "ethClientUrls is not specified" in k.validate().errorOr("")

    k = KernelConf()
    k.protocolsConf.mix.rlnRegistryId = "reg"
    check "coordination topic is required" in k.validate().errorOr("")

    k = KernelConf()
    k.protocolsConf.mix.rlnRegistryId = "reg"
    k.networkConf.mix.rlnMetadataTopic = "/waku/2/mix-rln/proto"
    check "requires Mix to be enabled" in k.validate().errorOr("")

    k = KernelConf()
    k.protocolsConf.store.enabled = true
    k.nodeConf.archive.messageDbUrl = ""
    check "store.dbUrl is not specified" in k.validate().errorOr("")

    k = KernelConf()
    k.nodeConf.rest = Opt.some(RestServerConf(port: Port(8645)))
    check "relayCacheCapacity" in k.validate().errorOr("")

    k = KernelConf()
    k.nodeConf.rest = Opt.some(RestServerConf(port: Port(8645), relayCacheCapacity: 1))
    check "messagingCacheCapacity" in k.validate().errorOr("")

    k = KernelConf()
    k.protocolsConf.mix.enabled = true
    k.protocolsConf.mix.mixKey = Opt.some("abcd")
    check "mixkey" in k.validate().errorOr("")

    k = KernelConf()
    k.networkConf.discovery.kademlia = true
    k.nodeConf.discovery.kademliaInPlugin = true
    k.networkConf.discovery.kadBootstrapNodes = @["/ip4/127.0.0.1/tcp/44001"]
    check "/ip4/127.0.0.1/tcp/44001" in k.validate().errorOr("")

    k = KernelConf()
    k.protocolsConf.store.enabled = true
    k.nodeConf.archive.messageRetentionPolicy = "time:2d"
    check "retention policy" in k.validate().errorOr("")

    k = KernelConf()
    k.protocolsConf.filter.filterNode = "not-a-multiaddr"
    check "filternode" in k.validate().errorOr("")

    k = KernelConf()
    k.nodeConf.rateLimits = @["filter:1/2562048h"]
    check "out of range" in k.validate().errorOr("")

  test "a registered RLN preset without chain id still derives rlnEvmConf":
    const PresetName = "test.rln-no-chain-id"
    registerPreset(
      PresetName,
      """{"clusterId":9,"maxMessageSize":"150KiB","shardingConf":[0],"rlnRelay":true,"rlnRelayDynamic":true,"rlnEpochSizeSec":600,"rlnRelayUserMessageLimit":100,"rlnRelayEthContractAddress":"0xB9cd878C90E49F797B4431fBF4fb333108CB90e6"}""",
    ).isOkOr:
      raiseAssert error
    var k = KernelConf(networkConf: NetworkConf.init(preset = PresetName).get())
    k.protocolsConf.relay = true
    k.nodeConf.rln.ethClientUrls = @["http://localhost:8545"]
    check:
      k.validate().isOk()
      k.rlnEvmConf().get().isSome()

suite "KernelConf - mix key":
  test "the configured mix key is the derived one":
    const Hex = "c288a425a6209c74ec07e2e8b6816e9b6995d1cd59b1ab482317c3dfb3ba200f"
    var k = KernelConf()
    k.protocolsConf.mix.enabled = true
    k.protocolsConf.mix.mixKey = Opt.some(Hex)
    check validated(k).mixKey().get() == intoCurve25519Key(utils.fromHex(Hex))
