## The options of the `create_node` JSON, and their translation to the per-layer
## configs. `NodeCliConf` has the ones of the node app.

import std/strutils, results, chronos, confutils, confutils/defs, confutils/std/net
import
  logos_delivery/waku/common/logging,
  logos_delivery/waku/waku_mix,
  logos_delivery/api/conf/
    [kernel_options, kernel_conf_from_options, logos_delivery_conf, modes]

export kernel_options, kernel_conf_from_options, logos_delivery_conf

type NodeLibConf* = object of KernelOptions
  mode* {.
    desc:
      "Core (full service node) or Edge (client only). Required, except on a kernel-only node.",
    defaultValue: Opt.none(LogosDeliveryMode),
    name: "mode"
  .}: Opt[LogosDeliveryMode]

  messagingApi* {.
    desc:
      "Run the Messaging API above the kernel. A kernel-only node (false) takes neither mode nor a Messaging API option.",
    defaultValue: true,
    name: "messaging-api"
  .}: bool

  ## Messaging API. An unset option takes its default from `MessagingConf`.
  reliabilityEnabled* {.
    desc: "Confirm each send against a Store node. Default is false.",
    defaultValue: Opt.none(bool),
    name: "reliability"
  .}: Opt[bool]

  anonymityLevel* {.
    desc:
      "Sender anonymity level: None, Preferred or Required. A level above None needs mix. Default is None.",
    defaultValue: Opt.none(AnonymityLevel),
    name: "anonymity-level"
  .}: Opt[AnonymityLevel]

  rateLimitEnabled* {.
    desc: "Limit the messages sent per epoch. Default is false.",
    defaultValue: Opt.none(bool),
    name: "rate-limit-enabled"
  .}: Opt[bool]

  rateLimitEpochPeriodSec* {.
    desc: "Length of a rate limit epoch, in seconds.",
    defaultValue: Opt.none(uint64),
    name: "rate-limit-epoch-sec"
  .}: Opt[uint64]

  rateLimitMessagesPerEpoch* {.
    desc: "Messages that can be sent in a rate limit epoch.",
    defaultValue: Opt.none(uint64),
    name: "rate-limit-messages-per-epoch"
  .}: Opt[uint64]

  rateLimitApproachedThresholdPercent* {.
    desc: "Percent of the rate limit from which it counts as approached.",
    defaultValue: Opt.none(uint64),
    name: "rate-limit-approached-threshold-percent"
  .}: Opt[uint64]

  backfillEnabled* {.
    desc: "Fetch the messages missed while offline from a Store node. Default is true.",
    defaultValue: Opt.none(bool),
    name: "backfill-enabled"
  .}: Opt[bool]

  backfillRequestTimeoutSeconds* {.
    desc: "Timeout of a backfill request, in seconds. Default is 10.",
    defaultValue: Opt.none(int64),
    name: "backfill-request-timeout-seconds"
  .}: Opt[int64]

proc parseCmdArg*(T: type LogosDeliveryMode, s: string): T {.raises: [ValueError].} =
  case s.strip().toLowerAscii()
  of "core":
    return LogosDeliveryMode.Core
  of "edge":
    return LogosDeliveryMode.Edge
  else:
    raise
      newException(ValueError, "invalid mode (expected 'Core' or 'Edge'): '" & s & "'")

proc defaultNodeLibConf*(): Result[NodeLibConf, string] =
  ## The defaults of a kernel-only node. The protocol flags stay unset.
  try:
    var conf = NodeLibConf.load(version = "", cmdLine = @[])
    conf.messagingApi = false
    return ok(conf)
  except CatchableError:
    return err("could not load the library defaults: " & getCurrentExceptionMsg())

proc defaultMessagingLibConf*(): Result[NodeLibConf, string] =
  ## The defaults of a node with the Messaging API: ephemeral ports, and no
  ## protocol flag, so that the mode sets them.
  var conf = defaultNodeLibConf().valueOr:
    return err("could not load the kernel defaults: " & error)
  conf.messagingApi = true
  conf.tcpPort = Port(0)
  conf.discv5UdpPort = Port(0)
  conf.websocketPort = Port(0)
  return ok(conf)

func messagingOptionsSet(conf: NodeLibConf): seq[string] =
  let options = {
    "reliability": conf.reliabilityEnabled.isSome(),
    "anonymity-level": conf.anonymityLevel.isSome(),
    "rate-limit-enabled": conf.rateLimitEnabled.isSome(),
    "rate-limit-epoch-sec": conf.rateLimitEpochPeriodSec.isSome(),
    "rate-limit-messages-per-epoch": conf.rateLimitMessagesPerEpoch.isSome(),
    "rate-limit-approached-threshold-percent":
      conf.rateLimitApproachedThresholdPercent.isSome(),
    "backfill-enabled": conf.backfillEnabled.isSome(),
    "backfill-request-timeout-seconds": conf.backfillRequestTimeoutSeconds.isSome(),
  }
  var names: seq[string]
  for (name, isSet) in options:
    if isSet:
      names.add(name)
  return names

func init(T: type MessagingConf, conf: NodeLibConf): MessagingConf =
  var m = MessagingConf()
  m.reliability = conf.reliabilityEnabled.get(m.reliability)
  m.anonymityLevel = conf.anonymityLevel.get(m.anonymityLevel)
  m.rateLimit.enabled = conf.rateLimitEnabled.get(m.rateLimit.enabled)
  m.rateLimit.epochPeriodSec =
    conf.rateLimitEpochPeriodSec.get(m.rateLimit.epochPeriodSec)
  m.rateLimit.messagesPerEpoch =
    conf.rateLimitMessagesPerEpoch.get(m.rateLimit.messagesPerEpoch)
  m.rateLimit.approachedThresholdPercent =
    conf.rateLimitApproachedThresholdPercent.get(m.rateLimit.approachedThresholdPercent)
  m.backfill = conf.backfillEnabled.get(m.backfill)
  m.backfillRequestTimeoutSec =
    conf.backfillRequestTimeoutSeconds.get(m.backfillRequestTimeoutSec)
  return m

proc init*(
    T: type LogosDeliveryConf, conf: NodeLibConf
): Result[LogosDeliveryConf, string] =
  ## With `messagingApi`, `mode` shapes the protocol flags that `conf` leaves
  ## unset. Without it, a kernel-only node from `conf` as-is.
  if not conf.messagingApi:
    if conf.mode.isSome():
      return err("a kernel-only node takes no mode: drop 'mode' or 'messaging-api'")
    let messagingOptions = conf.messagingOptionsSet()
    if messagingOptions.len > 0:
      return err(
        "the Messaging API options need messaging-api: " & messagingOptions.join(", ")
      )
    let kernel = KernelConf.init(conf).valueOr:
      return err("invalid kernel-only config: " & error)
    return ok(LogosDeliveryConf(kernelConf: kernel))

  let mode = conf.mode.valueOr:
    return err(
      "mode is required: 'Core' or 'Edge' (a kernel-only node sets 'messaging-api' to false instead)"
    )
  var expanded = conf
  applyMode(expanded, mode)
  let kernel = KernelConf.init(expanded).valueOr:
    return err("invalid kernel config of a messaging node: " & error)
  return ok(
    LogosDeliveryConf(
      kernelConf: kernel, messagingConf: Opt.some(MessagingConf.init(conf))
    )
  )
