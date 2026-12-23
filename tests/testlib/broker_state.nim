## Shared broker provider inspection helpers for lifecycle tests.

import std/options
import brokers/broker_context
import logos_delivery/waku/requests/node_state_requests

proc nodeStateProvided*(ctx: BrokerContext): seq[bool] =
  ## Reports presence of the six node-state RequestBroker providers on `ctx`.
  return @[
    GetNodeSwitch.getCurrentProviderNoArgs(ctx).isSome(),
    GetNodePeerManager.getCurrentProviderNoArgs(ctx).isSome(),
    GetNodeEnr.getCurrentProviderNoArgs(ctx).isSome(),
    GetNodeKey.getCurrentProviderNoArgs(ctx).isSome(),
    GetNodePeerInfo.getCurrentProviderNoArgs(ctx).isSome(),
    GetDynamicBootstrapNodes.getCurrentProviderNoArgs(ctx).isSome(),
  ]
