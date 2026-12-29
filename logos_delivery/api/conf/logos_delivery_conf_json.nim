{.push raises: [].}

import std/[enumutils, json, strutils, tables]
import results

import tools/confutils/conf_from_json
import logos_delivery/api/conf/[logos_delivery_conf, modes]

const
  # Lowercased, since `collectJsonFields` keys the object case-insensitively.
  KeyMode = "mode"
  KeyMessagingApi = "messagingapi"
  KeyMessagingApiSwitch = "messaging-api"
  RemovedSections = [
    ("messagingoverrides", ""),
    ("kernelconf", ", and set 'messaging-api' to false for a kernel-only node"),
  ]
    ## The nested sections of the JSON before it became flat, and what else
    ## replaces each.

type
  JsonFields = Table[string, (string, JsonNode)]

  MessagingOption {.pure.} = enum
    ## A `MessagingConf` option of the JSON config. A key names it by its
    ## symbol (camelCase field name) or by its kebab-case string value. These
    ## never go to the `NodeCliConf`.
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

proc takeMode(fields: var JsonFields): Result[Opt[LogosDeliveryMode], string] =
  ## Removes `mode` from `fields` and returns it, if it is there. JSON `null`
  ## is treated as unset.
  if not fields.hasKey(KeyMode):
    return ok(Opt.none(LogosDeliveryMode))
  let value = fields.getOrDefault(KeyMode)[1]
  if value.kind == JNull:
    fields.del(KeyMode)
    return ok(Opt.none(LogosDeliveryMode))
  if value.kind != JString:
    return err("mode must be a string")
  let mode = parseMode(value.getStr()).valueOr:
    return err("could not read the mode: " & error)
  fields.del(KeyMode)
  return ok(Opt.some(mode))

proc takeMessagingApi(fields: var JsonFields): Result[bool, string] =
  ## Removes `messaging-api` from `fields` and returns it. The default is true;
  ## JSON `null` keeps the default.
  if fields.hasKey(KeyMessagingApi) and fields.hasKey(KeyMessagingApiSwitch):
    return err("messaging-api was set twice, by its field name and its switch name")
  for key in [KeyMessagingApi, KeyMessagingApiSwitch]:
    if fields.hasKey(key):
      let value = fields.getOrDefault(key)[1]
      if value.kind == JNull:
        fields.del(key)
        return ok(true)
      if value.kind != JBool:
        return err("messaging-api must be a bool")
      fields.del(key)
      return ok(value.getBool())
  return ok(true)

proc takeMessagingFields(fields: var JsonFields): Result[MessagingFields, string] =
  ## Moves non-null Messaging API options out of `fields`.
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
        let field = fields.getOrDefault(key)
        fields.del(key)
        if field[1].kind != JNull:
          taken[option] = field
  return ok(taken)

proc parseOption[U](
    option: MessagingOption, jsonKey: string, value: JsonNode, prefix: string
): Result[U, string] =
  let parsed = parseScalarInto[U](value, symbolName(option), jsonKey, prefix).valueOr:
    return err("invalid Messaging API option: " & error)
  return ok(parsed)

proc applyMessagingFields(
    messaging: var MessagingConf, fields: MessagingFields
): Result[void, string] =
  ## Sets each option of `fields` on `messaging`.
  const prefix = "Failed to parse config field"
  for option, (jsonKey, value) in fields.pairs():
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

const CommandLineOnlyOptions = [
  (
    keys: ["config-file", "configfile"],
    reason: "config-file is only for the command line: put its keys in this JSON",
  ),
  (
    keys: ["force-reachability", "forcereachability"],
    reason:
      "force-reachability is only for tests from the command line: remove it from this JSON",
  ),
]

proc applyKernelFields(
    cli: var NodeCliConf, fields: var JsonFields
): Result[void, string] =
  ## Sets every option left in `fields` on `cli`; an unknown one is an error.
  for (keys, reason) in CommandLineOnlyOptions:
    for key in keys:
      if not fields.hasKey(key):
        continue
      if fields.getOrDefault(key)[1].kind != JNull:
        return err(reason)
      fields.del(key)
  applyJsonFieldsToConf(
    cli, fields, "Failed to parse config field",
    "Unrecognized configuration option(s) found",
  ).isOkOr:
    return err("invalid kernel options: " & error)
  return ok()

proc parseLogosDeliveryConf*(jsonStr: string): Result[LogosDeliveryConf, string] =
  ## One flat object. Kernel keys use `logosdeliverynode` flag names or their
  ## config field names; `mode` and some Messaging API keys exist only in this
  ## JSON. With `messaging-api` (the default) `mode` is
  ## required and the ports are ephemeral unless set. `messaging-api: false`
  ## gives a kernel-only node with the defaults of the flags, which takes
  ## neither `mode` nor a Messaging API option.
  var node: JsonNode
  try:
    node = parseJson(jsonStr)
  except CatchableError as e:
    return err("invalid JSON: " & e.msg)
  if node.kind != JObject:
    return err("configuration JSON must be an object")

  var fields = collectJsonFields(node).valueOr:
    return err("invalid configuration JSON: " & error)
  for (section, also) in RemovedSections:
    if fields.hasKey(section):
      return err(
        "the configuration JSON is flat, move the keys of this section to the top level: " &
          fields.getOrDefault(section)[0] & also
      )

  let messagingApi = takeMessagingApi(fields).valueOr:
    return err("invalid configuration JSON: " & error)
  let mode = takeMode(fields).valueOr:
    return err("invalid configuration JSON: " & error)
  let messagingFields = takeMessagingFields(fields).valueOr:
    return err("invalid configuration JSON: " & error)

  if not messagingApi:
    if mode.isSome():
      return err("a kernel-only node takes no mode: drop 'mode' or 'messaging-api'")
    if messagingFields.len > 0:
      return err(
        unknownKeysError(
          messagingFields, "the Messaging API options need messaging-api"
        )
      )
    var cli = defaultKernelConf(ModeProtocolFlags()).valueOr:
      return err("could not load the kernel defaults: " & error)
    applyKernelFields(cli, fields).isOkOr:
      return err("invalid configuration JSON: " & error)
    return LogosDeliveryConf.init(cli)

  if mode.isNone():
    return err(
      "mode is required: 'Core' or 'Edge' (a kernel-only node sets 'messaging-api' to false instead)"
    )
  var cli = defaultApiNodeCliConf().valueOr:
    return err("could not load the library defaults: " & error)
  applyKernelFields(cli, fields).isOkOr:
    return err("invalid configuration JSON: " & error)
  var messaging = MessagingConf()
  applyMessagingFields(messaging, messagingFields).isOkOr:
    return err("invalid configuration JSON: " & error)
  return LogosDeliveryConf.init(cli, mode.get(), Opt.some(messaging))

{.pop.}
