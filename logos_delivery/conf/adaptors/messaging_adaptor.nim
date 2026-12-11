## `MessagingConf` from the `MessagingClientConf` that the CLI and the
## library config parse.

{.push raises: [].}

import results
import logos_delivery/api/conf/messaging_conf, ../messaging_conf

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

{.pop.}
