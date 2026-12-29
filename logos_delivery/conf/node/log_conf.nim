## This node's log level, format and destination.

{.push raises: [].}

import logos_delivery/waku/common/logging

export logging

type LogConf* = object
  level*: LogLevel = LogLevel.INFO
  format*: LogFormat = LogFormat.TEXT
  output*: string ## Empty: the process-wide destination.

{.pop.}
