## Counts log lines in a test.

import std/[sequtils, strutils]
import chronicles

type LogCounter* = ref object
  count*: int
  restore: proc() {.gcsafe, raises: [].}

proc countLogs*(texts: varargs[string]): LogCounter =
  ## Counts the lines that contain each of `texts`, until `stop`.
  let wanted = @texts
  let counter = LogCounter()
  let writer = defaultChroniclesStream.outputs[0].writer
  defaultChroniclesStream.outputs[0].writer = proc(
      level: LogLevel, message: LogOutputStr
  ) {.gcsafe, raises: [].} =
    if wanted.allIt(it in message):
      counter.count.inc()
    writer(level, message)
  counter.restore = proc() {.gcsafe, raises: [].} =
    defaultChroniclesStream.outputs[0].writer = writer
  return counter

proc stop*(counter: LogCounter) =
  counter.restore()
