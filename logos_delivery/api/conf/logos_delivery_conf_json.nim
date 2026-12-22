{.push raises: [].}

import std/[enumutils, json, strutils, tables]
import results

import tools/confutils/conf_from_json
import logos_delivery/api/conf/[logos_delivery_conf, modes]

const
  # Lowercased, since `collectJsonFields` keys the object case-insensitively.
  KeyMode = "mode"
  KeyPreset = "preset"
  KeyKernelConf = "kernelconf"
  KeyMessagingOverrides = "messagingoverrides"

  # `messagingOverrides` keys of the old messaging config whose `NodeCliConf`
  # field has another name, lowercased like the keys.
  MessagingOverrideAliases = [
    ("numshardsincluster", "numshardsinnetwork"),
    ("p2ptcpport", "tcpport"),
    ("listenipv4", "listenaddress"),
    ("ethrpcendpoints", "ethclienturls"),
    ("rlncontractaddress", "rlnrelayethcontractaddress"),
    ("rlnchainid", "rlnrelaychainid"),
    ("rlnusermessagelimit", "rlnrelayusermessagelimit"),
  ]

type
  JsonFields = Table[string, (string, JsonNode)]

  MessagingOption {.pure.} = enum
    ## A `MessagingConf` option of the JSON config. A key names it by its
    ## symbol, the field name of the old messaging config, or by its value, the
    ## CLI switch. These never go to the `NodeCliConf`.
    reliabilityEnabled = "reliability"
    anonymityLevel = "anonymity-level"
    rateLimitEnabled = "rate-limit-enabled"
    rateLimitEpochPeriodSec = "rate-limit-epoch-sec"
    rateLimitMessagesPerEpoch = "rate-limit-messages-per-epoch"
    rateLimitApproachedThresholdPercent = "rate-limit-approached-threshold-percent"
    backfillEnabled = "backfill-enabled"
    backfillRequestTimeoutSeconds = "backfill-request-timeout-seconds"

  MessagingFields = Table[MessagingOption, (string, JsonNode)]

proc parseMode(s: string): Result[LogosDeliveryMode, string] =
  case s.strip().toLowerAscii()
  of "core":
    return ok(LogosDeliveryMode.Core)
  of "edge":
    return ok(LogosDeliveryMode.Edge)
  else:
    return err("invalid mode: '" & s & "' (expected 'Core' or 'Edge')")

proc parseOverrides[T](defaults: T, node: JsonNode, label: string): Result[T, string] =
  ## Parse the JSON object `node` as overrides on top of `defaults`.
  if node.kind != JObject:
    return err(label & " must be a JSON object")
  var fields = ?collectJsonFields(node)
  var conf = defaults
  ?applyJsonFieldsToConf(
    conf,
    fields,
    "Failed to parse " & label & " field",
    "Unrecognized " & label & " option(s) found",
  )
  return ok(conf)

proc takeMessagingFields(fields: var JsonFields): Result[MessagingFields, string] =
  ## Moves the Messaging API options out of `fields`.
  var taken: MessagingFields
  for option in MessagingOption:
    let fieldKey = symbolName(option).toLowerAscii()
    let cliKey = $option
    if fields.hasKey(fieldKey) and fields.hasKey(cliKey):
      return err(
        "config option '" & symbolName(option) & "' was set twice, via '" &
          fields.getOrDefault(fieldKey)[0] & "' and '" & fields.getOrDefault(cliKey)[0] &
          "'"
      )
    for key in [fieldKey, cliKey]:
      if fields.hasKey(key):
        taken[option] = fields.getOrDefault(key)
        fields.del(key)
  return ok(taken)

proc parseOption[U](
    option: MessagingOption, jsonKey: string, value: JsonNode, prefix: string
): Result[U, string] =
  let parsed = parseScalarInto[U](value, symbolName(option), jsonKey, prefix).valueOr:
    return err("invalid Messaging API option: " & error)
  return ok(parsed)

proc applyMessagingFields(
    messaging: var MessagingConf, fields: MessagingFields, prefix: string
): Result[void, string] =
  ## Sets each option of `fields` on `messaging`. JSON `null` keeps the value.
  for option, (jsonKey, value) in fields.pairs():
    if value.kind == JNull:
      continue
    case option
    of MessagingOption.reliabilityEnabled:
      messaging.reliability = ?parseOption[bool](option, jsonKey, value, prefix)
    of MessagingOption.anonymityLevel:
      messaging.anonymityLevel =
        ?parseOption[AnonymityLevel](option, jsonKey, value, prefix)
    of MessagingOption.rateLimitEnabled:
      messaging.rateLimit.enabled = ?parseOption[bool](option, jsonKey, value, prefix)
    of MessagingOption.rateLimitEpochPeriodSec:
      messaging.rateLimit.epochPeriodSec =
        ?parseOption[uint64](option, jsonKey, value, prefix)
    of MessagingOption.rateLimitMessagesPerEpoch:
      messaging.rateLimit.messagesPerEpoch =
        ?parseOption[uint64](option, jsonKey, value, prefix)
    of MessagingOption.rateLimitApproachedThresholdPercent:
      messaging.rateLimit.approachedThresholdPercent =
        ?parseOption[uint64](option, jsonKey, value, prefix)
    of MessagingOption.backfillEnabled:
      messaging.backfill = ?parseOption[bool](option, jsonKey, value, prefix)
    of MessagingOption.backfillRequestTimeoutSeconds:
      messaging.backfillRequestTimeoutSec =
        ?parseOption[int64](option, jsonKey, value, prefix)
  return ok()

proc resolveMessaging(
    fields: MessagingFields, prefix: string
): Result[MessagingConf, string] =
  ## The default messaging config, with the options of `fields`.
  var messaging = MessagingConf()
  ?applyMessagingFields(messaging, fields, prefix)
  return ok(messaging)

proc parseFlatConf(
    mode: LogosDeliveryMode, topJsonNode: var JsonFields
): ConfResult[LogosDeliveryConf] =
  ## [Legacy flat JSON config] Flat shape: a blob of `NodeCliConf` fields and
  ## Messaging API options over the kernel defaults, with no protocol flag, so
  ## that `mode` sets them. Full stack. Delete this proc and its call site to
  ## drop support.
  let messagingFields = takeMessagingFields(topJsonNode).valueOr:
    return err("invalid flat config: " & error)
  var cli = defaultKernelConf(modeFlags = ModeProtocolFlags()).valueOr:
    return err("could not load the kernel defaults: " & error)
  applyJsonFieldsToConf(
    cli, topJsonNode, "Failed to parse config field",
    "Unrecognized configuration option(s) found",
  ).isOkOr:
    return err("invalid flat config: " & error)
  let messaging = resolveMessaging(messagingFields, "Failed to parse config field").valueOr:
    return err("invalid flat config: " & error)
  return LogosDeliveryConf.init(cli, mode, Opt.some(messaging))

proc parseMessagingOverrides(
    preset: string, node: JsonNode
): Result[(NodeCliConf, MessagingConf), string] =
  ## `messagingOverrides` over `defaultApiNodeCliConf` and its default
  ## `MessagingConf`. A key names a field, its CLI switch or the field's name in
  ## the old messaging config.
  if node.kind != JObject:
    return err("messagingOverrides must be a JSON object")
  var fields = collectJsonFields(node).valueOr:
    return err("invalid messagingOverrides: " & error)
  if fields.hasKey(KeyPreset):
    return err("messagingOverrides takes no 'preset': set it at the top level")
  for key in ["config-file", "configfile"]:
    if fields.hasKey(key):
      return err("messagingOverrides takes no 'config-file': put its keys in this JSON")
  let messagingFields = takeMessagingFields(fields).valueOr:
    return err("invalid messagingOverrides: " & error)
  for (alias, field) in MessagingOverrideAliases:
    if fields.hasKey(alias):
      if fields.hasKey(field):
        return err(
          "config option '" & field & "' was set twice, via '" &
            fields.getOrDefault(field)[0] & "' and '" & fields.getOrDefault(alias)[0] &
            "'"
        )
      fields[field] = fields.getOrDefault(alias)
      fields.del(alias)
  var cli = defaultApiNodeCliConf().valueOr:
    return err("could not load the messaging defaults: " & error)
  cli.preset = preset
  applyJsonFieldsToConf(
    cli, fields, "Failed to parse messagingOverrides field",
    "Unrecognized messagingOverrides option(s) found",
  ).isOkOr:
    return err("invalid messagingOverrides: " & error)
  # A contract turns RLN relay on, unless `rln-relay` says otherwise.
  if cli.rlnRelayEthContractAddress != "" and cli.rlnRelay.isNone():
    cli.rlnRelay = Opt.some(true)
  let messaging = resolveMessaging(
    messagingFields, "Failed to parse messagingOverrides field"
  ).valueOr:
    return err("invalid messagingOverrides: " & error)
  return ok((cli, messaging))

proc parseLogosDeliveryConf*(jsonStr: string): ConfResult[LogosDeliveryConf] =
  var node: JsonNode
  try:
    node = parseJson(jsonStr)
  except CatchableError as e:
    return err("invalid JSON: " & e.msg)
  if node.kind != JObject:
    return err("configuration JSON must be an object")

  var top = ?collectJsonFields(node)

  var mode = LogosDeliveryMode.Core
  let hasMode = top.hasKey(KeyMode)
  if hasMode:
    let (_, v) = top.getOrDefault(KeyMode)
    if v.kind != JString:
      return err("mode must be a string")
    mode = ?parseMode(v.getStr())
    top.del(KeyMode)

  if top.hasKey(KeyKernelConf):
    # Kernel-only: a raw kernelConf and no upper layers.
    if hasMode:
      return err("a kernel-only config takes no mode: drop 'mode' or 'kernelConf'")
    let (_, v) = top.getOrDefault(KeyKernelConf)
    let kernel =
      ?parseOverrides(?defaultKernelConf(ModeProtocolFlags()), v, "kernelConf")
    top.del(KeyKernelConf)
    if top.len > 0:
      return err(
        unknownKeysError(
          top, "a kernel-only config takes only 'kernelConf'; unexpected"
        )
      )
    return LogosDeliveryConf.init(kernel)

  # [Legacy flat JSON config] A wrapper key marks our structured shape. Otherwise any
  # leftover top-level key besides `preset` (mode is already consumed) is a bare
  # kernel field -> flat blob. Delete this block to drop flat-shape support.
  if not top.hasKey(KeyMessagingOverrides):
    var bareField = false
    for k in top.keys:
      if k != KeyPreset:
        bareField = true
        break
    if bareField:
      return parseFlatConf(mode, top)

  var preset = ""

  if top.hasKey(KeyPreset):
    let (_, v) = top.getOrDefault(KeyPreset)
    if v.kind != JString:
      return err("preset must be a string")
    preset = v.getStr().strip()
    top.del(KeyPreset)

  let (cli, messaging) =
    if top.hasKey(KeyMessagingOverrides):
      ?parseMessagingOverrides(preset, top.getOrDefault(KeyMessagingOverrides)[1])
    else:
      ?parseMessagingOverrides(preset, newJObject())
  top.del(KeyMessagingOverrides)

  if top.len > 0:
    return err(unknownKeysError(top, "Unrecognized configuration option(s) found"))

  return LogosDeliveryConf.init(cli, mode, Opt.some(messaging))

{.pop.}
