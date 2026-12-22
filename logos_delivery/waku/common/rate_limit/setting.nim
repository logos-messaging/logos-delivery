{.push raises: [].}

import chronos/timer, std/[tables, strutils, sequtils], regex, results

# Setting for TokenBucket defined as volume over period of time
type RateLimitSetting* = tuple[volume: int, period: Duration]

type RateLimitedProtocol* = enum
  GLOBAL
  STOREV3
  LIGHTPUSH
  PEEREXCHG
  FILTER

type ProtocolRateLimitSettings* = Table[RateLimitedProtocol, RateLimitSetting]

# Set the default to switch off rate limiting for now
let DefaultGlobalNonRelayRateLimit*: RateLimitSetting = (0, 0.minutes)
let UnlimitedRateLimit*: RateLimitSetting = (0, 0.seconds)

# Acceptable call frequence from one peer using filter service
# Assumption is having to set up a subscription with max 30 calls than using ping in every min
# While subscribe/unsubscribe events are distributed in time among clients, pings will happen regularly from
# all subscribed peers
let FilterDefaultPerPeerRateLimit*: RateLimitSetting = (30, 1.minutes)

# For being used under GC-safe condition must use threadvar
var DefaultProtocolRateLimit* {.threadvar.}: ProtocolRateLimitSettings
DefaultProtocolRateLimit =
  {GLOBAL: UnlimitedRateLimit, FILTER: FilterDefaultPerPeerRateLimit}.toTable()

## Limits every node applies unless the operator sets its own. The default
## protocol posture serves filter, lightpush and peer exchange to light clients.
const DefaultServiceRateLimits* = ["filter:100/1s", "lightpush:5/1s", "px:5/1s"]

proc isUnlimited*(t: RateLimitSetting): bool {.inline.} =
  return t.volume <= 0 or t.period <= 0.seconds

func `$`*(t: RateLimitSetting): string {.inline.} =
  return
    if t.isUnlimited():
      "no-limit"
    else:
      $t.volume & "/" & $t.period

proc translate(sProtocol: string): RateLimitedProtocol {.raises: [ValueError].} =
  if sProtocol.len == 0:
    return GLOBAL

  case sProtocol
  of "global":
    return GLOBAL
  of "storev3":
    return STOREV3
  of "lightpush":
    return LIGHTPUSH
  of "px":
    return PEEREXCHG
  of "filter":
    return FILTER
  else:
    raise newException(ValueError, "Unknown protocol definition: " & sProtocol)

proc fillSettingTable(
    t: var ProtocolRateLimitSettings, sProtocol: var string, setting: RateLimitSetting
) {.raises: [ValueError].} =
  if sProtocol == "store":
    # generic store will only applies to version which is not listed directly
    discard t.hasKeyOrPut(STOREV3, setting)
  else:
    let protocol = translate(sProtocol)
    # always overrides, last one wins if same protocol duplicated
    t[protocol] = setting

proc parse*(
    T: type ProtocolRateLimitSettings, settings: seq[string]
): Result[ProtocolRateLimitSettings, string] =
  var settingsTable: ProtocolRateLimitSettings =
    initTable[RateLimitedProtocol, RateLimitSetting]()

  ## Following regex can match the exact syntax of how rate limit can be set for different protocol or global.
  ## It uses capture groups
  ## group0: Will be check if protocol name is followed by a colon but only if protocol name is set.
  ## group1: Protocol name, if empty we take it as "global" setting
  ## group2: Volume of tokens - only integer
  ## group3: Duration of period - only integer
  ## group4: Unit of period - only h:hour, m:minute, s:second, ms:millisecond allowed
  ## whitespaces are allowed lazily
  const parseRegex =
    """^\s*((store|storev3|lightpush|px|filter)\s*:)?\s*(\d+)\s*\/\s*(\d+)\s*(s|h|m|ms)\s*$"""
  const regexParseSize = re2(parseRegex)
  for settingStr in settings:
    let aSetting = settingStr.toLower()
    try:
      var m: RegexMatch2
      if aSetting.match(regexParseSize, m) == false:
        return err("Invalid rate-limit setting: " & settingStr)

      var sProtocol = aSetting[m.captures[1]]
      let volume = aSetting[m.captures[2]].parseInt()
      let duration = aSetting[m.captures[3]].parseInt()
      let periodUnit = aSetting[m.captures[4]]

      let unit =
        case periodUnit
        of "ms": 1.milliseconds
        of "s": 1.seconds
        of "m": 1.minutes
        else: 1.hours
      if duration < 0 or int64(duration) > int64.high div unit.nanoseconds:
        return err("Rate-limit period out of range: " & settingStr)
      let period =
        case periodUnit
        of "ms": duration.milliseconds
        of "s": duration.seconds
        of "m": duration.minutes
        else: duration.hours

      fillSettingTable(settingsTable, sProtocol, (volume, period))
    except ValueError:
      return err("Invalid rate-limit setting: " & settingStr)

  # If there were no global setting predefined, we set unlimited
  # due it is taken for protocols not defined in the list - thus those will not apply accidentally wrong settings.
  discard settingsTable.hasKeyOrPut(GLOBAL, UnlimitedRateLimit)

  return ok(settingsTable)

func protocolOf(entry: string): string =
  let lowered = entry.toLowerAscii()
  let colon = lowered.find(':')
  return
    if colon < 0:
      ""
    else:
      lowered[0 ..< colon].strip()

func withDefaultRateLimits*(entries: openArray[string]): seq[string] =
  ## Entries to hand to `parse`: the default service limits first and the given
  ## entries after them, so an entry wins for the protocol it names. A global
  ## entry (no protocol) applies to every protocol not named, so it replaces
  ## the defaults of those protocols.
  var named: seq[string]
  var hasGlobal = false
  for entry in entries:
    let protocol = protocolOf(entry)
    if protocol.len == 0:
      hasGlobal = true
    else:
      named.add(protocol)

  let defaults =
    if hasGlobal:
      newSeq[string]()
    else:
      @DefaultServiceRateLimits.filterIt(protocolOf(it) notin named)
  return defaults & @entries

proc getSetting*(
    t: ProtocolRateLimitSettings, protocol: RateLimitedProtocol
): RateLimitSetting =
  let default = t.getOrDefault(GLOBAL, UnlimitedRateLimit)
  return t.getOrDefault(protocol, default)

proc calculateLimitPerSecond*(setting: RateLimitSetting): float64 =
  if setting.isUnlimited():
    return 0.float64
  return (setting.volume.float64 / setting.period.milliseconds.float64) * 1000.float64
