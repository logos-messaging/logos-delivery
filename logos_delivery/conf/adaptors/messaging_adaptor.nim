## `MessagingConf` to and from the `MessagingClientConf` that
## `MessagingClient.new` reads today.

{.push raises: [].}

import results
import
  logos_delivery/api/conf/messaging_conf,
  logos_delivery/waku/factory/conf_builder/waku_conf_builder,
  ../messaging_conf

func toMessagingConf*(c: MessagingClientConf): MessagingConf =
  ## An unset field takes the value `MessagingClient` gives it.
  let defaults = MessagingConf()
  return MessagingConf(
    reliability: c.reliabilityEnabled.get(DefaultP2pReliability),
    anonymityLevel: c.anonymityLevel.get(DefaultAnonymityLevel),
    rateLimit: c.rateLimitConfig(),
    backfill: c.backfillEnabled.get(defaults.backfill),
    backfillRequestTimeoutSec:
      c.backfillRequestTimeoutSeconds.get(defaults.backfillRequestTimeoutSec),
  )

func toMessagingClientConf*(m: MessagingConf): MessagingClientConf =
  return MessagingClientConf(
    reliabilityEnabled: Opt.some(m.reliability),
    anonymityLevel: Opt.some(m.anonymityLevel),
    rateLimitEnabled: Opt.some(m.rateLimit.enabled),
    rateLimitEpochPeriodSec: Opt.some(m.rateLimit.epochPeriodSec),
    rateLimitMessagesPerEpoch: Opt.some(m.rateLimit.messagesPerEpoch),
    rateLimitApproachedThresholdPercent:
      Opt.some(m.rateLimit.approachedThresholdPercent),
    backfillEnabled: Opt.some(m.backfill),
    backfillRequestTimeoutSeconds: Opt.some(m.backfillRequestTimeoutSec),
  )

{.pop.}
