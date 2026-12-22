import results

const DefaultFilterEnabled: bool = false

###################################
## Filter Service Config Builder ##
###################################
type FilterServiceConfBuilder* = object
  enabled*: Opt[bool]

proc init*(T: type FilterServiceConfBuilder): FilterServiceConfBuilder =
  FilterServiceConfBuilder()

proc withEnabled*(b: var FilterServiceConfBuilder, enabled: bool) =
  b.enabled = Opt.some(enabled)

proc build*(b: FilterServiceConfBuilder): bool =
  return b.enabled.get(DefaultFilterEnabled)
