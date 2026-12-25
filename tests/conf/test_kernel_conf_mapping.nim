{.used.}

import std/[net, strutils], results, confutils/defs, testutils/unittests
import libp2p/crypto/crypto
import
  logos_delivery/api/conf/node_lib_conf,
  logos_delivery/conf/kernel_conf,
  tools/confutils/node_cli_conf

const Key = "0000000000000000000000000000000000000000000000000000000000000001"

func samples(_: type bool): seq[bool] =
  @[true, false]

func samples(_: type string): seq[string] =
  @["1"]

func samples[T: SomeInteger | Port](_: type T): seq[T] =
  @[T(1), T(2)]

func samples[T: enum](_: type T): seq[T] =
  @[T.low, T.high]

func samples(_: type IpAddress): seq[IpAddress] =
  @[static parseIpAddress("1.2.3.4")]

func samples(_: type EthRpcUrl): seq[EthRpcUrl] =
  @[EthRpcUrl("http://1.2.3.4")]

proc samples(_: type PrivateKey): seq[PrivateKey] =
  @[parseCmdArg(PrivateKey, Key)]

proc samples(_: type ProtectedShard): seq[ProtectedShard] =
  @[
    parseCmdArg(
      ProtectedShard,
      "1:02" & "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
    )
  ]

proc samples(_: type MixNodePubInfo): seq[MixNodePubInfo] =
  @[
    parseCmdArg(
      MixNodePubInfo,
      "/ip4/1.2.3.4/tcp/1/p2p/16Uiu2HAmPLe7Mzm8TsYUubgCAW1aJoeFScxrLj8ppHFivPo97bUZ:" &
        Key,
    )
  ]

func samples(_: type InputFile): seq[InputFile] =
  ## `config-file` is read while the options load, before the mapping.
  @[]

proc samples[U](_: type Opt[U]): seq[Opt[U]] =
  var res: seq[Opt[U]]
  for value in samples(U):
    res.add(Opt.some(value))
  return res

proc samples[U](_: type seq[U]): seq[seq[U]] =
  return @[samples(U)]

proc allFeaturesOn[T](defaults: T): T =
  ## Most options of a feature have no effect while it is off.
  var opts = defaults
  opts.websocketSecureSupport = true
  opts.websocketSecureKeyPath = "key"
  opts.websocketSecureCertPath = "cert"
  when T is NodeCliConf:
    opts.rest = true
    opts.metricsServer = true
  opts.storeSync = true
  opts.rlnRelay = Opt.some(true)
  return opts

proc optionsWithEffect[T](start: T): seq[string] =
  ## The options that change the config of `start`, or that it rejects.
  let base = LogosDeliveryConf.init(start).expect("a base config")
  var opts = start
  var res: seq[string]
  for name, field in fieldPairs(opts):
    let original = field
    for value in samples(typeof(field)):
      field = value
      let conf = LogosDeliveryConf.init(opts)
      if conf.isErr() or conf.get().repr != base.repr:
        res.add(name)
        break
    field = original
  return res

proc unmappedOptions[T](defaults: T): seq[string] =
  let mapped = optionsWithEffect(allFeaturesOn(defaults)) & optionsWithEffect(defaults)
  var unmapped: seq[string]
  for name, _ in fieldPairs(defaults):
    # Both are used before the mapping: `mode` picks the library's defaults.
    if name notin mapped and name notin ["configFile", "mode"]:
      unmapped.add(name)
  return unmapped

suite "Front-end options - mapping to LogosDeliveryConf":
  test "every option of the node CLI has an effect":
    let defaults = defaultKernelConf().expect("the defaults")
    check unmappedOptions(defaults) == newSeq[string]()

  test "every option of the library has an effect":
    let defaults = NodeLibConf.init(LogosDeliveryMode.Core)
    check unmappedOptions(defaults) == newSeq[string]()
