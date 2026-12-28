{.push raises: [].}

## The reachability that a test forces on a node.

import libp2p/protocols/connectivity/autonat/types as autonat_types

type ForceReachability* {.pure.} = enum
  ## Replaces the AutoNAT result, for tests.
  Public = "public"
  Private = "private"

func toNetworkReachability*(forced: ForceReachability): NetworkReachability =
  case forced
  of ForceReachability.Public:
    return NetworkReachability.Reachable
  of ForceReachability.Private:
    return NetworkReachability.NotReachable

{.pop.}
