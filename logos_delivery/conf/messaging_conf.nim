## The Messaging API's own options. What the kernel can serve is read from the
## kernel, not configured here.

{.push raises: [].}

import
  logos_delivery/api/conf/modes,
  logos_delivery/messaging/rate_limit_manager/rate_limit_config

export modes, rate_limit_config

type MessagingConf* = object
  reliability*: bool = DefaultP2pReliability ## Store-based send reliability.
  anonymityLevel*: AnonymityLevel = AnonymityLevel.None
  rateLimit*: RateLimitConfig = DefaultRateLimitConfig
  backfill*: bool = true ## Store catch-up of missed messages after a start.
  backfillRequestTimeoutSec*: int64 = 10

{.pop.}
