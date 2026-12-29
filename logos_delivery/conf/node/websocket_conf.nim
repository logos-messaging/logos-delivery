## WebSocket transport: its port, and the TLS files for a secure one.

{.push raises: [].}

import std/net, results

export net, results

type WebSocketSecureConf* {.requiresInit.} = object
  keyPath*: string
  certPath*: string

type WebSocketConf* = object
  port*: Port
  secureConf*: Opt[WebSocketSecureConf] ## Unset: plain WebSocket.

{.pop.}
