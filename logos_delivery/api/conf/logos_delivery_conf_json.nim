{.push raises: [].}

import std/[json, tables]
import results

import logos_delivery/api/conf/[options_from_json, node_lib_conf]

const RemovedSections = [
  ("messagingoverrides", ""),
  ("kernelconf", ", and set 'messaging-api' to false for a kernel-only node"),
]
  ## The nested sections of the JSON before it became flat, and what else
  ## replaces each. Lowercased, since `collectJsonFields` keys the object
  ## case-insensitively.

type JsonFields = Table[string, (string, JsonNode)]

proc checkFields(fields: var JsonFields): Result[void, string] =
  ## Rejects what the generic parsing of `NodeLibConf` cannot.
  for (section, also) in RemovedSections:
    if fields.hasKey(section):
      return err(
        "the configuration JSON is flat, move the keys of this section to the top level: " &
          fields.getOrDefault(section)[0] & also
      )
  for key in ["messagingapi", "messaging-api"]:
    if fields.hasKey(key) and fields.getOrDefault(key)[1].kind notin {JBool, JNull}:
      return err("messaging-api must be a bool")
  for key in ["config-file", "configfile"]:
    if fields.hasKey(key):
      if fields.getOrDefault(key)[1].kind != JNull:
        return
          err("config-file is only for the command line: put its keys in this JSON")
      fields.del(key)
  return ok()

proc withFields(
    defaults: NodeLibConf, fields: JsonFields
): Result[NodeLibConf, string] =
  ## `defaults` with every option of `fields`; an unknown one is an error.
  var conf = defaults
  var left = fields
  applyJsonFieldsToConf(
    conf, left, "Failed to parse config field",
    "Unrecognized configuration option(s) found",
  ).isOkOr:
    return err("invalid options: " & error)
  return ok(conf)

proc parseLogosDeliveryConf*(jsonStr: string): Result[LogosDeliveryConf, string] =
  ## One flat object with the options of `NodeLibConf`, by their name or their
  ## field name. With `messaging-api` (the default) `mode` is required and the
  ## ports are ephemeral unless set. `messaging-api: false` gives a kernel-only
  ## node with the defaults of the flags, which takes neither `mode` nor a
  ## Messaging API option.
  var node: JsonNode
  try:
    node = parseJson(jsonStr)
  except CatchableError as e:
    return err("invalid JSON: " & e.msg)
  if node.kind != JObject:
    return err("configuration JSON must be an object")

  var fields = collectJsonFields(node).valueOr:
    return err("invalid configuration JSON: " & error)
  checkFields(fields).isOkOr:
    return err("invalid configuration JSON: " & error)

  let messagingDefaults = defaultMessagingLibConf().valueOr:
    return err("could not load the library defaults: " & error)
  var conf = messagingDefaults.withFields(fields).valueOr:
    return err("invalid configuration JSON: " & error)
  if not conf.messagingApi:
    # A kernel-only node has other defaults.
    let kernelDefaults = defaultNodeLibConf().valueOr:
      return err("could not load the kernel defaults: " & error)
    conf = kernelDefaults.withFields(fields).valueOr:
      return err("invalid configuration JSON: " & error)
  return LogosDeliveryConf.init(conf)

{.pop.}
