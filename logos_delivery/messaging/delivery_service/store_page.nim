## The Store page request and the row checks that `queryHistory` and the backfill share.
## The Store client makes these checks first, apart from a row at the end time.
{.push raises: [].}

import results
import
  logos_delivery/api/types,
  logos_delivery/waku/[waku_core, common/paging, waku_store/common]

func storePageRequest*(
    pubsubTopic: PubsubTopic,
    contentTopic: ContentTopic,
    timeRange: TimeRange,
    cursor: Opt[WakuMessageHash],
    limit: uint64,
): StoreQueryRequest =
  ## One forward Store query for the messages of a topic in `timeRange`.
  ## With `cursor`, the Store gives the rows after the message that has this hash.
  return StoreQueryRequest(
    includeData: true,
    pubsubTopic: Opt.some(pubsubTopic),
    contentTopics: @[contentTopic],
    startTime: Opt.some(timeRange.startTime),
    endTime: Opt.some(timeRange.endTime), # exclusive on the wire
    paginationCursor: cursor,
    paginationForward: PagingDirection.FORWARD,
    paginationLimit: Opt.some(limit),
  )

func checkStoreRow*(
    row: WakuMessageKeyValue, timeRange: TimeRange, previous: Timestamp
): Result[WakuMessage, string] =
  ## Gives the message of a row of a page.
  ## The message is in `timeRange`, and its timestamp is not before `previous`.
  let message = row.message.valueOr:
    return err("store row without a message")
  if message.timestamp < timeRange.startTime or message.timestamp >= timeRange.endTime:
    return err("store row outside requested time range")
  if message.timestamp < previous:
    return err("store rows out of order")
  return ok(message)

func checkStorePage*(response: StoreQueryResponse): Result[void, string] =
  ## The next page starts after the cursor, so a page with a cursor has rows.
  if response.paginationCursor.isSome() and response.messages.len == 0:
    return err("store page is empty but claims more")
  return ok()
