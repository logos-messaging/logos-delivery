## A sleep that counts the time the device is suspended. chronos timers run on
## a monotonic clock that stops in suspend, so on a phone a 180 s chronos sleep
## can last many minutes. On Linux and Android the sleep runs on a
## CLOCK_BOOTTIME timerfd. The timer does not wake the device: once it is due,
## it fires at the next wake. Other systems fall back to a chronos sleep.
{.push raises: [].}

import chronos

when defined(linux):
  import std/[oserrors, posix], chronicles, results

  const ClockBootTime = ClockId(7)
  var TfdNonBlock {.importc: "TFD_NONBLOCK", header: "<sys/timerfd.h>".}: cint
  var TfdCloExec {.importc: "TFD_CLOEXEC", header: "<sys/timerfd.h>".}: cint

  proc timerfd_create(
    clockId: ClockId, flags: cint
  ): cint {.importc, header: "<sys/timerfd.h>".}

  proc timerfd_settime(
    fd: cint, flags: cint, newValue: ptr Itimerspec, oldValue: ptr Itimerspec
  ): cint {.importc, header: "<sys/timerfd.h>".}

  proc armBootTimer(duration: Duration): Result[cint, string] =
    let fd = timerfd_create(ClockBootTime, TfdNonBlock or TfdCloExec)
    if fd < 0:
      return err("could not create a CLOCK_BOOTTIME timer: " & $osLastError())

    # A zero expiry disarms the timer, so the shortest sleep is 1 ns.
    let ns = max(duration.nanoseconds, 1)
    var spec: Itimerspec
    spec.it_value.tv_sec = posix.Time(ns div 1_000_000_000)
    spec.it_value.tv_nsec = clong(ns mod 1_000_000_000)
    if timerfd_settime(fd, 0, addr spec, nil) != 0:
      let code = osLastError()
      discard posix.close(fd)
      return err("could not arm the CLOCK_BOOTTIME timer: " & $code)
    return ok(fd)

  type Fired = Future[void].Raising([CancelledError])

  proc waitReadable(fd: AsyncFD): Result[Fired, string] =
    let fired = Fired.init("bootTimeSleep")
    proc onReadable(udata: pointer) {.gcsafe, raises: [].} =
      if not fired.finished():
        fired.complete()

    register2(fd).isOkOr:
      return err("could not register the timer: " & $error)
    addReader2(fd, onReadable).isOkOr:
      discard unregister2(fd)
      return err("could not watch the timer: " & $error)
    return ok(fired)

  proc bootTimeSleep*(duration: Duration) {.async: (raises: [CancelledError]).} =
    let fd = armBootTimer(duration).valueOr:
      debug "boot-time sleep falls back to the chronos clock", error = error
      await sleepAsync(duration)
      return
    defer:
      discard posix.close(fd)

    let fired = waitReadable(AsyncFD(fd)).valueOr:
      debug "boot-time sleep falls back to the chronos clock", error = error
      await sleepAsync(duration)
      return
    defer:
      discard removeReader2(AsyncFD(fd))
      discard unregister2(AsyncFD(fd))

    await fired

else:
  proc bootTimeSleep*(duration: Duration) {.async: (raises: [CancelledError]).} =
    await sleepAsync(duration)
