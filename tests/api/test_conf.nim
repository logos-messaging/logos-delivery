{.used.}

import std/[net, strutils, tables], results, chronos, stint, testutils/unittests
import libp2p/multiaddress
import brokers/broker_context
import logos_delivery
import logos_delivery/api/conf/logos_delivery_conf_json
import logos_delivery/waku/factory/networks_config
import logos_delivery/waku/rln/rln_evm/rln_evm
import logos_delivery/waku/waku_mix
import logos_delivery/waku/common/rate_limit/setting
import tools/confutils/cli_args
import logos_delivery/waku/common/logging
import ../testlib/wakunodeconf
import tools/confutils/kernel_conf_from_cli
import ../testlib/resolved_conf

const TestMixRlnRegistryId = "logos:local:mix"
const TestMixRlnIdentifierHex = repeat("ab", 32)
const TestMixRlnMetadataTopic = "/mix/1/metadata/proto"
const TestMixKey = repeat("11", 32)
const TestMixNode =
  "/ip4/203.0.113.9/tcp/30303/p2p/16Uiu2HAmTUbnxLGT9JvV6mu9oPyDjqHK4Phs1VDJNUgESgNSkuby:c288a425a6209c74ec07e2e8b6816e9b6995d1cd59b1ab482317c3dfb3ba200f"

proc apiBase(preset = ""): NodeCliConf =
  ## The base of a node configured through the library, on `preset`.
  var cli = defaultApiNodeCliConf().valueOr:
    raiseAssert error
  cli.preset = preset
  return cli

proc apiConf(mode: LogosDeliveryMode, base = apiBase()): NodeCliConf =
  ## `base` with `mode` expanded, as the structured entry does.
  var cli = base
  applyMode(cli, mode)
  applyModeFlags(cli, DefaultKernelModeFlags)
  return cli

suite "Node config mapping - mode expansion":
  test "Core mode enables relay + service protocols":
    let kc = apiConf(LogosDeliveryMode.Core)
    check:
      kc.relay == Opt.some(true)
      kc.filter == Opt.some(true)
      kc.lightpush == Opt.some(true)
      kc.discv5Discovery == Opt.some(true)
      kc.peerExchange == Opt.some(true)
      kc.rendezvous.isNone() # unset: on only with relay and without service discovery

  test "Edge mode is client-only (no relay/filter/lightpush/store)":
    let kc = apiConf(LogosDeliveryMode.Edge)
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

suite "Node config mapping - no mode decides mix":
  test "no mode sets mix":
    for mode in LogosDeliveryMode:
      check apiConf(mode).mix.isNone()

  test "an Edge node with the Messaging API mounts no mix by default":
    let conf = LogosDeliveryConf.init(apiBase(), LogosDeliveryMode.Edge).valueOr:
      raiseAssert error
    check:
      conf.messagingConf.get().anonymityLevel == AnonymityLevel.None
      not conf.kernelConf.protocolsConf.mix.enabled

suite "Node config mapping - mix override":
  test "mix=false turns a Core node's mix off":
    var cli = apiBase()
    cli.mix = Opt.some(false)
    let conf = LogosDeliveryConf.init(cli, LogosDeliveryMode.Core).valueOr:
      raiseAssert error
    check:
      not conf.kernelConf.protocolsConf.mix.enabled
      conf.messagingConf.get().anonymityLevel == AnonymityLevel.None

  test "mix=false is accepted as a messaging override key":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Core", "messagingOverrides": {"mix": false}}"""
    ).valueOr:
      raiseAssert error
    check not lc.kernelConf.protocolsConf.mix.enabled

suite "messagingOverrides - field names + transport policy":
  test "the old messaging field names reach their kernel fields":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"clusterId": 3, "numShardsInCluster": 4,
          "maxMessageSize": "150KiB", "p2pTcpPort": 1234, "listenIpv4": "127.0.0.1",
          "ethRpcEndpoints": ["http://localhost:8545"],
          "rlnContractAddress": "0x0000000000000000000000000000000000000001",
          "rlnChainId": 1, "rlnUserMessageLimit": 5}}"""
    ).valueOr:
      raiseAssert error
    let kc = lc.kernelConf
    check:
      kc.networkConf.clusterId == 3'u16
      kc.networkConf.sharding.numShards == 4
      kc.networkConf.maxMessageSizeBytes == 150'u64 * 1024'u64
      kc.nodeConf.transport.tcpPort == Port(1234)
      kc.nodeConf.transport.address == parseIpAddress("127.0.0.1")
      kc.nodeConf.rln.ethClientUrls == @["http://localhost:8545"]
      kc.networkConf.rln.ethContractAddress ==
        "0x0000000000000000000000000000000000000001"
      kc.networkConf.rln.chainId == 1.u256
      kc.nodeConf.rln.userMessageLimit == Opt.some(5'u64)
      kc.networkConf.rln.enabled == Opt.some(true) # a contract turns RLN relay on

  test "an old field name and its new name together are rejected":
    let res = parseLogosDeliveryConf(
      """{"messagingOverrides": {"p2pTcpPort": 1234, "tcp-port": 1235}}"""
    )
    check:
      res.isErr()
      res.error.contains("set twice")

  test "messaging transport defaults: ephemeral ports, websocket off, quic on":
    let kc = apiConf(LogosDeliveryMode.Core)
    check:
      kc.tcpPort == Port(0)
      kc.discv5UdpPort == Port(0)
      kc.websocketSupport == false
      kc.quicSupport == true

  test "nat and storage defaults are the CLI defaults":
    let kc = apiConf(LogosDeliveryMode.Core)
    let cli = defaultKernelConf().valueOr:
      raiseAssert error
    check:
      kc.nat == cli.nat
      kc.localStoragePath == cli.localStoragePath

  test "explicit transport overrides win":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"tcp-port": 1234, "websocket-support": true,
          "quic-support": false, "nat": "none"}}"""
    ).valueOr:
      raiseAssert error
    let transport = lc.kernelConf.nodeConf.transport
    check:
      transport.tcpPort == Port(1234)
      transport.websocket.isSome()
      transport.quic == false
      transport.nat.kind == NatNone

suite "Node config mapping - preset resolution":
  test "a preset leaves the messaging defaults alone":
    for preset in ["", "logos.dev"]:
      let conf = LogosDeliveryConf.init(apiBase(preset), LogosDeliveryMode.Edge).valueOr:
        raiseAssert error
      check conf.messagingConf == Opt.some(MessagingConf())

  test "an override of a kernel field wins over the preset":
    var cli = apiBase("logos.dev")
    cli.numShardsInNetwork = 1
    var wakuConf = apiConf(LogosDeliveryMode.Core, cli).resolveAll().valueOr:
        raiseAssert error
    check:
      wakuConf.networkConf.sharding.kind == AutoSharding
      wakuConf.networkConf.sharding.numShards == 1

proc warningsOf(cli: NodeCliConf): seq[string] =
  let defaults = defaultKernelConf(ModeProtocolFlags()).get()
  let kernelConf = KernelConf.init(cli).valueOr:
    raiseAssert error
  return ignoredFlagWarnings(cli, defaults, kernelConf)

suite "parseLogosDeliveryConf - JSON parsing":
  test "empty object resolves to a full Core node conf":
    let lc = parseLogosDeliveryConf("{}").valueOr:
      raiseAssert error
    check:
      lc.messagingConf.isSome() # full node: messaging mounted
      lc.kernelConf.protocolsConf.relay == true # Core enables relay
      lc.kernelConf.networkConf.clusterId == 0 # no cluster set

  test "mode + preset fold into the kernel conf":
    let lc = parseLogosDeliveryConf("""{"mode": "Edge", "preset": "logostest"}""").valueOr:
      raiseAssert error
    let kc = lc.kernelConf
    check:
      kc.networkConf.clusterId == NetworkPresetConf.LogosTestConf().clusterId
      kc.protocolsConf.relay == false # Edge disables relay

  test "messaging overrides split: kernel fields to the kernel, reliability to the record":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Core", "messagingOverrides": {"clusterId": 7, "reliabilityEnabled": true}}"""
    ).valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check:
      lc.kernelConf.networkConf.clusterId == 7'u16 # kernel field
      lc.messagingConf.get().reliability == true # messaging-only

  test "localStoragePath override maps to the kernel":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Core", "messagingOverrides": {"localStoragePath": "/tmp/inst-1/data"}}"""
    ).valueOr:
      raiseAssert error
    check lc.kernelConf.nodeConf.storagePath == "/tmp/inst-1/data"

  test "nat override maps to the kernel":
    ## The structured shape is what the FFI and the JSON config use; without
    ## this the only way to reach `nat` was the legacy flat blob.
    let lc = parseLogosDeliveryConf(
      """{"mode": "Core", "messagingOverrides": {"nat": "none"}}"""
    ).valueOr:
      raiseAssert error
    check lc.kernelConf.nodeConf.transport.nat.kind == NatNone

  test "a kernel field of the messaging overrides reaches the kernel":
    let lc = parseLogosDeliveryConf("""{"messagingOverrides": {"clusterId": 7}}""").valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check:
      lc.kernelConf.networkConf.clusterId == 7'u16
      lc.messagingConf.get().reliability == DefaultReliability # not set: the default

  test "a preset sets no reliability":
    let lc = parseLogosDeliveryConf("""{"preset": "logos.dev"}""").valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check lc.messagingConf.get().reliability == false

  test "a clusterId override of 2 keeps the logos.test preset":
    let lc = parseLogosDeliveryConf(
      """{"preset": "logos.test", "messagingOverrides": {"clusterId": 2}}"""
    ).valueOr:
      raiseAssert error
    var wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    check:
      wakuConf.networkConf.clusterId == 2
      wakuConf.staticNodes().get() == NetworkPresetConf.LogosTestConf().entryNodes

  test "an anonymity override reaches the messaging record and mounts no mix":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"anonymityLevel": "Required"}}"""
    ).valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check:
      lc.messagingConf.get().anonymityLevel == AnonymityLevel.Required
      not lc.kernelConf.protocolsConf.mix.enabled

  test "a messaging override sets the external addresses":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"ext-multiaddr": ["/dns4/node.example.org/tcp/30303"], "dns4-domain-name": "node.example.org"}}"""
    ).valueOr:
      raiseAssert error
    var wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    check:
      wakuConf.nodeConf.transport.endpointConf().get().extMultiAddrs ==
        @[MultiAddress.init("/dns4/node.example.org/tcp/30303").get()]
      wakuConf.nodeConf.transport.endpointConf().get().dns4DomainName ==
        Opt.some("node.example.org")

  test "a messaging override sets the RLN credentials":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rln-relay-eth-contract-address": "0x0000000000000000000000000000000000000001", "rln-relay-chain-id": 1, "rln-relay-eth-client-address": ["http://localhost:8545"], "rln-relay-cred-path": "/keystore.json", "rln-relay-cred-password": "secret", "rln-relay-membership-index": 7}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    require wakuConf.rlnEvmConf().get().isSome()
    let rlnConf = wakuConf.rlnEvmConf().get().get()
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
    let wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    check wakuConf.nodeConf.rateLimit().get()[LIGHTPUSH] == (100, 1.seconds)

  test "a messaging override sets the mix key and the mix nodes":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"mix": true, "mixkey": "$1", "mixnode": ["$2"]}}""" %
        [TestMixKey, TestMixNode]
    ).valueOr:
      raiseAssert error
    let kernel = lc.kernelConf
    var wakuConf = kernel.resolveAll().valueOr:
      raiseAssert error
    require wakuConf.protocolsConf.mix.enabled
    check:
      kernel.protocolsConf.mix.mixKey == Opt.some(TestMixKey)
      wakuConf.mixNodes() == @[parseMixNode(TestMixNode).get()]

  test "a messaging override sets the mix RLN options":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"mix": true, "mix-rln-registry-id": "$1", "mix-rln-identifier-hex": "$2", "mix-rln-metadata-topic": "$3"}}""" %
        [TestMixRlnRegistryId, TestMixRlnIdentifierHex, TestMixRlnMetadataTopic]
    ).valueOr:
      raiseAssert error
    let wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    require wakuConf.protocolsConf.mix.enabled
    let mixRlnConfig = wakuConf.mixRlnConf().get()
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
    let wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    require wakuConf.protocolsConf.mix.enabled
    check wakuConf.protocolsConf.mix.allowAllAddresses

  test "a messaging override sets the mix option to allow all addresses":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"mix": true, "mix-allow-all-addresses": true}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    require wakuConf.protocolsConf.mix.enabled
    check wakuConf.protocolsConf.mix.allowAllAddresses

  test "a messaging override sets mix key rotation":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"mix": true, "mix-key-rotation": true}}"""
    ).valueOr:
      raiseAssert error
    let wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    require wakuConf.protocolsConf.mix.enabled
    check wakuConf.networkConf.mix.keyRotation

  test "a messaging override rln-relay=false is recorded for the node":
    let lc = parseLogosDeliveryConf("""{"messagingOverrides": {"rln-relay": false}}""").valueOr:
      raiseAssert error
    var wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    check:
      wakuConf.rlnEnabled() == Opt.some(false)
      wakuConf.rlnEvmConf().get().isNone()

  test "rln-relay=true with no on-chain source leaves the backend to the host":
    let lc = parseLogosDeliveryConf("""{"messagingOverrides": {"rln-relay": true}}""").valueOr:
      raiseAssert error
    var wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    check:
      wakuConf.rlnEnabled() == Opt.some(true)
      wakuConf.rlnEvmConf().get().isNone()

  test "a mix conf does not allow all addresses by default":
    let lc = parseLogosDeliveryConf("""{"mix": true}""").valueOr:
      raiseAssert error
    let wakuConf = lc.kernelConf.resolveAll().valueOr:
      raiseAssert error
    require wakuConf.protocolsConf.mix.enabled
    check not wakuConf.protocolsConf.mix.allowAllAddresses

  test "a flat blob's anonymity level is lifted to the messaging record":
    let lc = parseLogosDeliveryConf("""{"anonymityLevel": "Preferred"}""").valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check:
      lc.messagingConf.get().anonymityLevel == AnonymityLevel.Preferred
      not lc.kernelConf.protocolsConf.mix.enabled

  test "rate-limit overrides are settable by field name":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rateLimitEnabled": true,
           "rateLimitEpochPeriodSec": 30, "rateLimitMessagesPerEpoch": 5,
           "rateLimitApproachedThresholdPercent": 60}}"""
    ).valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    check lc.messagingConf.get().rateLimit ==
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
    check lc.messagingConf.get().rateLimit ==
      RateLimitConfig(
        enabled: true,
        epochPeriodSec: 30,
        messagesPerEpoch: 5,
        approachedThresholdPercent: 60,
      )

  test "a partial rate-limit override leaves the rest at the defaults":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rate-limit-messages-per-epoch": 5}}"""
    ).valueOr:
      raiseAssert error
    require lc.messagingConf.isSome()
    let rl = lc.messagingConf.get().rateLimit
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
    # NB: a *known* NodeCliConf field at top level (e.g. logLevel) is now accepted
    # as a flat blob; only a field that is not a NodeCliConf field is rejected.
    check parseLogosDeliveryConf("""{"totallyBogusField": "x", "mode": "Core"}""").isErr()

  test "override keys accept CLI switch names":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"cluster-id": 7, "reliability": true, "tcp-port": 1234}}"""
    ).valueOr:
      raiseAssert error
    let kc = lc.kernelConf
    require lc.messagingConf.isSome()
    check:
      kc.networkConf.clusterId == 7'u16
      lc.messagingConf.get().reliability == true # messaging-only
      kc.nodeConf.transport.tcpPort == Port(1234)

  test "the anonymity-level switch name is accepted as an override key":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"anonymity-level": "Required"}}"""
    ).valueOr:
      raiseAssert error
    check lc.messagingConf.get(MessagingConf()).anonymityLevel == AnonymityLevel.Required

  test "the anonymity-level switch name in a flat blob is lifted to the messaging record":
    let lc = parseLogosDeliveryConf("""{"anonymity-level": "Preferred"}""").valueOr:
      raiseAssert error
    check lc.messagingConf.get(MessagingConf()).anonymityLevel ==
      AnonymityLevel.Preferred

  test "a JSON value that does not parse is omitted from the error":
    const ShortKey = "0d714a1fada214dead6dc9c7274581ec20ff292451866e7d6d677dc818e8ccd"
    let keyErr = parseLogosDeliveryConf(
        "{\"messagingOverrides\": {\"nodekey\": \"" & ShortKey & "\"}}"
      )
      .errorOr("accepted")
    let urlErr = parseLogosDeliveryConf(
        """{"messagingOverrides": {"rln-relay-eth-client-address": ["wss://host.example/v3/SECRET"]}}"""
      )
      .errorOr("accepted")
    check:
      "nodekey" in keyErr
      ShortKey notin keyErr
      "rln-relay-eth-client-address" in urlErr
      "SECRET" notin urlErr

  test "anonymityLevel set via both its name and its switch name is rejected":
    check "was set twice" in
      parseLogosDeliveryConf(
        """{"messagingOverrides": {"anonymityLevel": "Required", "anonymity-level": "Required"}}"""
      )
      .errorOr("accepted")

  test "unknown keys inside an overrides body are rejected":
    check parseLogosDeliveryConf("""{"messagingOverrides": {"bogusKey": 1}}""").isErr()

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
    let kc = lc.kernelConf
    check:
      kc.nodeConf.log.level == logging.LogLevel.DEBUG
      kc.nodeConf.log.format == logging.LogFormat.JSON
      kc.nodeConf.log.output == logging.StderrLogOutput
      kc.nodeConf.nodeKey.isSome()

  test "a null value leaves the field unset":
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"store": null, "clusterId": 7}}"""
    ).valueOr:
      raiseAssert error
    let kc = lc.kernelConf
    check:
      kc.networkConf.clusterId == 7'u16
      not kc.protocolsConf.store.enabled # null left store unset; Core does not enable it

  test "an invalid Ethereum RPC URL is rejected at parse time":
    check parseLogosDeliveryConf(
      """{"messagingOverrides": {"rln-relay-eth-client-address": ["ws://node:8546"]}}"""
    )
      .isErr()
    let lc = parseLogosDeliveryConf(
      """{"messagingOverrides": {"rln-relay-eth-client-address": ["http://localhost:8540/"]}}"""
    ).valueOr:
      raiseAssert error
    check lc.kernelConf.nodeConf.rln.ethClientUrls.len == 1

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
    let kc = lc.kernelConf
    check:
      kc.protocolsConf.store.enabled
      kc.nodeConf.archive.messageDbUrl == "sqlite://test.db"
      kc.nodeConf.archive.messageRetentionPolicy == "time:3600"
      kc.nodeConf.archive.maxNumDbConnections == 7

  test "a kernelConf parses as a kernel-only config":
    let lc = parseLogosDeliveryConf(
      """{"kernelConf": {"relay": false, "maxMessageSize": "150KiB"}}"""
    ).valueOr:
      raiseAssert error
    check:
      lc.messagingConf.isNone() # kernel-only: no upper layers
    let kc = lc.kernelConf
    check:
      not kc.protocolsConf.relay
      kc.networkConf.maxMessageSizeBytes == 150'u64 * 1024

  test "a kernelConf rejects anything besides it":
    check parseLogosDeliveryConf(
      """{"kernelConf": {}, "messagingOverrides": {"clusterId": 1}}"""
    )
      .isErr()
    # a preset for a kernel node goes inside kernelConf (NodeCliConf.preset); the
    # kernel-only config treats kernelConf as a finished object and overlays nothing
    check parseLogosDeliveryConf("""{"kernelConf": {}, "preset": "twn"}""").isErr()

  test "a Messaging API option in kernelConf is an unknown key":
    check "Unrecognized kernelConf option" in
      parseLogosDeliveryConf("""{"kernelConf": {"reliability": true}}""").errorOr(
        "accepted"
      )

  test "a kernelConf takes no mode":
    check parseLogosDeliveryConf("""{"mode": "core", "kernelConf": {}}""").isErr()

  test "an empty config warns about the websocket port":
    # TODO: logos-delivery#4553
    # The kernel config that `parseLogosDeliveryConf("{}")` resolves.
    let cli = apiConf(LogosDeliveryMode.Core)
    check warningsOf(cli) ==
      @["--websocket-port is ignored: --websocket-support is not enabled"]

suite "LogosDelivery.new - construction (the app-dev entry)":
  asyncTest "builds the full messaging stack from mode + overrides":
    var apiNode = apiBase()
    apiNode.clusterId = Opt.some(3'u16)
    apiNode.numShardsInNetwork = 1
    apiNode.listenAddress = parseIpAddress("0.0.0.0")
    var messaging = MessagingConf()
    messaging.reliability = true
    var node: LogosDelivery
    lockNewGlobalBrokerContext:
      node = (
        await LogosDelivery.new(apiNode, LogosDeliveryMode.Core, Opt.some(messaging))
      ).valueOr:
        raiseAssert error
    check:
      not node.waku.isNil()
      not node.messagingClient.isNil()
    (await node.stop()).expect("stop")

  asyncTest "builds from a network preset":
    var apiNode = apiBase("logostest")
    apiNode.listenAddress = parseIpAddress("0.0.0.0")
    var node: LogosDelivery
    lockNewGlobalBrokerContext:
      node = (await LogosDelivery.new(apiNode, LogosDeliveryMode.Core)).valueOr:
        raiseAssert error
    check not node.waku.isNil()
    (await node.stop()).expect("stop")

suite "messagingOverrides - store override":
  test "store opt-in overrides the mode default; protocol flags follow the mode":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Edge", "messagingOverrides": {"store": true}}"""
    ).valueOr:
      raiseAssert error
    check:
      lc.kernelConf.protocolsConf.store.enabled
        # Edge defaults store off; the explicit opt-in wins
      not lc.kernelConf.protocolsConf.relay # the mode sets relay

  test "configured-store-nodes-only reaches the kernel":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Edge", "messagingOverrides": {"configuredStoreNodesOnly": true}}"""
    ).valueOr:
      raiseAssert error
    check lc.kernelConf.protocolsConf.store.configuredStoreNodesOnly

proc messagingNode(
    cli: NodeCliConf, level = Opt.none(AnonymityLevel)
): ConfResult[LogosDeliveryConf] =
  ## A Messaging API node from `cli` as-is, with the anonymity level `level`
  ## when it is set.
  var messaging = MessagingConf()
  if level.isSome():
    messaging.anonymityLevel = level.get()
  return LogosDeliveryConf.init(cli, messaging)

proc kernelWithAnonymity(level: Opt[AnonymityLevel]): KernelConf =
  ## The kernel config of a Messaging API node with this anonymity level.
  let conf = messagingNode(defaultTestWakuNodeConf(), level).valueOr:
    raiseAssert error
  return conf.kernelConf

proc requiredAnonymity(cli: NodeCliConf): ConfResult[LogosDeliveryConf] =
  ## A `Required` node that mounts the mix it needs.
  var withMix = cli
  withMix.mix = Opt.some(true)
  return messagingNode(withMix, Opt.some(AnonymityLevel.Required))

suite "LogosDeliveryConf - anonymity level":
  test "no anonymity level changes the kernel's mix":
    for level in AnonymityLevel:
      check not kernelWithAnonymity(Opt.some(level)).protocolsConf.mix.enabled

  test "an unset anonymity level defaults to None and mounts no mix":
    let conf = messagingNode(defaultTestWakuNodeConf()).valueOr:
      raiseAssert error
    check:
      DefaultAnonymityLevel == AnonymityLevel.None
      conf.messagingConf.get().anonymityLevel == AnonymityLevel.None
      not conf.kernelConf.protocolsConf.mix.enabled

  test "an unset anonymity level with mix=false is None, not an error":
    var kernel = defaultTestWakuNodeConf()
    kernel.mix = Opt.some(false)
    let conf = messagingNode(kernel).valueOr:
      raiseAssert error
    check:
      conf.messagingConf.get().anonymityLevel == AnonymityLevel.None
      not conf.kernelConf.protocolsConf.mix.enabled

  test "the mix option to allow all addresses reaches the kernel":
    var cli = defaultTestWakuNodeConf()
    cli.mixAllowAllAddresses = true
    let conf = requiredAnonymity(cli).valueOr:
      raiseAssert error
    check:
      conf.kernelConf.protocolsConf.mix.enabled
      conf.kernelConf.protocolsConf.mix.allowAllAddresses

  test "the mix key rotation option reaches the kernel":
    var cli = defaultTestWakuNodeConf()
    cli.mixKeyRotation = Opt.some(true)
    let conf = requiredAnonymity(cli).valueOr:
      raiseAssert error
    check:
      conf.kernelConf.protocolsConf.mix.enabled
      conf.kernelConf.networkConf.mix.keyRotation

  test "the mix protocol config is built, not just the ENR capability bit":
    var cli = defaultTestWakuNodeConf()
    cli.mix = Opt.some(true)
    let conf = messagingNode(cli).valueOr:
      raiseAssert error
    let wakuConf = conf.kernelConf.resolveAll().valueOr:
      raiseAssert error
    check wakuConf.protocolsConf.mix.enabled

  test "the mix key and the mix nodes reach the kernel":
    let mixNode = parseMixNode(TestMixNode).valueOr:
      raiseAssert error
    var cli = defaultTestWakuNodeConf()
    cli.mixkey = Opt.some(TestMixKey)
    cli.mixnodes = @[mixNode]
    let conf = requiredAnonymity(cli).valueOr:
      raiseAssert error
    let kernel = conf.kernelConf
    check:
      kernel.protocolsConf.mix.enabled
      kernel.protocolsConf.mix.mixKey == Opt.some(TestMixKey)
      kernel.networkConf.mix.nodes == @[mixNode]

  test "the mix RLN options reach the kernel":
    var cli = defaultTestWakuNodeConf()
    cli.mixRlnRegistryId = TestMixRlnRegistryId
    cli.mixRlnIdentifierHex = TestMixRlnIdentifierHex
    cli.mixRlnMetadataTopic = TestMixRlnMetadataTopic
    let conf = requiredAnonymity(cli).valueOr:
      raiseAssert error
    let kernel = conf.kernelConf
    check:
      kernel.protocolsConf.mix.enabled
      kernel.protocolsConf.mix.rlnRegistryId == TestMixRlnRegistryId
      kernel.networkConf.mix.rlnIdentifierHex == TestMixRlnIdentifierHex
      kernel.networkConf.mix.rlnMetadataTopic == TestMixRlnMetadataTopic

suite "LogosDelivery.new - raw kernel construction":
  asyncTest "a kernel-only node mounts the kernel only; start/stop tolerate the nil layer":
    let kernel = defaultTestWakuNodeConf()
    var node: LogosDelivery
    lockNewGlobalBrokerContext:
      node = (
        await LogosDelivery.new(LogosDeliveryConf.init(kernel).expect("kernel conf"))
      ).valueOr:
        raiseAssert error
    check:
      not node.waku.isNil()
      node.messagingClient.isNil() # no messaging client on a fleet node
    # start()/stop() must skip the nil messaging layer, not deref it
    (await node.start()).expect("start")
    (await node.stop()).expect("stop")

# [Legacy flat JSON config] These suites cover the legacy flat shape; delete them
# together with parseFlatConf when flat-shape support is dropped.
suite "parseLogosDeliveryConf - flat NodeCliConf shape (interop compatibility)":
  test "a flat blob of kernel fields is detected and parsed as a full stack":
    let lc = parseLogosDeliveryConf(
      """{"relay": true, "clusterId": 7, "store": true, "filter": false}"""
    ).valueOr:
      raiseAssert error
    check:
      lc.kernelConf.protocolsConf.relay == true
      lc.kernelConf.networkConf.clusterId == 7'u16
      lc.messagingConf.isSome() # full stack

  test "a flat blob carries the messaging REST cache capacity by switch or field name":
    let bySwitch = parseLogosDeliveryConf(
      """{"rest": true, "rest-messaging-cache-capacity": 7}"""
    ).valueOr:
      raiseAssert error
    check bySwitch.kernelConf.nodeConf.rest.get().messagingCacheCapacity == 7'u32
    let byField = parseLogosDeliveryConf(
      """{"rest": true, "restMessagingCacheCapacity": 9}"""
    ).valueOr:
      raiseAssert error
    check byField.kernelConf.nodeConf.rest.get().messagingCacheCapacity == 9'u32

  test "flat blob carrying mode: mode expands to flags, explicit flags override":
    let lc = parseLogosDeliveryConf(
      """{"mode": "Edge", "relay": true, "clusterId": 7}"""
    ).valueOr:
      raiseAssert error
    check:
      lc.kernelConf.protocolsConf.relay == true
        # explicit flat field overrides the Edge default
      not lc.kernelConf.protocolsConf.filter.enabled # Edge default, not set explicitly
      lc.kernelConf.networkConf.clusterId == 7'u16

  test "flat blob's reliabilityEnabled routes to the messaging conf, not the kernel":
    let lc = parseLogosDeliveryConf("""{"relay": true, "reliabilityEnabled": true}""").valueOr:
      raiseAssert error
    check:
      lc.messagingConf.get().reliability == true

  test "an unknown key in a flat blob is rejected":
    check parseLogosDeliveryConf("""{"relay": true, "bogusKey": 1}""").isErr()

  test "a flat blob's preset sets no reliability":
    let lc = parseLogosDeliveryConf("""{"preset": "logos.dev", "relay": true}""").valueOr:
      raiseAssert error
    check lc.messagingConf.get().reliability == false

  test "port 0 (auto-allocate) is accepted in a flat blob":
    let lc = parseLogosDeliveryConf(
      """{"relay": true, "tcpPort": 0, "discv5UdpPort": 0}"""
    ).valueOr:
      raiseAssert error
    check:
      lc.kernelConf.nodeConf.transport.tcpPort == Port(0)
      lc.kernelConf.nodeConf.discovery.discv5UdpPort == Port(0)

  test "port 0 is accepted in structured messagingOverrides":
    let lc = parseLogosDeliveryConf("""{"messagingOverrides": {"tcp-port": 0}}""").valueOr:
      raiseAssert error
    check lc.kernelConf.nodeConf.transport.tcpPort == Port(0)

  test "mode/preset with no bare field stays structured; a bare field flips it to flat":
    # No bare kernel field -> structured: mode owns relay, no per-flag override.
    let structured = parseLogosDeliveryConf(
      """{"mode": "Edge", "preset": "logostest"}"""
    ).valueOr:
      raiseAssert error
    check structured.kernelConf.protocolsConf.relay == false # Edge, structured
    # Adding a bare kernel field (relay) flips to flat, where the explicit flag wins;
    # relay == true is only reachable via the flat path, so it proves the routing.
    let flat = parseLogosDeliveryConf(
      """{"mode": "Edge", "preset": "logostest", "relay": true}"""
    ).valueOr:
      raiseAssert error
    check:
      flat.kernelConf.protocolsConf.relay == true
      flat.kernelConf.networkConf.clusterId ==
        NetworkPresetConf.LogosTestConf().clusterId

  test "a wrapper key alongside a bare kernel field is rejected, not split":
    # A wrapper key (messagingOverrides) marks the structured shape, so the blob does
    # not flip to flat; the leftover bare field (relay) then has no structured home and
    # is rejected. Guards against the discriminator silently splitting a mixed object.
    check parseLogosDeliveryConf("""{"messagingOverrides": {}, "relay": true}""").isErr()

suite "NodeAppConf - CLI frontend translation (resolveCliConf)":
  proc cliConf(messagingApi: bool): NodeAppConf =
    var conf = defaultNodeAppConf().expect("defaults")
    conf.messagingApi = messagingApi
    return conf

  test "kernel-only: no upper layers; the kernel defaults apply":
    let plan = resolveCliConf(cliConf(messagingApi = false)).expect("translate")
    check:
      plan.messagingConf.isNone()
      plan.kernelConf.protocolsConf.relay == true

  test "--messaging-api: the messaging config is present; the kernel defaults apply":
    let plan = resolveCliConf(cliConf(messagingApi = true)).expect("translate")
    check:
      plan.messagingConf.isSome()
      plan.kernelConf.protocolsConf.relay == true

  test "--messaging-api: an Edge node sets its protocol flags off":
    var conf = cliConf(messagingApi = true)
    conf.kernel.relay = Opt.some(false)
    conf.kernel.filter = Opt.some(false)
    conf.kernel.lightpush = Opt.some(false)
    let plan = resolveCliConf(conf).expect("translate")
    check:
      not plan.kernelConf.protocolsConf.relay
      not plan.kernelConf.protocolsConf.filter.enabled
      not plan.kernelConf.protocolsConf.lightpush.enabled

  test "a preset sets no reliability":
    var conf = cliConf(messagingApi = true)
    conf.kernel.preset = "logos.dev"
    let plan = resolveCliConf(conf).expect("translate")
    check plan.messagingConf.get().reliability == false

  test "the reliability flag reaches the messaging layer":
    var conf = cliConf(messagingApi = true)
    conf.kernel.preset = "logos.dev"
    conf.reliabilityEnabled = Opt.some(true)
    let plan = resolveCliConf(conf).expect("translate")
    check plan.messagingConf.get().reliability == true

  test "kernel-only rejects a messaging flag":
    var conf = cliConf(messagingApi = false)
    conf.reliabilityEnabled = Opt.some(true)
    check resolveCliConf(conf).isErr()

  test "an anonymity level above None mounts no mix":
    var conf = cliConf(messagingApi = true)
    conf.anonymityLevel = Opt.some(AnonymityLevel.Required)
    let plan = resolveCliConf(conf).expect("translate")
    check:
      plan.messagingConf.get().anonymityLevel == AnonymityLevel.Required
      not plan.kernelConf.resolveAll().get().protocolsConf.mix.enabled

  test "--messaging-api on logos.dev mounts mix with level None":
    var conf = cliConf(messagingApi = true)
    conf.kernel.preset = "logos.dev"
    let plan = resolveCliConf(conf).expect("translate")
    check:
      plan.messagingConf.get().anonymityLevel == AnonymityLevel.None
      plan.kernelConf.protocolsConf.mix.enabled

  test "cluster-id 1 selects twn on both paths regardless of preset":
    let twn = NetworkPresetConf.TheWakuNetworkConf()
    for messagingApi in [false, true]:
      var conf = cliConf(messagingApi)
      conf.kernel.clusterId = Opt.some(1'u16)
      conf.kernel.preset = "nosuch"
      let net = resolveCliConf(conf).expect("translate").kernelConf.networkConf
      check:
        net.clusterId == twn.clusterId
        net.sharding.numShards == twn.shardingConf.numShards
        net.rln.ethContractAddress == twn.rlnRelayEthContractAddress
        net.entryNodes == twn.entryNodes

  test "a config-file inside messagingOverrides is rejected":
    let json =
      """{"messagingOverrides": {"config-file": "$1"}}""" % [currentSourcePath()]
    check "takes no 'config-file'" in parseLogosDeliveryConf(json).errorOr("accepted")

  test "rln-relay=false wins over a contract address in messagingOverrides":
    let lc = parseLogosDeliveryConf(
        """{"messagingOverrides": {"rln-relay": false,
          "rlnContractAddress": "0x0000000000000000000000000000000000000001"}}"""
      )
      .expect("conf")
    check lc.kernelConf.networkConf.rln.enabled == Opt.some(false)

  test "KernelConf.init fills unset protocol flags with kernel defaults":
    let kernel = KernelConf.init(apiBase()).expect("kernel conf")
    check:
      kernel.protocolsConf.relay
      kernel.protocolsConf.filter.enabled
      kernel.protocolsConf.lightpush.enabled
      not kernel.protocolsConf.store.enabled
      kernel.networkConf.discovery.discv5

  test "a preset inside messagingOverrides is rejected":
    check parseLogosDeliveryConf(
      """{"preset": "logos.test", "messagingOverrides": {"preset": "twn"}}"""
    )
      .isErr()

  test "a flat blob sets messaging rate limit and backfill options":
    let lc = parseLogosDeliveryConf(
        """{"relay": true, "rate-limit-messages-per-epoch": 5, "backfillEnabled": false}"""
      )
      .expect("flat conf")
    check:
      lc.messagingConf.get().rateLimit.messagesPerEpoch == 5'u64
      not lc.messagingConf.get().backfill

suite "Node config mapping - a network preset that runs mix":
  proc layered(
      cli: NodeCliConf, mode = LogosDeliveryMode.Edge, level = Opt.none(AnonymityLevel)
  ): LogosDeliveryConf =
    var messaging = Opt.none(MessagingConf)
    if level.isSome():
      var withLevel = MessagingConf()
      withLevel.anonymityLevel = level.get()
      messaging = Opt.some(withLevel)
    LogosDeliveryConf.init(cli, mode, messaging).valueOr:
      raiseAssert error

  proc layered(preset: string, mode = LogosDeliveryMode.Edge): LogosDeliveryConf =
    layered(apiBase(preset), mode)

  test "an unset level is None on every preset":
    for preset in ["logos.dev", "logos.test", "twn", ""]:
      check layered(preset).messagingConf.get().anonymityLevel == AnonymityLevel.None

  test "logos.dev and logos.test mount mix, in both modes; twn does not":
    for mode in [LogosDeliveryMode.Edge, LogosDeliveryMode.Core]:
      check:
        layered("logos.dev", mode = mode).kernelConf.protocolsConf.mix.enabled
        layered("logos.test", mode = mode).kernelConf.protocolsConf.mix.enabled
        not layered("twn", mode = mode).kernelConf.protocolsConf.mix.enabled

  test "an explicit level wins over the default":
    for level in [AnonymityLevel.None, AnonymityLevel.Required]:
      let conf = layered(apiBase("logos.dev"), level = Opt.some(level))
      check:
        conf.messagingConf.get().anonymityLevel == level
        conf.kernelConf.protocolsConf.mix.enabled

  test "mix=false on logos.dev is None, not an error":
    var cli = apiBase("logos.dev")
    cli.mix = Opt.some(false)
    let conf = layered(cli)
    check:
      conf.messagingConf.get().anonymityLevel == AnonymityLevel.None
      not conf.kernelConf.protocolsConf.mix.enabled

  test "a kernel config with mix=false on logos.dev is None, not an error":
    var kernel = defaultTestWakuNodeConf()
    kernel.preset = "logos.dev"
    kernel.mix = Opt.some(false)
    let conf = messagingNode(kernel).valueOr:
      raiseAssert error
    check conf.messagingConf.get().anonymityLevel == AnonymityLevel.None

  test "an unset level on twn stays None":
    let conf = layered("twn")
    check:
      conf.messagingConf.get().anonymityLevel == AnonymityLevel.None
      not conf.kernelConf.protocolsConf.mix.enabled

  test "logos.dev turns RLN validation off, and a layered config turns it on":
    proc validationOff(conf: LogosDeliveryConf): bool =
      let wakuConf = conf.kernelConf.resolveAll().valueOr:
        raiseAssert error
      (not wakuConf.networkConf.rln.validation)

    check validationOff(layered("logos.dev", mode = LogosDeliveryMode.Core))
    var validating = apiBase("logos.dev")
    validating.rlnDisableValidation = Opt.some(false)
    check not validationOff(layered(validating, mode = LogosDeliveryMode.Core))

    var kernel = defaultTestWakuNodeConf()
    kernel.preset = "logos.dev"
    kernel.rlnDisableValidation = Opt.some(false)
    let fromKernelConf = messagingNode(kernel).valueOr:
      raiseAssert error
    check not validationOff(fromKernelConf)
    check not validationOff(layered("twn", mode = LogosDeliveryMode.Core))

  test "a kernel-only node mounts the mix of its preset, unless mix=false":
    for (preset, mix, mounted) in [
      ("logos.dev", Opt.none(bool), true),
      ("logos.test", Opt.none(bool), true),
      ("logos.dev", Opt.some(false), false),
      ("twn", Opt.none(bool), false),
    ]:
      var cli = defaultKernelConf().valueOr:
        raiseAssert error
      cli.preset = preset
      cli.mix = mix
      let conf = LogosDeliveryConf.init(cli).valueOr:
        raiseAssert error
      check:
        conf.messagingConf.isNone()
        conf.kernelConf.protocolsConf.mix.enabled == mounted

  test "a kernel-only JSON mounts the mix of its preset, unless mix=false":
    for (json, mounted) in [
      ("""{"kernelConf": {"preset": "logos.dev"}}""", true),
      ("""{"kernelConf": {"preset": "logos.dev", "mix": false}}""", false),
    ]:
      let conf = parseLogosDeliveryConf(json).valueOr:
        raiseAssert error
      check:
        conf.messagingConf.isNone()
        conf.kernelConf.protocolsConf.mix.enabled == mounted
