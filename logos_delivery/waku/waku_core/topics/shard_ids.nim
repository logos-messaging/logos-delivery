## The shard ids of auto-sharding.
##
## A content topic that hashes to the index `i` goes to the shard id at the index `i`.
## Most networks use the range `[0..n-1]`. This type keeps a range as its
## count only, so a large range uses little memory and `$` gives a short text.

{.push raises: [].}

import std/[sets, strutils]

const MaxShardIdCount* = 65536'u32 ## The number of different `uint16` shard ids.

type ShardIds* = object
  ## A list of shard ids in the order of their index. When `ids` is empty,
  ## the list is the range `[0..count-1]`. The default value is an empty list.
  count: uint32
  ids: seq[uint16]

func isRange(ids: openArray[uint16]): bool =
  for i, id in ids:
    if id.int != i:
      return false
  return true

func init*(T: type ShardIds, count: uint32): T =
  ## The range `[0..count-1]`. The count must not be more than 65536.
  doAssert count <= MaxShardIdCount, "a shard count must not be more than 65536"
  return ShardIds(count: count)

func init*(T: type ShardIds, ids: openArray[uint16]): T =
  ## The shard ids in the given order. The list `[0..n-1]` becomes the range of count `n`.
  if ids.isRange():
    return ShardIds(count: uint32(ids.len))
  return ShardIds(ids: @ids)

func len*(s: ShardIds): int =
  if s.ids.len > 0:
    return s.ids.len
  return s.count.int

func `[]`*(s: ShardIds, i: int): uint16 =
  ## The shard id at the index `i`.
  if s.ids.len > 0:
    return s.ids[i]
  doAssert i >= 0 and i < s.len, "shard index out of range"
  return uint16(i)

func contains*(s: ShardIds, id: uint16): bool =
  if s.ids.len > 0:
    return id in s.ids
  return id.uint32 < s.count

func hasDuplicates*(s: ShardIds): bool =
  ## A range has no duplicates. A list can have them.
  var seen = initHashSet[uint16]()
  for id in s.ids:
    if seen.containsOrIncl(id):
      return true
  return false

iterator items*(s: ShardIds): uint16 =
  for i in 0 ..< s.len:
    yield s[i]

func `$`*(s: ShardIds): string =
  ## A range gives the short form `[0..n-1]`. A list gives each id.
  if s.ids.len > 0:
    return "[" & s.ids.join(", ") & "]"
  case s.count
  of 0:
    return "[]"
  of 1:
    return "[0]"
  else:
    return "[0.." & $(s.count - 1) & "]"

{.pop.}
