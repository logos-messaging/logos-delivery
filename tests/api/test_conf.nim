{.used.}

import std/[net, strutils, tables], results, chronos, testutils/unittests
import libp2p/multiaddress
import brokers/broker_context
import logos_delivery
import logos_delivery/api/conf/logos_delivery_conf_json
import logos_delivery/waku/factory/[waku_conf, networks_config]
import logos_delivery/waku/waku_mix
import logos_delivery/waku/common/rate_limit/setting
import tools/confutils/cli_args
import logos_delivery/waku/common/logging
import ../testlib/wakunodeconf

const TestMixRlnRegistryId = "logos:local:mix"
const TestMixRlnIdentifierHex = repeat("ab", 32)
const TestMixRlnMetadataTopic = "/mix/1/metadata/proto"
const TestMixKey = repeat("11", 32)
const TestMixNode =
  "/ip4/203.0.113.9/tcp/30303/p2p/16Uiu2HAmTUbnxLGT9JvV6mu9oPyDjqHK4Phs1VDJNUgESgNSkuby:c288a425a6209c74ec07e2e8b6816e9b6995d1cd59b1ab482317c3dfb3ba200f"

suite "MessagingClientConf - mode expansion (toWakuNodeConf)":
  test "Core mode enables relay + service protocols":
    let kc = MessagingClientConf().toWakuNodeConf(LogosDeliveryMode.Core).valueOr:
        raiseAssert error
    check:
      kc.relay == Opt.some(true)
      kc.filter == Opt.some(true)
      kc.lightpush == Opt.some(true)
      kc.discv5Discovery == Opt.some(true)
      kc.peerExchange == Opt.some(true)
      kc.rendezvous.isNone()
        # the conf builder decides: on only with relay and without service discovery

  test "Edge mode is client-only (no relay/filter/lightpush/store)":
    let kc = MessagingClientConf().toWakuNodeConf(LogosDeliveryMode.Edge).valueOr:
        raiseAssert error
    check:
      kc.relay == Opt.some(false)
      kc.filter == Opt.some(false)
      kc.lightpush == Opt.some(false)
      kc.store == Opt.some(false)
      kc.peerExchange == Opt.some(true)
      kc.discv5Discovery == Opt.some(true)
        # discovery stays on; mode does not force it off

  test "an explicit discv5Discovery=false survives mode expansion":
    var kc = defaultKernelConf().valueOr:
      raiseAssert error
    kc.discv5Discovery = Opt.some(false)
    applyMode(kc, LogosDeliveryMode.Core)
    check kc.discv5Discovery == Opt.some(false)

suite "MessagingClientConf - mode decides mix":
  test "Core mode sets mix as CoreModeMix says, unset today":
    let kc = MessagingClientConf().toWakuNodeConf(LogosDeliveryMode.Core).valueOr:
        raiseAssert error
    check:
      kc.mix == CoreModeMix
      CoreModeMix.isNone()

  test "Edge mode leaves mix to the anonymity level":
    let kc = MessagingClientConf().toWakuNodeConf(LogosDeliveryMode.Edge).valueOr:
        raiseAssert error
    check kc.mix.isNone()

  test "an explicit mix=false survives Core mode":
    var kc = defaultKernelConf().valueOr:
      raiseAssert error
    kc.mix = Opt.some(false)
    applyMode(kc, LogosDeliveryMode.Core)
    check kc.mix == Opt.some(false)

  test "an Edge node with the Messaging API mounts no mix by default":
    let conf = LogosDeliveryConf.init(
      EntryLayer.messaging,
      LogosDeliveryMode.Edge,
      "",
      MessagingClientConf(),
      ReliableChannelManagerConf(),
    ).valueOr:
      raiseAssert error
    check:
      conf.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.None)
      WakuNodeConf(conf.kernelConf).mix.isNone()

  test "a Core node at the kernel entry layer mounts mix as CoreModeMix says":
    let conf = LogosDeliveryConf.init(
      EntryLayer.kernel,
      LogosDeliveryMode.Core,
      "",
      MessagingClientConf(),
      ReliableChannelManagerConf(),
    ).valueOr:
      raiseAssert error
    check:
      conf.messagingConf.isNone()
      WakuNodeConf(conf.kernelConf).mix == CoreModeMix

  test "an Edge node at the kernel entry layer does not mount mix":
    let conf = LogosDeliveryConf.init(
      EntryLayer.kernel,
      LogosDeliveryMode.Edge,
      "",
      MessagingClientConf(),
      ReliableChannelManagerConf(),
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(conf.kernelConf).mix.isNone()

suite "MessagingClientConf - mix override":
  test "mix=false in the messaging config turns a Core node's mix off":
    let conf = LogosDeliveryConf.init(
      EntryLayer.messaging,
      LogosDeliveryMode.Core,
      "",
      MessagingClientConf(mix: Opt.some(false)),
      ReliableChannelManagerConf(),
    ).valueOr:
      raiseAssert error
    check:
      WakuNodeConf(conf.kernelConf).mix == Opt.some(false)
      conf.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.None)

  test "mix=false is accepted as a messaging override key":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Core", "messagingOverrides": {"mix": false}}"""
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(lc.kernelConf).mix == Opt.some(false)

suite "MessagingClientConf - field mapping + transport policy":
  test "set fields are written to their kernel counterparts":
    let mc = MessagingClientConf(
      clusterId: Opt.some(3'u16),
      numShardsInCluster: Opt.some(4'u16),
      maxMessageSize: Opt.some("150KiB"),
    )
    let kc = mc.toWakuNodeConf(LogosDeliveryMode.Core).valueOr:
      raiseAssert error
    check:
      kc.clusterId == Opt.some(3'u16)
      kc.numShardsInNetwork == 4
      kc.maxMessageSize == "150KiB"

  test "messaging transport defaults: ephemeral ports, websocket off, quic on":
    let kc = MessagingClientConf().toWakuNodeConf(LogosDeliveryMode.Core).valueOr:
        raiseAssert error
    check:
      kc.tcpPort == Port(0)
      kc.discv5UdpPort == Port(0)
      kc.websocketSupport == false
      kc.quicSupport == true

  test "nat and storage defaults are the CLI defaults":
    let kc = MessagingClientConf().toWakuNodeConf(LogosDeliveryMode.Core).valueOr:
        raiseAssert error
    let cli = defaultKernelConf().valueOr:
      raiseAssert error
    check:
      kc.nat == cli.nat
      kc.localStoragePath == cli.localStoragePath

  test "an explicit nat overrides the default":
    let kc = MessagingClientConf(nat: Opt.some("none")).toWakuNodeConf(
      LogosDeliveryMode.Core
    ).valueOr:
      raiseAssert error
    check kc.nat == "none"

  test "explicit transport overrides win":
    let mc = MessagingClientConf(
      p2pTcpPort: Opt.some(Port(1234)),
      websocketSupport: Opt.some(true),
      quicSupport: Opt.some(false),
    )
    let kc = mc.toWakuNodeConf(LogosDeliveryMode.Core).valueOr:
      raiseAssert error
    check:
      kc.tcpPort == Port(1234)
      kc.websocketSupport == true
      kc.quicSupport == false

  test "the mix key and the mix nodes reach the kernel":
    let mixNode = parseMixNode(TestMixNode).valueOr:
      raiseAssert error
    let mc =
      MessagingClientConf(mixKey: Opt.some(TestMixKey), mixNodes: Opt.some(@[mixNode]))
    let kc = mc.toWakuNodeConf(LogosDeliveryMode.Core).valueOr:
      raiseAssert error
    check:
      kc.mixkey == Opt.some(TestMixKey)
      kc.mixnodes == @[mixNode]

  test "the mix RLN options reach the kernel":
    let mc = MessagingClientConf(
      mixRlnRegistryId: Opt.some(TestMixRlnRegistryId),
      mixRlnIdentifierHex: Opt.some(TestMixRlnIdentifierHex),
      mixRlnMetadataTopic: Opt.some(TestMixRlnMetadataTopic),
    )
    let kc = mc.toWakuNodeConf(LogosDeliveryMode.Core).valueOr:
      raiseAssert error
    check:
      kc.mixRlnRegistryId == TestMixRlnRegistryId
      kc.mixRlnIdentifierHex == TestMixRlnIdentifierHex
      kc.mixRlnMetadataTopic == TestMixRlnMetadataTopic

suite "MessagingClientConf - preset resolution":
  test "resolvePreset lifts only messaging-exclusive fields, not kernel-mirrored ones":
    let mc = resolvePreset("twn").valueOr:
      raiseAssert error
    check:
      mc.reliabilityEnabled.isSome()
      mc.clusterId.isNone()
      mc.maxMessageSize.isNone()

  test "resolvePreset does not lift entryNodes":
    let mc = resolvePreset("logostest").valueOr:
      raiseAssert error
    check mc.entryNodes.isNone()

  test "empty preset resolves to an empty config":
    let mc = resolvePreset("").valueOr:
      raiseAssert error
    check:
      mc.clusterId.isNone()
      mc.maxMessageSize.isNone()

  test "a messaging override of a kernel-mirrored field wins over the preset":
    let presetConf = resolvePreset("logos.dev").valueOr:
      raiseAssert error
    let merged =
      merge(presetConf, MessagingClientConf(numShardsInCluster: Opt.some(1'u16)))
    var kernelConf = toWakuNodeConf(merged, LogosDeliveryMode.Core).valueOr:
      raiseAssert error
    kernelConf.preset = "logos.dev"
    let wakuConf = kernelConf.toWakuConf().valueOr:
      raiseAssert error
    check:
      wakuConf.shardingConf.kind == AutoSharding
      wakuConf.shardingConf.numShards == 1

suite "MessagingClientConf - merge (override wins)":
  test "a set override field wins; unset keeps the base":
    let base =
      MessagingClientConf(clusterId: Opt.some(1'u16), maxMessageSize: Opt.some("1MB"))
    let overrides = MessagingClientConf(clusterId: Opt.some(2'u16))
    let mc = merge(base, overrides)
    check:
      mc.clusterId == Opt.some(2'u16) # override wins
      mc.maxMessageSize == Opt.some("1MB") # base preserved

  test "rate-limit fields override independently through merge":
    let base = MessagingClientConf(
      rateLimitEnabled: Opt.some(true),
      rateLimitEpochPeriodSec: Opt.some(30'u64),
      rateLimitMessagesPerEpoch: Opt.some(5'u64),
    )
    let overrides = MessagingClientConf(rateLimitMessagesPerEpoch: Opt.some(9'u64))
    let rl = merge(base, overrides).rateLimitConfig()
    check:
      rl.enabled # base preserved
      rl.epochPeriodSec == 30 # base preserved
      rl.messagesPerEpoch == 9 # override wins

suite "MessagingClientConf - rate-limit config":
  test "unset rate-limit fields fall back to DefaultRateLimitConfig":
    check MessagingClientConf().rateLimitConfig() == DefaultRateLimitConfig

  test "each set rate-limit field replaces only its default":
    let rl = MessagingClientConf(rateLimitEnabled: Opt.some(true)).rateLimitConfig()
    check:
      rl.enabled
      rl.epochPeriodSec == DefaultRateLimitConfig.epochPeriodSec
      rl.messagesPerEpoch == DefaultRateLimitConfig.messagesPerEpoch

proc warningsOf(lc: LogosDeliveryConf): seq[string] =
  let conf = WakuNodeConf(lc.kernelConf)
  let defaults = defaultKernelConf(ModeProtocolFlags()).get()
  let wakuConf = conf.toWakuConf().valueOr:
    raiseAssert error
  return ignoredFlagWarnings(conf, defaults, wakuConf)

suite "parseLogosDeliveryConf - JSON parsing":
  test "empty object resolves to a full Core node conf":
    let lc = parseLogosDeliveryConf("{}").valueOr:
      raiseAssert error
    check:
      lc.messagingConf.isSome() # full node: messaging + channels mounted
      lc.channelsConf.isSome()
      WakuNodeConf(lc.kernelConf).relay == Opt.some(true) # Core enables relay
      WakuNodeConf(lc.kernelConf).clusterId.isNone() # no cluster set

  test "mode + preset fold into the kernel conf":
    let lc = parseLogosDeliveryConf("""{"mode": "Edge", "preset": "logostest"}""").valueOr:
      raiseAssert error
    let kc = WakuNodeConf(lc.kernelConf)
    check:
      kc.preset == "logostest"
      kc.relay == Opt.some(false) # Edge disables relay

  test "messaging overrides split: kernel fields to the kernel, reliability to the record":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Core", "messagingOverrides": {"clusterId": 7, "reliabilityEnabled": true}}"""
    ).valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check:
      WakuNodeConf(lc.kernelConf).clusterId == Opt.some(7'u16) # kernel field
      lc.messagingConf.get().reliabilityEnabled == Opt.some(true) # messaging-only

  test "localStoragePath override maps to the kernel":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Core", "messagingOverrides": {"localStoragePath": "/tmp/inst-1/data"}}"""
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(lc.kernelConf).localStoragePath == "/tmp/inst-1/data"

  test "nat override maps to the kernel":
    ## The structured shape is what the FFI and the JSON config use; without
    ## this the only way to reach `nat` was the legacy flat blob.
    let lc = parseLogosDeliveryConf(
      """{"mode": "Core", "messagingOverrides": {"nat": "none"}}"""
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(lc.kernelConf).nat == "none"

  test "messaging overrides are recorded verbatim, unset fields left none":
    let lc = parseLogosDeliveryConf("""{"messagingOverrides": {"clusterId": 7}}""").valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    let overrides = lc.messagingConf.get()
    check:
      overrides.clusterId == Opt.some(7'u16) # the user's override, kept as given
      overrides.reliabilityEnabled.isNone() # user didn't set it, so it stays none

  test "a preset resolves reliability into the messaging record":
    let lc = parseLogosDeliveryConf("""{"preset": "twn"}""").valueOr:
      raiseAssert error
    # the user set no reliability override, but the preset supplies one
    require lc.messagingConf.isSome()
    check lc.messagingConf.get().reliabilityEnabled.isSome()

  test "a clusterId override of 2 keeps the logos.test preset":
    let lc = parseLogosDeliveryConf(
      """{"preset": "logos.test", "messagingOverrides": {"clusterId": 2}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    check:
      wakuConf.clusterId == 2
      wakuConf.staticNodes == NetworkPresetConf.LogosTestConf().entryNodes

  test "an anonymity override reaches the messaging record and mounts mix":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"anonymityLevel": "Required"}}"""
    ).valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check:
      lc.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.Required)
      WakuNodeConf(lc.kernelConf).mix == Opt.some(true)

  test "a messaging override sets the external addresses":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"ext-multiaddr": ["/dns4/node.example.org/tcp/30303"], "dns4-domain-name": "node.example.org"}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    check:
      wakuConf.endpointConf.extMultiAddrs ==
        @[MultiAddress.init("/dns4/node.example.org/tcp/30303").get()]
      wakuConf.endpointConf.dns4DomainName == Opt.some("node.example.org")

  test "a messaging override sets the RLN credentials":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rln-relay-eth-contract-address": "0x0000000000000000000000000000000000000001", "rln-relay-chain-id": 1, "rln-relay-eth-client-address": ["http://localhost:8545"], "rln-relay-cred-path": "/keystore.json", "rln-relay-cred-password": "secret", "rln-relay-membership-index": 7}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    require wakuConf.rlnEvmConf.isSome()
    let rlnConf = wakuConf.rlnEvmConf.get()
    let creds = rlnConf.creds.valueOr:
      RlnCreds(path: "", password: "")
    check:
      creds.path == "/keystore.json"
      creds.password == "secret"
      rlnConf.credIndex == Opt.some(7'u)

  test "a messaging override sets the service rate limits":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rate-limit": ["lightpush:100/1s"]}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    check wakuConf.rateLimit[LIGHTPUSH] == (100, 1.seconds)

  test "a messaging override sets the mix key and the mix nodes":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"anonymityLevel": "Required", "mixkey": "$1", "mixnode": ["$2"]}}""" %
        [TestMixKey, TestMixNode]
    ).valueOr:
      raiseAssert error
    let kernel = WakuNodeConf(lc.kernelConf)
    let wakuConf = kernel.toWakuConf().valueOr:
      raiseAssert error
    require wakuConf.mixConf.isSome()
    check:
      kernel.mixkey == Opt.some(TestMixKey)
      wakuConf.mixConf.get().mixNodes == @[parseMixNode(TestMixNode).get()]

  test "a messaging override sets the mix RLN options":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"anonymityLevel": "Required", "mix-rln-registry-id": "$1", "mix-rln-identifier-hex": "$2", "mix-rln-metadata-topic": "$3"}}""" %
        [TestMixRlnRegistryId, TestMixRlnIdentifierHex, TestMixRlnMetadataTopic]
    ).valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    require wakuConf.mixConf.isSome()
    let mixRlnConfig = wakuConf.mixConf.get().mixRlnConfig
    require mixRlnConfig.isSome()
    check:
      mixRlnConfig.get().registryId == TestMixRlnRegistryId
      mixRlnConfig.get().rlnIdentifierHex == TestMixRlnIdentifierHex
      mixRlnConfig.get().metadataTopic == TestMixRlnMetadataTopic

  test "a flat blob sets the mix option to allow all addresses":
    let lc = parseLogosDeliveryConf(
      """{"mix": true, "mix-allow-all-addresses": true}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    require wakuConf.mixConf.isSome()
    check wakuConf.mixConf.get().allowAllAddresses

  test "a messaging override sets the mix option to allow all addresses":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"anonymityLevel": "Required", "mix-allow-all-addresses": true}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    require wakuConf.mixConf.isSome()
    check wakuConf.mixConf.get().allowAllAddresses

  test "a messaging override sets mix key rotation":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"anonymityLevel": "Required", "mix-key-rotation": true}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    require wakuConf.mixConf.isSome()
    check wakuConf.mixConf.get().keyRotation

  test "a messaging override sets mix cover traffic and rate fraction":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"anonymityLevel": "Required", "mix-cover-traffic": false, "mix-cover-rate-fraction": 0.3}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    require wakuConf.mixConf.isSome()
    check:
      wakuConf.mixConf.get().coverTraffic == Opt.some(false)
      wakuConf.mixConf.get().coverRateFraction == 0.3

  test "a messaging override rln-relay=false is recorded for the node":
    let lc = parseLogosDeliveryConf("""{"messagingOverrides": {"rln-relay": false}}""").valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    check:
      wakuConf.rlnRelay == Opt.some(false)
      wakuConf.rlnEvmConf.isNone()

  test "rln-relay=true with no on-chain source leaves the backend to the host":
    let lc = parseLogosDeliveryConf("""{"messagingOverrides": {"rln-relay": true}}""").valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    check:
      wakuConf.rlnRelay == Opt.some(true)
      wakuConf.rlnEvmConf.isNone()

  test "a mix conf does not allow all addresses by default":
    let lc = parseLogosDeliveryConf("""{"mix": true}""").valueOr:
      raiseAssert error
    let wakuConf = WakuNodeConf(lc.kernelConf).toWakuConf().valueOr:
        raiseAssert error
    require wakuConf.mixConf.isSome()
    check not wakuConf.mixConf.get().allowAllAddresses

  test "a flat blob's anonymity level is lifted to the messaging record":
    let lc = parseLogosDeliveryConf("""{"anonymityLevel": "Preferred"}""").valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check:
      lc.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.Preferred)
      WakuNodeConf(lc.kernelConf).mix == Opt.some(true)

  test "a flat blob asking for anonymity while disabling mix is rejected":
    check parseLogosDeliveryConf("""{"anonymityLevel": "Required", "mix": false}""")
      .isErr()

  test "channelsOverrides fold into the channel conf":
    let lc = parseLogosDeliveryConf(
      """{"channelsOverrides": {"rateLimitEnabled": true, "sdsMaxRetransmissions": 9}}"""
    ).valueOr:
      raiseAssert error
    require lc.channelsConf.isSome()
    let channels = lc.channelsConf.get()
    check:
      channels.rateLimitEnabled == Opt.some(true)
      channels.sdsMaxRetransmissions == Opt.some(9)

  test "rate-limit overrides are settable by field name":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rateLimitEnabled": true,
           "rateLimitEpochPeriodSec": 30, "rateLimitMessagesPerEpoch": 5,
           "rateLimitApproachedThresholdPercent": 60}}"""
    ).valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check lc.messagingConf.get().rateLimitConfig() ==
      RateLimitConfig(
        enabled: true,
        epochPeriodSec: 30,
        messagesPerEpoch: 5,
        approachedThresholdPercent: 60,
      )

  test "rate-limit overrides are settable by CLI switch name":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rate-limit-enabled": true,
           "rate-limit-epoch-sec": 30, "rate-limit-messages-per-epoch": 5,
           "rate-limit-approached-threshold-percent": 60}}"""
    ).valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    let mc = lc.messagingConf.get()
    check:
      mc.rateLimitEnabled == Opt.some(true)
      mc.rateLimitEpochPeriodSec == Opt.some(30'u64)
      mc.rateLimitMessagesPerEpoch == Opt.some(5'u64)
      mc.rateLimitApproachedThresholdPercent == Opt.some(60'u64)

  test "a partial rate-limit override leaves the rest at the defaults":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rate-limit-messages-per-epoch": 5}}"""
    ).valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    let rl = lc.messagingConf.get().rateLimitConfig()
    check:
      not rl.enabled
      rl.epochPeriodSec == DefaultRateLimitConfig.epochPeriodSec
      rl.messagesPerEpoch == 5
      rl.approachedThresholdPercent == DefaultRateLimitConfig.approachedThresholdPercent

  test "an invalid rate-limit value is rejected":
    check parseLogosDeliveryConf(
      """{"messagingOverrides": {"rate-limit-epoch-sec": "soon"}}"""
    )
      .isErr()

  test "invalid mode is rejected (Core or Edge only)":
    check parseLogosDeliveryConf("""{"mode": "bogus"}""").isErr()
    check parseLogosDeliveryConf("""{"mode": "noMode"}""").isErr()
    check parseLogosDeliveryConf("""{"mode": ""}""").isErr()

  test "invalid JSON is rejected":
    check parseLogosDeliveryConf("{ not json }").isErr()

  test "a truly unknown top-level key is rejected (flat walker rejects the field)":
    # NB: a *known* WakuNodeConf field at top level (e.g. logLevel) is now accepted
    # as a flat blob; only a field that is not a WakuNodeConf field is rejected.
    check parseLogosDeliveryConf("""{"totallyBogusField": "x", "mode": "Core"}""").isErr()

  test "override keys accept CLI switch names":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"cluster-id": 7, "reliability": true, "tcp-port": 1234}}"""
    ).valueOr:
      raiseAssert error
    let kc = WakuNodeConf(lc.kernelConf)
    require lc.messagingConf.isSome()
    check:
      kc.clusterId == Opt.some(7'u16)
      lc.messagingConf.get().reliabilityEnabled == Opt.some(true) # messaging-only
      kc.tcpPort == Port(1234)

  test "the anonymity-level switch name is accepted as an override key":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"anonymity-level": "Required"}}"""
    ).valueOr:
      raiseAssert error
    check:
      lc.messagingConf.get(MessagingClientConf()).anonymityLevel ==
        Opt.some(AnonymityLevel.Required)
      WakuNodeConf(lc.kernelConf).mix == Opt.some(true)

  test "the anonymity-level switch name in a flat blob is lifted to the messaging record":
    let lc = parseLogosDeliveryConf("""{"anonymity-level": "Preferred"}""").valueOr:
      raiseAssert error
    check:
      lc.messagingConf.get(MessagingClientConf()).anonymityLevel ==
        Opt.some(AnonymityLevel.Preferred)
      WakuNodeConf(lc.kernelConf).mix == Opt.some(true)

  test "anonymityLevel set via both its name and its switch name is rejected":
    check "was set twice" in
      parseLogosDeliveryConf(
        """{"messagingOverrides": {"anonymityLevel": "Required", "anonymity-level": "Required"}}"""
      )
      .errorOr("accepted")

  test "unknown keys inside an overrides body are rejected":
    check parseLogosDeliveryConf("""{"messagingOverrides": {"bogusKey": 1}}""").isErr()
    check parseLogosDeliveryConf("""{"channelsOverrides": {"bogusKey": 1}}""").isErr()

  test "a field set via both its name and its switch name is rejected":
    check parseLogosDeliveryConf(
      """{"messagingOverrides": {"clusterId": 5, "cluster-id": 5}}"""
    )
      .isErr()

  test "logLevel and nodeKey parse via switch names and map to the kernel":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"log-level": "DEBUG", "log-format": "JSON", "log-output": "stderr", "nodekey": "0d714a1fada214dead6dc9c7274581ec20ff292451866e7d6d677dc818e8ccd2"}}"""
    ).valueOr:
      raiseAssert error
    let kc = WakuNodeConf(lc.kernelConf)
    check:
      kc.logLevel == logging.LogLevel.DEBUG
      kc.logFormat == logging.LogFormat.JSON
      kc.logOutput == logging.StderrLogOutput
      kc.nodekey.isSome()

  test "a null value leaves the field unset":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"store": null, "clusterId": 7}}"""
    ).valueOr:
      raiseAssert error
    let kc = WakuNodeConf(lc.kernelConf)
    check:
      kc.clusterId == Opt.some(7'u16)
      kc.store == Opt.some(false) # null left store unset; Core does not enable it

  test "an invalid Ethereum RPC URL is rejected at parse time":
    check parseLogosDeliveryConf(
      """{"messagingOverrides": {"rln-relay-eth-client-address": ["ws://node:8546"]}}"""
    )
      .isErr()
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rln-relay-eth-client-address": ["http://localhost:8540/"]}}"""
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(lc.kernelConf).ethClientUrls.len == 1

  test "the LEZ RLN options are not accepted from configuration":
    # The RLN plugin is installed over FFI and carries its own configuration.
    for key in ["rln-lez", "rln-registry-id", "rln-identifier", "rln-registry-options"]:
      check parseLogosDeliveryConf("{\"messagingOverrides\": {\"" & key & "\": \"x\"}}")
        .isErr()

  test "store backend fields fold into the kernel conf":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"store": true, "store-message-db-url": "sqlite://test.db", "store-message-retention-policy": "time:3600", "store-max-num-db-connections": 7}}"""
    ).valueOr:
      raiseAssert error
    let kc = WakuNodeConf(lc.kernelConf)
    check:
      kc.store == Opt.some(true)
      kc.storeMessageDbUrl == "sqlite://test.db"
      kc.storeMessageRetentionPolicy == "time:3600"
      kc.storeMaxNumDbConnections == 7

  test "kernel entry layer parses a raw kernelConf":
    let lc = parseLogosDeliveryConf(
      """{"entrylayer": "kernel", "kernelConf": {"relay": false, "maxMessageSize": "150KiB"}}"""
    ).valueOr:
      raiseAssert error
    check:
      lc.messagingConf.isNone() # kernel-only: no upper layers
      lc.channelsConf.isNone()
    let kc = WakuNodeConf(lc.kernelConf)
    check:
      kc.relay == Opt.some(false)
      kc.maxMessageSize == "150KiB"

  test "kernel entry layer requires a kernelConf":
    check parseLogosDeliveryConf("""{"entrylayer": "kernel"}""").isErr()

  test "kernel entry layer rejects anything besides kernelConf":
    check parseLogosDeliveryConf(
      """{"entrylayer": "kernel", "kernelConf": {}, "messagingOverrides": {"clusterId": 1}}"""
    )
      .isErr()
    # a preset for a kernel node goes inside kernelConf (WakuNodeConf.preset); the
    # kernel entry layer treats kernelConf as a finished object and overlays nothing
    check parseLogosDeliveryConf(
      """{"entrylayer": "kernel", "kernelConf": {}, "preset": "twn"}"""
    )
      .isErr()

  test "kernelConf is rejected outside the kernel entry layer":
    # kernelConf is a kernel-entry-layer wrapper. Under messaging/channels it is
    # neither consumed by the structured path nor a flat kernel field, so it must
    # surface as an unknown key.
    check parseLogosDeliveryConf("""{"mode": "core", "kernelConf": {}}""").isErr()

  test "an empty config warns about the websocket port":
    # TODO: logos-delivery#4553
    let lc = parseLogosDeliveryConf("{}").valueOr:
      raiseAssert error
    check warningsOf(lc) ==
      @["--websocket-port is ignored: --websocket-support is not enabled"]

suite "LogosDelivery.new - construction (the app-dev entry)":
  asyncTest "builds the full messaging stack from mode + overrides":
    var node: LogosDelivery
    lockNewGlobalBrokerContext:
      node = (
        await LogosDelivery.new(
          mode = LogosDeliveryMode.Core,
          preset = "",
          messagingOverrides = MessagingClientConf(
            clusterId: Opt.some(3'u16),
            numShardsInCluster: Opt.some(1'u16),
            listenIpv4: Opt.some(parseIpAddress("0.0.0.0")),
            reliabilityEnabled: Opt.some(true),
          ),
        )
      ).valueOr:
        raiseAssert error
    check:
      not node.waku.isNil()
      not node.messagingClient.isNil()
      not node.reliableChannelManager.isNil()
    (await node.stop()).expect("stop")

  asyncTest "builds from a network preset":
    var node: LogosDelivery
    lockNewGlobalBrokerContext:
      node = (
        await LogosDelivery.new(
          mode = LogosDeliveryMode.Core,
          preset = "logostest",
          messagingOverrides =
            MessagingClientConf(listenIpv4: Opt.some(parseIpAddress("0.0.0.0"))),
        )
      ).valueOr:
        raiseAssert error
    check not node.waku.isNil()
    (await node.stop()).expect("stop")

suite "MessagingClientConf - store override":
  test "store opt-in overrides the mode default; protocol flags follow the mode":
    let kc = MessagingClientConf(store: Opt.some(true)).toWakuNodeConf(
      LogosDeliveryMode.Edge
    ).valueOr:
      raiseAssert error
    check:
      kc.store == Opt.some(true) # Edge defaults store off; the explicit opt-in wins
      kc.relay == Opt.some(false)
        # MessagingClientConf has no relay field (per spec); only the mode
        # sets relay on the library API path

  test "configured-store-nodes-only reaches the kernel":
    let kc = MessagingClientConf(configuredStoreNodesOnly: Opt.some(true)).toWakuNodeConf(
      LogosDeliveryMode.Edge
    ).valueOr:
      raiseAssert error
    check kc.configuredStoreNodesOnly

suite "MessagingClientConf - mix hop addresses":
  test "the mix option to allow all addresses reaches the kernel":
    let kc = MessagingClientConf(mixAllowAllAddresses: Opt.some(true)).toWakuNodeConf(
      LogosDeliveryMode.Core
    ).valueOr:
      raiseAssert error
    check kc.mixAllowAllAddresses

suite "MessagingClientConf - mix key rotation":
  test "the mix key rotation option reaches the kernel":
    let kc = MessagingClientConf(mixKeyRotation: Opt.some(true)).toWakuNodeConf(
      LogosDeliveryMode.Core
    ).valueOr:
      raiseAssert error
    check kc.mixKeyRotation == Opt.some(true)

proc kernelWithAnonymity(level: Opt[AnonymityLevel]): WakuNodeConf =
  ## The kernel config of a Messaging API node with this anonymity level.
  let conf = LogosDeliveryConf.init(
    KernelConf(defaultTestWakuNodeConf()),
    MessagingClientConf(anonymityLevel: level),
    Opt.none(ReliableChannelManagerConf),
  ).valueOr:
    raiseAssert error
  return WakuNodeConf(conf.kernelConf)

suite "LogosDeliveryConf - anonymity level":
  test "an anonymity level above None asks the kernel to mount mix":
    check kernelWithAnonymity(Opt.some(AnonymityLevel.Required)).mix == Opt.some(true)

  test "None leaves mix alone":
    check kernelWithAnonymity(Opt.some(AnonymityLevel.None)).mix.isNone()

  test "an unset anonymity level defaults to None and mounts no mix":
    let conf = LogosDeliveryConf.init(
      KernelConf(defaultTestWakuNodeConf()),
      MessagingClientConf(),
      Opt.none(ReliableChannelManagerConf),
    ).valueOr:
      raiseAssert error
    check:
      DefaultAnonymityLevel == AnonymityLevel.None
      conf.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.None)
      WakuNodeConf(conf.kernelConf).mix.isNone()

  test "an unset anonymity level with mix=false is None, not an error":
    var kernel = defaultTestWakuNodeConf()
    kernel.mix = Opt.some(false)
    let conf = LogosDeliveryConf.init(
      KernelConf(kernel), MessagingClientConf(), Opt.none(ReliableChannelManagerConf)
    ).valueOr:
      raiseAssert error
    check:
      conf.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.None)
      WakuNodeConf(conf.kernelConf).mix == Opt.some(false)

  test "an anonymity level above None with mix=false is an error":
    var kernel = defaultTestWakuNodeConf()
    kernel.mix = Opt.some(false)
    check LogosDeliveryConf
      .init(
        KernelConf(kernel),
        MessagingClientConf(anonymityLevel: Opt.some(AnonymityLevel.Preferred)),
        Opt.none(ReliableChannelManagerConf),
      )
      .isErr()

  test "a raw kernel config takes the mix option to allow all addresses from the messaging config":
    let conf = LogosDeliveryConf.init(
      KernelConf(defaultTestWakuNodeConf()),
      MessagingClientConf(
        anonymityLevel: Opt.some(AnonymityLevel.Required),
        mixAllowAllAddresses: Opt.some(true),
      ),
      Opt.none(ReliableChannelManagerConf),
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(conf.kernelConf).mixAllowAllAddresses

  test "a raw kernel config takes the mix key rotation option from the messaging config":
    let conf = LogosDeliveryConf.init(
      KernelConf(defaultTestWakuNodeConf()),
      MessagingClientConf(
        anonymityLevel: Opt.some(AnonymityLevel.Required),
        mixKeyRotation: Opt.some(true),
      ),
      Opt.none(ReliableChannelManagerConf),
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(conf.kernelConf).mixKeyRotation == Opt.some(true)

  test "the mix protocol config is built, not just the ENR capability bit":
    let wakuConf = kernelWithAnonymity(Opt.some(AnonymityLevel.Preferred))
      .toWakuConf().valueOr:
        raiseAssert error
    check wakuConf.mixConf.isSome()

  test "a raw kernel config takes the mix key and the mix nodes from the messaging config":
    let mixNode = parseMixNode(TestMixNode).valueOr:
      raiseAssert error
    let conf = LogosDeliveryConf.init(
      KernelConf(defaultTestWakuNodeConf()),
      MessagingClientConf(
        anonymityLevel: Opt.some(AnonymityLevel.Required),
        mixKey: Opt.some(TestMixKey),
        mixNodes: Opt.some(@[mixNode]),
      ),
      Opt.none(ReliableChannelManagerConf),
    ).valueOr:
      raiseAssert error
    let kernel = WakuNodeConf(conf.kernelConf)
    check:
      kernel.mixkey == Opt.some(TestMixKey)
      kernel.mixnodes == @[mixNode]

  test "a raw kernel config takes the mix RLN options from the messaging config":
    let conf = LogosDeliveryConf.init(
      KernelConf(defaultTestWakuNodeConf()),
      MessagingClientConf(
        anonymityLevel: Opt.some(AnonymityLevel.Required),
        mixRlnRegistryId: Opt.some(TestMixRlnRegistryId),
        mixRlnIdentifierHex: Opt.some(TestMixRlnIdentifierHex),
        mixRlnMetadataTopic: Opt.some(TestMixRlnMetadataTopic),
      ),
      Opt.none(ReliableChannelManagerConf),
    ).valueOr:
      raiseAssert error
    let kernel = WakuNodeConf(conf.kernelConf)
    check:
      kernel.mixRlnRegistryId == TestMixRlnRegistryId
      kernel.mixRlnIdentifierHex == TestMixRlnIdentifierHex
      kernel.mixRlnMetadataTopic == TestMixRlnMetadataTopic

suite "LogosDelivery.new - raw kernel construction":
  asyncTest "a kernel-only node mounts the kernel only; start/stop tolerate the nil layers":
    let kernel = defaultTestWakuNodeConf()
    var node: LogosDelivery
    lockNewGlobalBrokerContext:
      node = (await LogosDelivery.new(KernelConf(kernel))).valueOr:
        raiseAssert error
    check:
      not node.waku.isNil()
      node.messagingClient.isNil() # no messaging client on a fleet node
      node.reliableChannelManager.isNil() # no channel manager either
    # start()/stop() must skip the nil messaging + channel layers, not deref them
    (await node.start()).expect("start")
    (await node.stop()).expect("stop")

# [Legacy flat JSON config] These suites cover the legacy flat shape; delete them
# together with parseFlatConf when flat-shape support is dropped.
suite "parseLogosDeliveryConf - flat WakuNodeConf shape (interop compatibility)":
  test "a flat blob of kernel fields is detected and parsed as a full stack":
    let lc = parseLogosDeliveryConf(
      """{"relay": true, "clusterId": 7, "store": true, "filter": false}"""
    ).valueOr:
      raiseAssert error
    check:
      WakuNodeConf(lc.kernelConf).relay == Opt.some(true)
      WakuNodeConf(lc.kernelConf).clusterId == Opt.some(7'u16)
      lc.messagingConf.isSome() # full stack
      lc.channelsConf.isSome()

  test "a flat blob carries the messaging REST cache capacity by switch or field name":
    let bySwitch = parseLogosDeliveryConf(
      """{"rest": true, "rest-messaging-cache-capacity": 7}"""
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(bySwitch.kernelConf).restMessagingCacheCapacity == 7'u32
    let byField = parseLogosDeliveryConf(
      """{"rest": true, "restMessagingCacheCapacity": 9}"""
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(byField.kernelConf).restMessagingCacheCapacity == 9'u32

  test "flat blob carrying mode: mode expands to flags, explicit flags override":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Edge", "relay": true, "clusterId": 7}"""
    ).valueOr:
      raiseAssert error
    check:
      WakuNodeConf(lc.kernelConf).relay == Opt.some(true)
        # explicit flat field overrides the Edge default
      WakuNodeConf(lc.kernelConf).filter == Opt.some(false)
        # Edge default, not set explicitly
      WakuNodeConf(lc.kernelConf).clusterId == Opt.some(7'u16)

  test "flat blob's reliabilityEnabled routes to the messaging conf, not the kernel":
    let lc = parseLogosDeliveryConf("""{"relay": true, "reliabilityEnabled": true}""").valueOr:
      raiseAssert error
    check:
      lc.messagingConf.get().reliabilityEnabled == Opt.some(true)

  test "an unknown key in a flat blob is rejected":
    check parseLogosDeliveryConf("""{"relay": true, "bogusKey": 1}""").isErr()

  test "a flat blob's preset lifts reliability into the messaging record":
    # twn defines a p2pReliability; the flat path must resolve it into the messaging
    # conf (the kernel no longer carries reliability), matching master.
    let lc = parseLogosDeliveryConf("""{"preset": "twn", "relay": true}""").valueOr:
      raiseAssert error
    let fromPreset = resolvePreset("twn").valueOr:
      raiseAssert error
    check lc.messagingConf.get().reliabilityEnabled == fromPreset.reliabilityEnabled

  test "port 0 (auto-allocate) is accepted in a flat blob":
    let lc = parseLogosDeliveryConf(
      """{"relay": true, "tcpPort": 0, "discv5UdpPort": 0}"""
    ).valueOr:
      raiseAssert error
    check:
      WakuNodeConf(lc.kernelConf).tcpPort == Port(0)
      WakuNodeConf(lc.kernelConf).discv5UdpPort == Port(0)

  test "port 0 is accepted in structured messagingOverrides":
    let lc = parseLogosDeliveryConf("""{"messagingOverrides": {"tcp-port": 0}}""").valueOr:
      raiseAssert error
    check lc.messagingConf.get().p2pTcpPort == Opt.some(Port(0))

  test "mode/preset with no bare field stays structured; a bare field flips it to flat":
    # No bare kernel field -> structured: mode owns relay, no per-flag override.
    let structured = parseLogosDeliveryConf(
      """{"mode": "Edge", "preset": "logostest"}"""
    ).valueOr:
      raiseAssert error
    check WakuNodeConf(structured.kernelConf).relay == Opt.some(false) # Edge, structured
    # Adding a bare kernel field (relay) flips to flat, where the explicit flag wins;
    # relay == true is only reachable via the flat path, so it proves the routing.
    let flat = parseLogosDeliveryConf(
      """{"mode": "Edge", "preset": "logostest", "relay": true}"""
    ).valueOr:
      raiseAssert error
    check:
      WakuNodeConf(flat.kernelConf).relay == Opt.some(true)
      WakuNodeConf(flat.kernelConf).preset == "logostest"

  test "a wrapper key alongside a bare kernel field is rejected, not split":
    # A wrapper key (messagingOverrides) marks the structured shape, so the blob does
    # not flip to flat; the leftover bare field (relay) then has no structured home and
    # is rejected. Guards against the discriminator silently splitting a mixed object.
    check parseLogosDeliveryConf("""{"messagingOverrides": {}, "relay": true}""").isErr()

suite "LogosDeliveryNodeConf - CLI frontend translation (resolveCliConf)":
  proc cliConf(
      entryLayer: EntryLayer, mode = Opt.none(LogosDeliveryMode)
  ): LogosDeliveryNodeConf =
    var conf = defaultLogosDeliveryNodeConf().expect("defaults")
    conf.entryLayer = entryLayer
    conf.mode = mode
    return conf

  test "kernel entry: no upper layers; no mode is applied":
    let plan = resolveCliConf(cliConf(EntryLayer.kernel)).expect("translate")
    check:
      plan.messagingConf.isNone()
      plan.channelsConf.isNone()
      WakuNodeConf(plan.kernelConf).relay == Opt.some(true)
        # no mode ran; `DefaultKernelModeFlags` applies

  test "kernel entry rejects an explicit mode":
    check resolveCliConf(cliConf(EntryLayer.kernel, Opt.some(LogosDeliveryMode.Edge)))
      .isErr()

  test "channels entry: both layer configs present; the mode runs":
    let plan = resolveCliConf(
        cliConf(EntryLayer.channels, Opt.some(LogosDeliveryMode.Edge))
      )
      .expect("translate")
    check:
      plan.messagingConf.isSome()
      plan.channelsConf.isSome()
      WakuNodeConf(plan.kernelConf).relay == Opt.some(false) # set by the Edge mode

  test "an unset mode resolves to Core":
    let plan = resolveCliConf(cliConf(EntryLayer.messaging)).expect("translate")
    check:
      plan.channelsConf.isNone()
      WakuNodeConf(plan.kernelConf).relay == Opt.some(true) # set by the Core mode

  test "an explicit flag has priority over the mode":
    var conf = cliConf(EntryLayer.channels)
    conf.kernel.relay = Opt.some(false)
    let plan = resolveCliConf(conf).expect("translate")
    check WakuNodeConf(plan.kernelConf).relay == Opt.some(false)
      # explicit wins over Core

  test "the preset's messaging fields reach the messaging layer":
    var conf = cliConf(EntryLayer.messaging)
    conf.kernel.preset = "twn"
    let plan = resolveCliConf(conf).expect("translate")
    check:
      # TWN sets p2pReliability off; the hard default is on. The flat-JSON and
      # library API paths resolve this too, so all doors agree.
      plan.messagingConf.get().reliabilityEnabled == Opt.some(false)

  test "the messaging flags override the preset's messaging fields":
    var conf = cliConf(EntryLayer.messaging)
    conf.kernel.preset = "twn"
    conf.messaging.reliabilityEnabled = Opt.some(true)
    let plan = resolveCliConf(conf).expect("translate")
    check plan.messagingConf.get().reliabilityEnabled == Opt.some(true) # TWN sets it off

  test "kernel entry rejects a messaging flag":
    var conf = cliConf(EntryLayer.kernel)
    conf.messaging.reliabilityEnabled = Opt.some(true)
    check resolveCliConf(conf).isErr()

  test "an anonymity level above None mounts mix":
    var conf = cliConf(EntryLayer.messaging)
    conf.messaging.anonymityLevel = Opt.some(AnonymityLevel.Required)
    let plan = resolveCliConf(conf).expect("translate")
    check:
      plan.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.Required)
      WakuNodeConf(plan.kernelConf).toWakuConf().get().mixConf.isSome()

suite "MessagingClientConf - a network preset that runs mix":
  proc layered(
      preset: string,
      overrides = MessagingClientConf(),
      mode = LogosDeliveryMode.Edge,
      entryLayer = EntryLayer.messaging,
  ): LogosDeliveryConf =
    LogosDeliveryConf.init(
      entryLayer, mode, preset, overrides, ReliableChannelManagerConf()
    ).valueOr:
      raiseAssert error

  test "logos.dev and logos.test run mix, the other presets do not":
    check:
      presetAnonymityLevel("logos.dev") == PresetMixAnonymityLevel
      presetAnonymityLevel("logos.test") == PresetMixAnonymityLevel
      presetAnonymityLevel("twn") == DefaultAnonymityLevel
      presetAnonymityLevel("") == DefaultAnonymityLevel
      PresetMixAnonymityLevel == AnonymityLevel.Preferred

  test "an unset level on logos.dev is Preferred and mounts mix, in both modes":
    for mode in [LogosDeliveryMode.Edge, LogosDeliveryMode.Core]:
      let conf = layered("logos.dev", mode = mode)
      check:
        conf.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.Preferred)
        WakuNodeConf(conf.kernelConf).mix == Opt.some(true)

  test "an unset level on logos.test is Preferred":
    check layered("logos.test").messagingConf.get().anonymityLevel ==
      Opt.some(AnonymityLevel.Preferred)

  test "an explicit level wins over the preset":
    for level in [AnonymityLevel.None, AnonymityLevel.Required]:
      let conf =
        layered("logos.dev", MessagingClientConf(anonymityLevel: Opt.some(level)))
      check conf.messagingConf.get().anonymityLevel == Opt.some(level)
    check WakuNodeConf(
      layered(
        "logos.dev", MessagingClientConf(anonymityLevel: Opt.some(AnonymityLevel.None))
      ).kernelConf
    ).mix
      .isNone()

  test "mix=false on logos.dev is None, not an error":
    let conf = layered("logos.dev", MessagingClientConf(mix: Opt.some(false)))
    check:
      conf.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.None)
      WakuNodeConf(conf.kernelConf).mix == Opt.some(false)

  test "a kernel config with mix=false on logos.dev is None, not an error":
    var kernel = defaultTestWakuNodeConf()
    kernel.preset = "logos.dev"
    kernel.mix = Opt.some(false)
    let conf = LogosDeliveryConf.init(
      KernelConf(kernel), MessagingClientConf(), Opt.none(ReliableChannelManagerConf)
    ).valueOr:
      raiseAssert error
    check conf.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.None)

  test "an unset level on twn stays None":
    let conf = layered("twn")
    check:
      conf.messagingConf.get().anonymityLevel == Opt.some(AnonymityLevel.None)
      WakuNodeConf(conf.kernelConf).mix.isNone()

  test "logos.dev turns RLN validation off, and a layered config turns it on":
    proc validationOff(conf: LogosDeliveryConf): bool =
      let wakuConf = WakuNodeConf(conf.kernelConf).toWakuConf().valueOr:
          raiseAssert error
      wakuConf.rlnDisableValidation

    check validationOff(layered("logos.dev", mode = LogosDeliveryMode.Core))
    check not validationOff(
      layered(
        "logos.dev",
        MessagingClientConf(rlnDisableValidation: Opt.some(false)),
        mode = LogosDeliveryMode.Core,
      )
    )

    var kernel = defaultTestWakuNodeConf()
    kernel.preset = "logos.dev"
    kernel.rlnDisableValidation = Opt.some(false)
    let kernelEntry = LogosDeliveryConf.init(
      KernelConf(kernel), MessagingClientConf(), Opt.none(ReliableChannelManagerConf)
    ).valueOr:
      raiseAssert error
    check not validationOff(kernelEntry)
    check not validationOff(layered("twn", mode = LogosDeliveryMode.Core))

  test "the kernel entry layer reads no level, so logos.dev mounts no mix there":
    let conf = layered(
      "logos.dev", mode = LogosDeliveryMode.Core, entryLayer = EntryLayer.kernel
    )
    check:
      conf.messagingConf.isNone()
      WakuNodeConf(conf.kernelConf).mix == CoreModeMix
