import std/[json, strutils]
import results

proc parseJsonObject*(json: string): Result[JsonNode, string] =
  ## Parses JSON that an app passed to the library. The text can be anything.
  ## `JsonNode.hasKey` and `[]` raise a defect on a node that is not an object.
  let node =
    try:
      parseJson(json)
    except CatchableError as e:
      return err(e.msg)

  if node.kind != JObject:
    return err("not a JSON object")

  ok(node)

proc getProtoInt64*(node: JsonNode, key: string): Result[Opt[int64], string] =
  try:
    let (value, ok) =
      if node.hasKey(key):
        if node[key].kind == JString:
          (parseBiggestInt(node[key].getStr()), true)
        else:
          (node[key].getBiggestInt(), true)
      else:
        (0, false)

    if ok:
      return ok(Opt.some(value))

    return ok(Opt.none(int64))
  except CatchableError:
    return err("Invalid int64 value in `" & key & "`")
