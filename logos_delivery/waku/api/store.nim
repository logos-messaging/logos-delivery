## Waku layer API — store (historical query) operations.
{.push raises: [].}

import results, chronos

import logos_delivery/waku/waku
import
  logos_delivery/waku/
    [waku_core, node/waku_node, node/peer_manager, waku_store/common, waku_store/client]

export common, StoreResponseValidator

proc hasStorePeer*(self: Waku): bool =
  ## True if at least one store service peer is available to query.
  return self.node.peerManager.hasPeers(WakuStoreCodec)

proc storeQueryToAny*(
    self: Waku,
    request: StoreQueryRequest,
    timeout: Duration,
    shards: seq[PubsubTopic] = @[],
    requireMatchingShard = false,
    validateResponse: StoreResponseValidator = nil,
): Future[Result[StoreQueryResponse, string]] {.async.} =
  ## Runs a store query against any available store peer (retries across peers).
  ## `timeout` is the longest time of the query.
  ## `shards` are the shards of the query. The pubsub topic of the request is
  ## the default.
  ## With `requireMatchingShard` (`false` by default), refuses wrong-shard peers.
  ## With `validateResponse` (`nil` by default), invalid replies fail over.
  try:
    if self.node.wakuStoreClient.isNil():
      return err("wakuStoreClient is not mounted")

    let queryResponse = (
      await self.node.wakuStoreClient.queryToAny(
        request,
        shards = shards,
        timeout = timeout,
        requireMatchingShard = requireMatchingShard,
        validateResponse = validateResponse,
      )
    ).valueOr:
      return err($error)

    return ok(queryResponse)
  except CancelledError as e:
    raise e
  except CatchableError as e:
    return err(e.msg)

proc storeQuery*(
    self: Waku, request: StoreQueryRequest, peer: string, timeoutMs: int
): Future[Result[StoreQueryResponse, string]] {.async.} =
  ## Runs a store query against one store peer. `peer` is one fully qualified
  ## multiaddress, or several for the same peer separated by commas.
  try:
    if self.node.wakuStoreClient.isNil():
      return err("wakuStoreClient is not mounted")

    let remotePeer = parsePeerAddrList(peer).valueOr:
      return err("storeQuery failed to parse peer addr: " & $error)

    let queryFut = self.node.wakuStoreClient.query(request, remotePeer)
    if not await queryFut.withTimeout(timeoutMs.milliseconds):
      return err("storeQuery timed out")

    let queryResponse = queryFut.read().valueOr:
      return err("storeQuery failed: " & $error)

    return ok(queryResponse)
  except CatchableError as e:
    return err(e.msg)
