## Counts log lines in a test.

import std/strutils
import chronicles

type LogCounter* = ref object
  count*: int
  restore: proc() {.gcsafe, raises: [].}

proc countLogs*(text: string): LogCounter =
  ## Counts the lines that contain `text`, until `stop`.
  let counter = LogCounter()
  let writer = defaultChroniclesStream.outputs[0].writer
  defaultChroniclesStream.outputs[0].writer = proc(
      level: LogLevel, message: LogOutputStr
  ) {.gcsafe, raises: [].} =
    if text in message:
      counter.count.inc()
    writer(level, message)
  counter.restore = proc() {.gcsafe, raises: [].} =
    defaultChroniclesStream.outputs[0].writer = writer
  return counter

proc stop*(counter: LogCounter) =
  counter.restore()
