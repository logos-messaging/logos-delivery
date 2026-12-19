{.push raises: [].}

import std/[json, strutils, tables]
import results

import tools/confutils/conf_from_json
import logos_delivery/api/conf/[logos_delivery_conf, modes]

const
  # Lowercased, since `collectJsonFields` keys the object case-insensitively.
  KeyMessagingApi = "messagingapi"
  KeyMessagingApiSwitch = "messaging-api"
  KeyMode = "mode"
  KeyPreset = "preset"

proc parseMode(s: string): Result[LogosDeliveryMode, string] =
  case s.strip().toLowerAscii()
  of "core":
    return ok(LogosDeliveryMode.Core)
  of "edge":
    return ok(LogosDeliveryMode.Edge)
  else:
    return err("invalid mode: '" & s & "' (expected 'Core' or 'Edge')")

proc takeString(
    fields: var Table[string, (string, JsonNode)], key: string
): Result[Opt[string], string] =
  ## Removes `key` from `fields` and returns its string value, if it is there.
  if not fields.hasKey(key):
    return ok(Opt.none(string))
  let (jsonKey, v) = fields.getOrDefault(key)
  if v.kind != JString:
    return err("config option must be a string: " & jsonKey)
  fields.del(key)
  return ok(Opt.some(v.getStr().strip()))

proc takeBool(
    fields: var Table[string, (string, JsonNode)], key: string
): Result[Opt[bool], string] =
  ## Removes `key` from `fields` and returns its bool value, if it is there.
  if not fields.hasKey(key):
    return ok(Opt.none(bool))
  let (jsonKey, v) = fields.getOrDefault(key)
  if v.kind != JBool:
    return err("config option must be a bool: " & jsonKey)
  fields.del(key)
  return ok(Opt.some(v.getBool()))

proc parseLogosDeliveryConf*(jsonStr: string): ConfResult[LogosDeliveryConf] =
  ## One flat object, with the keys of the `logosdeliverynode` CLI flags. Each
  ## key belongs to one layer: `messagingApi`, `mode` and `preset` select and shape
  ## the stack, messaging fields go to the messaging layer, and every other key
  ## is a kernel field. An explicit kernel field wins over the mode and the
  ## preset.
  var node: JsonNode
  try:
    node = parseJson(jsonStr)
  except CatchableError as e:
    return err("invalid JSON: " & e.msg)
  if node.kind != JObject:
    return err("configuration JSON must be an object")

  var fields = ?collectJsonFields(node)

  let messagingApiField = ?takeBool(fields, KeyMessagingApi)
  let messagingApiSwitch = ?takeBool(fields, KeyMessagingApiSwitch)
  if messagingApiField.isSome() and messagingApiSwitch.isSome():
    return err("config option given twice: messagingApi and messaging-api")
  let messagingApi = messagingApiField.get(messagingApiSwitch.get(true))
  let modeStr = ?takeString(fields, KeyMode)
  let mode =
    if modeStr.isSome():
      ?parseMode(modeStr.get())
    else:
      LogosDeliveryMode.Core
  let preset = (?takeString(fields, KeyPreset)).get("")

  if not messagingApi:
    if modeStr.isSome():
      return err("a kernel-only config takes no mode: mode needs messagingApi")
    let messagingKeys = jsonKeysOf(MessagingClientConf, fields)
    if messagingKeys.len > 0:
      return err("messaging options need messagingApi: " & messagingKeys.join(", "))
    var kernel = ?defaultKernelConf(ModeProtocolFlags())
    kernel.preset = preset
    ?applyJsonFieldsToConf(
      kernel, fields, "Failed to parse config field",
      "Unrecognized configuration option(s) found",
    )
    # After the fields, so that the defaults see the `preset` of the config.
    applyModeFlags(kernel, DefaultKernelModeFlags)
    return ok(LogosDeliveryConf.init(KernelConf(kernel)))

  var messaging = MessagingClientConf()
  ?takeJsonFieldsIntoConf(messaging, fields, "Failed to parse messaging field")

  var kernel = ?libraryKernelConf()
  ?applyJsonFieldsToConf(
    kernel, fields, "Failed to parse config field",
    "Unrecognized configuration option(s) found",
  )
  return LogosDeliveryConf.init(
    mode = mode,
    preset = preset,
    messagingOverrides = messaging,
    kernelConfArg = Opt.some(KernelConf(kernel)),
  )

{.pop.}
