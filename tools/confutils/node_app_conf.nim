## CLI configuration of logosdeliverynode.

import
  results,
  chronos,
  confutils,
  confutils/defs,
  confutils/std/net,
  confutils/toml/defs as confTomlDefs,
  toml_serialization/std/net as confTomlNet,
  libp2p/crypto/crypto

import
  logos_delivery/api/conf/flat_kernel_conf,
  logos_delivery/waku/common/logging,
  logos_delivery/waku/waku_mix

import ./envvar as confEnvvarDefs, ./envvar_net as confEnvvarNet

export confTomlDefs, confTomlNet, confEnvvarDefs, confEnvvarNet, flat_kernel_conf

# Git version in git describe format (defined at compile time)
const git_version* {.strdefine.} = "n/a"

const NodeEnvvarPrefix* = "logos_delivery_node"
  ## `--tcp-port` reads `LOGOS_DELIVERY_NODE_TCP_PORT`.

## Load

proc readValue*(
    r: var TomlReader, value: var crypto.PrivateKey
) {.raises: [SerializationError].} =
  try:
    value = parseCmdArg(crypto.PrivateKey, r.readValue(string))
  except CatchableError:
    raise newException(SerializationError, getCurrentExceptionMsg())

proc readValue*(
    r: var EnvvarReader, value: var crypto.PrivateKey
) {.raises: [SerializationError].} =
  try:
    value = parseCmdArg(crypto.PrivateKey, r.readValue(string))
  except CatchableError:
    raise newException(SerializationError, getCurrentExceptionMsg())

proc readValue*(
    r: var TomlReader, value: var MixNodePubInfo
) {.raises: [SerializationError].} =
  try:
    value = parseCmdArg(MixNodePubInfo, r.readValue(string))
  except CatchableError:
    raise newException(SerializationError, getCurrentExceptionMsg())

proc readValue*(
    r: var EnvvarReader, value: var MixNodePubInfo
) {.raises: [SerializationError].} =
  try:
    value = parseCmdArg(MixNodePubInfo, r.readValue(string))
  except CatchableError:
    raise newException(SerializationError, getCurrentExceptionMsg())

proc readValue*(
    r: var TomlReader, value: var ProtectedShard
) {.raises: [SerializationError].} =
  try:
    value = parseCmdArg(ProtectedShard, r.readValue(string))
  except CatchableError:
    raise newException(SerializationError, getCurrentExceptionMsg())

proc readValue*(
    r: var EnvvarReader, value: var ProtectedShard
) {.raises: [SerializationError].} =
  try:
    value = parseCmdArg(ProtectedShard, r.readValue(string))
  except CatchableError:
    raise newException(SerializationError, getCurrentExceptionMsg())

proc readValue*(
    r: var TomlReader, value: var EthRpcUrl
) {.raises: [SerializationError].} =
  try:
    value = parseCmdArg(EthRpcUrl, r.readValue(string))
  except CatchableError:
    raise newException(SerializationError, getCurrentExceptionMsg())

proc readValue*(
    r: var EnvvarReader, value: var EthRpcUrl
) {.raises: [SerializationError].} =
  try:
    value = parseCmdArg(EthRpcUrl, r.readValue(string))
  except CatchableError:
    raise newException(SerializationError, getCurrentExceptionMsg())

proc load*(T: type FlatKernelConf, version = ""): Result[T, string] =
  try:
    var conf = FlatKernelConf.load(
      version = version,
      secondarySources = proc(
          conf: FlatKernelConf, sources: auto
      ) {.gcsafe, raises: [ConfigurationError].} =
        sources.addConfigFile(Envvar, InputFile(NodeEnvvarPrefix))

        if conf.configFile.isSome():
          sources.addConfigFile(Toml, conf.configFile.get())
      ,
    )
    applyModeFlags(conf, DefaultKernelModeFlags)

    ok(conf)
  except CatchableError:
    err(getCurrentExceptionMsg())

type NodeAppConf* = object
  ## NodeAppConf is the kernel configuration with one additional
  ## field and the Messaging API flags.
  ##
  ## `messagingApi` mounts the messaging client above the kernel; it is never
  ## guessed from given CLI parameters.
  ##
  ## The node has no mode: each protocol has its own flag, and the defaults add
  ## up to a Core node. An Edge node sets the protocol flags off.
  ##
  ## The Messaging API flags need `messagingApi`.
  messagingApi* {.
    desc:
      "Run the Messaging API (messaging client) above the kernel. Off runs the transport kernel only.",
    defaultValue: false,
    name: "messaging-api"
  .}: bool

  ## Messaging API. These need `messagingApi`, and are Opt-typed so that a set
  ## flag overrides the default.
  reliabilityEnabled* {.
    desc: "Confirm each send against a Store node: true|false. Default is false.",
    defaultValue: Opt.none(bool),
    name: "reliability"
  .}: Opt[bool]

  anonymityLevel* {.
    desc:
      "Sender anonymity level: None, Preferred or Required. A level above None needs mix (--mix, or a preset that runs it). Default is None.",
    defaultValue: Opt.none(AnonymityLevel),
    name: "anonymity-level"
  .}: Opt[AnonymityLevel]

  kernel* {.flatten.}: FlatKernelConf

func hasMessagingFlags*(self: NodeAppConf): bool =
  ## True when a Messaging API flag is set.
  return self.reliabilityEnabled.isSome() or self.anonymityLevel.isSome()

proc load*(T: type NodeAppConf, version = ""): ConfResult[T] =
  try:
    let conf = NodeAppConf.load(
      version = version,
      secondarySources = proc(
          conf: NodeAppConf, sources: auto
      ) {.gcsafe, raises: [ConfigurationError].} =
        sources.addConfigFile(Envvar, InputFile(NodeEnvvarPrefix))

        if conf.kernel.configFile.isSome():
          sources.addConfigFile(Toml, conf.kernel.configFile.get())
      ,
    )

    ok(conf)
  except CatchableError:
    err(getCurrentExceptionMsg())

proc defaultNodeAppConf*(): ConfResult[NodeAppConf] =
  try:
    let conf = NodeAppConf.load(version = "", cmdLine = @[])
    return ok(conf)
  except CatchableError:
    return err("exception in defaultNodeAppConf: " & getCurrentExceptionMsg())
