## The history service runs the Store queries of the history calls of the Messaging API.
{.push raises: [].}

import chronos, results
import
  logos_delivery/waku/waku,
  logos_delivery/waku/[waku_core, waku_store/common],
  logos_delivery/waku/api/store

type HistoryService* = ref object
  waku: Waku
  queryTimeout: Duration ## Per-RPC timeout for on-demand Store queries.
  activeQueries*: seq[FutureBase] ## In-flight Store RPCs cancelled by stop.
  stopEpoch*: uint64 ## Incremented on stop to fence restart ABA races.

proc new*(T: type HistoryService, waku: Waku, queryTimeout: Duration): T =
  return T(waku: waku, queryTimeout: queryTimeout)

proc cancelQueries*(self: HistoryService) {.async.} =
  ## Cancels the Store queries in progress and waits until they end.
  let pendingQueries = self.activeQueries
  self.activeQueries.setLen(0)
  for fut in pendingQueries:
    if not fut.finished():
      fut.cancelSoon()
  if pendingQueries.len > 0:
    await noCancel allFutures(pendingQueries)

proc query*(
    self: HistoryService,
    req: StoreQueryRequest,
    stopEpoch: uint64,
    shards: seq[PubsubTopic],
): Future[Result[StoreQueryResponse, string]] {.async.} =
  ## One Store query of a history call that read `stopEpoch` when it started.
  ## The query gives an error if the node stopped after that.
  if self.stopEpoch != stopEpoch:
    return err("node is not started")

  let rpcFut = self.waku.storeQueryToAny(req, self.queryTimeout, shards)
  self.activeQueries.add(rpcFut)
  defer:
    let idx = self.activeQueries.find(rpcFut)
    if idx >= 0:
      self.activeQueries.delete(idx)

  let respRes =
    try:
      await rpcFut
    except CancelledError as exc:
      if not rpcFut.finished():
        await noCancel rpcFut.cancelAndWait()
      if self.stopEpoch != stopEpoch:
        return err("node is not started")
      raise exc

  if self.stopEpoch != stopEpoch:
    return err("node is not started")
  let resp = respRes.valueOr:
    return err("store query failed: " & error)
  return ok(resp)
