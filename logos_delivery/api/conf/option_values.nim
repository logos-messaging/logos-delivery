## How a user writes the value of an option: the parsers and the default values
## that the CLI of the node and the JSON of the library share. The options
## themselves are `NodeCliConf` and `NodeLibConf`.

import
  std/[strutils, strformat],
  results,
  chronicles,
  chronos,
  regex,
  confutils,
  confutils/defs,
  confutils/std/net,
  libp2p/crypto/curve25519,
  libp2p/crypto/crypto,
  libp2p/crypto/secp,
  libp2p/multiaddress,
  nimcrypto/utils,
  secp256k1,
  json

import
  logos_delivery/api/conf/modes,
  logos_delivery/waku/net/nat_strategy,
  logos_delivery/waku/factory/[validator_signed, networks_config, preset_registry],
  logos_delivery/waku/common/[logging],
  logos_delivery/waku/[
    waku_enr,
    node/peer_manager,
    waku_core/topics/pubsub_topic,
    waku_core/message/default_values,
    waku_mix,
  ],
  logos_delivery/conf/[node/node_conf, kernel_conf]

export
  networks_config, ProtectedShard, DefaultClusterId, DefaultMaxWakuMessageSizeStr, modes

logScope:
  topics = "waku cli args"

const
  DefaultRlnRelayEnabled* = false
  DefaultRlnRelayUserMessageLimit* = 1'u64
  DefaultRlnRelayEpochSizeSec* = 1'u64
  DefaultMix* = false
  DefaultKadEnabled* = false
  DefaultPluginKadEnabled* = false

# CLI defaults that differ from the library's
const
  DefaultCLIRelay* = true
  DefaultCLIPeerExchange* = true
  DefaultCLINat* = "any"
  DefaultCliRestMessagingCacheCapacity* = 50'u32
    ## Exported because confutils expands `defaultValue` where `load` is called.

# Each `ModeProtocolFlags` field that the config and the mode do not set gets
# its value from `DefaultKernelModeFlags`. Apply it after the mode, so that the
# mode and the explicit flags have priority.
const DefaultKernelModeFlags* = ModeProtocolFlags(
  relay: Opt.some(DefaultCLIRelay),
  filter: Opt.some(true),
  lightpush: Opt.some(true),
  store: Opt.some(false),
  discv5Discovery: Opt.some(true),
  peerExchange: Opt.some(DefaultCLIPeerExchange),
)

type ConfResult*[T] = Result[T, string]

type EthRpcUrl* = distinct string

## Parsing

# NOTE: Keys are different in nim-libp2p
proc parseCmdArg*(T: type crypto.PrivateKey, p: string): T =
  try:
    let key = SkPrivateKey.init(utils.fromHex(p)).tryGet()
    crypto.PrivateKey(scheme: Secp256k1, skkey: key)
  except CatchableError:
    raise newException(ValueError, "Invalid private key")

proc parseCmdArg*[T](_: type seq[T], s: string): seq[T] {.raises: [ValueError].} =
  var
    inputSeq: JsonNode
    res: seq[T] = @[]

  try:
    inputSeq = s.parseJson()
  except Exception:
    raise newException(ValueError, fmt"Could not parse sequence: {s}")

  for entry in inputSeq:
    let formattedString = ($entry).strip(chars = {'\"'})
    res.add(parseCmdArg(T, formattedString))

  return res

proc completeCmdArg*(T: type crypto.PrivateKey, val: string): seq[string] =
  return @[]

# TODO: Remove when removing protected-topic configuration
proc isNumber(x: string): bool =
  try:
    discard parseInt(x)
    result = true
  except ValueError:
    result = false

proc parseCmdArg*(T: type MixNodePubInfo, p: string): T =
  return parseMixNode(p).valueOr:
    raise newException(ValueError, error)

proc parseCmdArg*(T: type ProtectedShard, p: string): T =
  let elements = p.split(":")
  if elements.len != 2:
    raise newException(
      ValueError, "Invalid format for protected shard expected shard:publickey"
    )
  let publicKey = secp256k1.SkPublicKey.fromHex(elements[1]).valueOr:
    raise newException(ValueError, "Invalid public key")

  if isNumber(elements[0]):
    return ProtectedShard(shard: uint16.parseCmdArg(elements[0]), key: publicKey)

  # TODO: Remove when removing protected-topic configuration
  let shard = RelayShard.parse(elements[0]).valueOr:
    raise newException(
      ValueError,
      "Invalid pubsub topic. Pubsub topics must be in the format /waku/2/rs/<cluster-id>/<shard-id>",
    )
  return ProtectedShard(shard: shard.shardId, key: publicKey)

proc completeCmdArg*(T: type ProtectedShard, val: string): seq[string] =
  return @[]

proc defaultListenAddress*(): IpAddress =
  # TODO: Should probably listen on both ipv4 and ipv6 by default.
  (static IpAddress(family: IpAddressFamily.IPv4, address_v4: [0'u8, 0, 0, 0]))

proc defaultColocationLimit*(): int =
  return DefaultColocationLimit

proc completeCmdArg*(T: type EthRpcUrl, val: string): seq[string] =
  return @[]

proc parseCmdArg*(T: type EthRpcUrl, s: string): T =
  ## allowed patterns:
  ## http://url:port
  ## https://url:port
  ## http://url:port/path
  ## https://url:port/path
  ## http://url/with/path
  ## http://url:port/path?query
  ## https://url:port/path?query
  ## https://username:password@url:port/path
  ## https://username:password@url:port/path?query
  ## supports IPv4, IPv6, URL-encoded credentials
  ## disallowed patterns:
  ## any valid/invalid ws or wss url
  var httpPattern =
    re2"^(https?):\/\/(([^\s:@]*(?:%[0-9A-Fa-f]{2})*):([^\s:@]*(?:%[0-9A-Fa-f]{2})*)@)?((?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)*[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?|(?:(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)|\[[0-9a-fA-F:]+\])(?::([0-9]{1,5}))?(\/[^\s?#]*)?(\?[^\s#]*)?(#[^\s]*)?$"
  var wsPattern =
    re2"^(wss?):\/\/([\w-]+(\.[\w-]+)+)(:[0-9]{1,5})?(\/[\w.,@?^=%&:\/~+#-]*)?$"
  if regex.match(s, wsPattern):
    raise newException(
      ValueError, "Websocket RPC URL is not supported, Please use an HTTP URL"
    )
  if not regex.match(s, httpPattern):
    raise newException(ValueError, "Invalid HTTP RPC URL")
  return EthRpcUrl(s)

proc toNetworkPresetConf*(
    preset: string, clusterId: Opt[uint16]
): ConfResult[Opt[NetworkPresetConf]] =
  var lcPreset = toLowerAscii(preset)
  if clusterId.isSome() and clusterId.get() == 1:
    warn(
      "TWN - The Waku Network configuration will not be applied when `--cluster-id=1` is passed in future releases. Use `--preset=twn` instead."
    )
    lcPreset = "twn"

  return lookupPreset(lcPreset)

proc logIgnoredFlags*(warnings: openArray[string]) =
  for msg in warnings:
    warn "configuration flag ignored", detail = msg
