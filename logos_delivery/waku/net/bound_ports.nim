{.push raises: [].}

import std/json

type BoundPorts* {.requiresInit.} = object
  ## The port each service bound. `Waku.start` and `RestService.start` set them.
  ## A value of 0 means that the service is not enabled or did not bind.
  ## `stop` keeps the values; a restart reuses `rest` and `metrics`.
  tcp*: uint16
  webSocket*: uint16
  quic*: uint16
  rest*: uint16
  discv5Udp*: uint16
  metrics*: uint16

proc init*(T: type BoundPorts): BoundPorts =
  return BoundPorts(
    tcp: 0'u16,
    webSocket: 0'u16,
    quic: 0'u16,
    rest: 0'u16,
    discv5Udp: 0'u16,
    metrics: 0'u16,
  )

proc `$`*(p: BoundPorts): string =
  return $(%*p)
