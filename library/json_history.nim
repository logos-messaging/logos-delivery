## JSON form of the history replies of the C API.
import std/json
import results
import logos_delivery
from ./events/json_message_event import `%`

func encodeHistoryMessages*(messages: openArray[HistoryMessage]): JsonNode =
  var messagesNode = newJArray()
  for item in messages:
    messagesNode.add(
      %*{"messageHash": item.messageHash.to0xHex(), "message": %item.message}
    )
  return messagesNode

func encodeHistoryPage*(page: HistoryPage): string =
  var root = %*{"messages": encodeHistoryMessages(page.messages)}
  if page.cursor.isSome():
    root["cursor"] = %page.cursor.get().to0xHex()
  return $root
