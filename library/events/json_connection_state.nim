{.push raises: [].}

import std/json
import results
import ../../logos_delivery/api/types

proc availabilityJson(availability: SendAvailability | ReceiveAvailability): JsonNode =
  result = %*{"available": availability.available()}
  if availability.reason.isSome():
    result["reason"] = %($availability.reason.get())
  if availability.detail.len > 0:
    result["detail"] = %availability.detail

proc connectionStateJson*(
    status: ConnectionStatus, send: SendAvailability, receive: ReceiveAvailability
): JsonNode =
  ## The fields of `connection_status_change`. An absent `reason`, `detail`,
  ## `budget` or `resetsAt` has nothing to say.
  let sendJson = availabilityJson(send)
  if send.budget.isSome():
    let budget = send.budget.get()
    let budgetJson = %*{"limit": budget.limit, "remaining": budget.remaining}
    if budget.resetsAt.isSome():
      budgetJson["resetsAt"] = %budget.resetsAt.get()
    sendJson["budget"] = budgetJson
  return %*{
    "connectionStatus": $status, "send": sendJson, "receive": availabilityJson(receive)
  }

{.pop.}
