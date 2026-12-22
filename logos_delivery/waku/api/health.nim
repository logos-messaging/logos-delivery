## Waku layer API — health / connectivity.
{.push raises: [].}

import results, chronos

import logos_delivery/waku/waku
import
  logos_delivery/waku/[
    node/health_monitor,
    node/health_monitor/mix_readiness,
    node/health_monitor/online_monitor,
    node/health_monitor/protocol_health,
  ]

export mix_readiness, protocol_health

proc isOnline*(self: Waku): Future[Result[bool, string]] {.async.} =
  try:
    return ok(self.healthMonitor.onlineMonitor.amIOnline())
  except CatchableError as e:
    return err(e.msg)

proc getConnectionStatus*(
    self: Waku
): Future[Result[ConnectionStatus, string]] {.async.} =
  ## The status `EventConnectionStatusChange` last reported, or would report
  ## now. `Disconnected` while the node is not started.
  if self.healthMonitor.isNil():
    return err("health monitor is not initialized")
  try:
    return ok(self.healthMonitor.getSyncNodeHealthReport().connectionStatus)
  except CatchableError as e:
    return err(e.msg)

proc getConnectionState*(
    self: Waku
): Future[Result[ConnectionState, string]] {.async.} =
  ## What `EventConnectionStatusChange` last reported, or would report now, with
  ## the budget of now. Nothing is available while the node is not started.
  if self.healthMonitor.isNil():
    return err("health monitor is not initialized")
  try:
    return ok(self.healthMonitor.getConnection())
  except CatchableError as e:
    return err(e.msg)

proc setSendBudgetProvider*(self: Waku, provider: SendBudgetProvider) =
  ## Lets an upper layer report the budget of its sends; call before start.
  if self.healthMonitor.isNil():
    return
  self.healthMonitor.sendBudget = provider

proc notifyRateLimitChange*(self: Waku) =
  ## Call when the budget of the sends runs out or comes back.
  if not self.healthMonitor.isNil():
    self.healthMonitor.notifyRateLimitChange()

proc setConnectionStatusAdjuster*(self: Waku, adjuster: ConnectionStatusAdjuster) =
  ## Lets an upper layer tighten the connection status; call before start.
  if self.healthMonitor.isNil():
    return
  self.healthMonitor.adjustConnectionStatus = adjuster

proc mixUnusable*(self: Waku): MixUnusable =
  ## Why mix cannot carry any message of this node now, or `None`.
  return self.node.mixUnusable()

func reportedProtocolHealth*(self: Waku, protocol: WakuProtocol): ProtocolHealth =
  ## The record the health monitor stored for `protocol` on its last pass.
  ## The last `EventProtocolHealthChange` for `protocol` carried the same
  ## status. Before the first pass the status is `NOT_MOUNTED`.
  if self.healthMonitor.isNil():
    return ProtocolHealth.init(protocol)
  return self.healthMonitor.reportedProtocolHealth(protocol)
