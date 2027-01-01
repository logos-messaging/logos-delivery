import std/[json, macros, net, strutils, tables]
import results
import logos_delivery/api/conf/[modes, option_values], ./config_option_meta

# The shared JSON walker is `raises: []` so the messaging FFI parser (also
# `raises: []`) can build on it.
{.push raises: [].}

proc collectJsonFields*(
    jsonNode: JsonNode
): Result[Table[string, (string, JsonNode)], string] =
  ## Walk the top-level JSON object and key it by lowercased names.
  if jsonNode.kind != JObject:
    return err("config JSON must be a JSON object, got " & $jsonNode.kind)
  var jsonFields: Table[string, (string, JsonNode)]
  for key, value in jsonNode:
    let lowerKey = key.toLowerAscii()
    if jsonFields.hasKey(lowerKey):
      let firstKey = jsonFields.getOrDefault(lowerKey)[0]
      return err(
        "Duplicate configuration option (case-insensitive): '" & firstKey & "' and '" &
          key & "'"
      )
    jsonFields[lowerKey] = (key, value)
  return ok(jsonFields)

proc unknownKeysError*[K](
    jsonFields: Table[K, (string, JsonNode)], prefix: string
): string =
  ## Format leftover JSON keys as an error message.
  var keys = newSeq[string]()
  for _, (jsonKey, _) in pairs(jsonFields):
    keys.add(jsonKey)
  return prefix & ": " & keys.join(", ")

proc jsonScalarToString(node: JsonNode): Result[string, string] =
  ## Convert a scalar JSON value to its string form.
  case node.kind
  of JString:
    return ok(node.getStr())
  of JInt:
    return ok($node.getInt())
  of JFloat:
    return ok($node.getFloat())
  of JBool:
    return ok($node.getBool())
  else:
    return err("expected scalar JSON value, got " & $node.kind)

func parseInteger[T: SomeInteger](
    _: typedesc[T], s: string
): T {.raises: [ValueError].} =
  let value =
    when T is SomeSignedInt:
      parseBiggestInt(s)
    else:
      parseBiggestUInt(s)
  if value > T.high:
    raise newException(ValueError, s & " exceeds max value of " & $T.high)
  if value < T.low:
    raise newException(ValueError, s & " exceeds min value of " & $T.low)
  return T(value)

func parseEnumValue[T: enum](_: typedesc[T], s: string): T {.raises: [ValueError].} =
  for value in T:
    if normalize($value) == normalize(s):
      return value
  raise newException(ValueError, "Invalid enum value: " & s)

proc parseValue[T](_: typedesc[T], s: string): T {.raises: [ValueError].} =
  mixin parseCmdArg
  when T is string:
    s
  elif T is bool:
    s.len == 0 or parseBool(s)
  elif T is Port:
    # An empty port is 0.
    Port(
      if s.len == 0:
        0'u16
      else:
        parseInteger(uint16, s)
    )
  elif T is IpAddress:
    parseIpAddress(s)
  elif T is SomeInteger:
    parseInteger(T, s)
  elif T is enum and T isnot LogosDeliveryMode:
    parseEnumValue(T, s)
  else:
    try:
      parseCmdArg(T, s)
    except CatchableError as e:
      raise newException(ValueError, e.msg)

proc parseField[T](
    _: typedesc[T], jsonValue: JsonNode, confField, jsonKey, prefix: string
): Result[T, string] =
  ## Parse a JSON scalar, or an array of them for a `seq`.
  let context = prefix & " '" & confField & "' from JSON key '" & jsonKey & "'"
  when T is Opt:
    let value =
      ?parseField(typeof(default(T).get()), jsonValue, confField, jsonKey, prefix)
    return ok(Opt.some(value))
  elif T is seq:
    if jsonValue.kind != JArray:
      return err(context & " must be a JSON array")
    var values: T
    for item in jsonValue:
      values.add(?parseField(typeof(default(T)[0]), item, confField, jsonKey, prefix))
    return ok(values)
  else:
    let s = jsonScalarToString(jsonValue).valueOr:
      return err(context & ": " & error)
    try:
      return ok(parseValue(T, s))
    except ValueError as e:
      # Do not include `s`: it can be a private key or an RPC URL with credentials.
      return err(context & ": " & e.msg)

proc applyJsonFieldsToConf*[T](
    conf: var T,
    jsonFields: var Table[string, (string, JsonNode)],
    parseErrPrefix: string,
    unknownErrPrefix: string,
): Result[void, string] =
  ## Write each conf field matched (case-insensitive) by name or CLI `name:` pragma.
  ## JSON `null` leaves the field unset; unknown keys error.
  for confField, confValue in fieldPairs(conf):
    # Match a field by its name or by its CLI name: pragma; case-insensitive.
    var matchKey = ""
    let lowerField = confField.toLowerAscii()
    if jsonFields.hasKey(lowerField):
      matchKey = lowerField
    when confValue.hasCustomPragma(config_option_meta.name):
      let lowerCliName =
        confValue.getCustomPragmaVal(config_option_meta.name).toLowerAscii()
      if lowerCliName != lowerField and jsonFields.hasKey(lowerCliName):
        if matchKey != "": # field-name form already present: set twice
          return err(
            "config option '" & confField & "' was set twice, via '" &
              jsonFields.getOrDefault(matchKey)[0] & "' and '" &
              jsonFields.getOrDefault(lowerCliName)[0] & "'"
          )
        matchKey = lowerCliName
    if matchKey != "":
      let (jsonKey, jsonValue) = jsonFields.getOrDefault(matchKey)
      if jsonValue.kind == JNull:
        # JSON null leaves the field unset; it keeps its default.
        jsonFields.del(matchKey)
      else:
        confValue =
          ?parseField(typeof(confValue), jsonValue, confField, jsonKey, parseErrPrefix)
        jsonFields.del(matchKey)
  if jsonFields.len > 0:
    return err(unknownKeysError(jsonFields, unknownErrPrefix))
  ok()

{.pop.}
