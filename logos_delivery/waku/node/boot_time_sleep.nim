## Sleep helper backed by a CLOCK_BOOTTIME timerfd on Linux and Android.
## Counts time spent in device suspend without waking the device early.
## Falls back to Chronos `sleepAsync` on non-Linux targets or timerfd errors.
{.push raises: [].}

import chronos

when defined(linux):
  import std/[oserrors, posix], chronicles, results

  logScope:
    topics = "waku node boottime"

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
      return err("could not create CLOCK_BOOTTIME timer: " & $osLastError())

    # A zero expiry disarms timerfd, so clamp non-positive durations to 1 ns.
    let ns = max(duration.nanoseconds, 1)
    var spec: Itimerspec
    spec.it_value.tv_sec = posix.Time(ns div 1_000_000_000)
    spec.it_value.tv_nsec = clong(ns mod 1_000_000_000)
    if timerfd_settime(fd, 0, addr spec, nil) != 0:
      let code = osLastError()
      discard posix.close(fd)
      return err("could not arm CLOCK_BOOTTIME timer: " & $code)
    return ok(fd)

  type Fired = Future[void].Raising([CancelledError])

  proc waitReadable(fd: AsyncFD): Result[Fired, string] =
    let fired = Fired.init("bootTimeSleep")
    proc onReadable(udata: pointer) {.gcsafe, raises: [].} =
      if fired.finished():
        return
      var expirations: uint64
      discard posix.read(cint(fd), addr expirations, sizeof(expirations))
      if not fired.finished():
        fired.complete()

    register2(fd).isOkOr:
      return err("could not register CLOCK_BOOTTIME timer: " & $error)
    addReader2(fd, onReadable).isOkOr:
      discard unregister2(fd)
      return err("could not watch CLOCK_BOOTTIME timer: " & $error)
    return ok(fired)

  proc bootTimeSleep*(duration: Duration) {.async: (raises: [CancelledError]).} =
    var timerFd = armBootTimer(duration).valueOr:
      debug "Boot-time sleep falling back to Chronos clock", error = error
      await sleepAsync(duration)
      return
    defer:
      if timerFd >= 0:
        discard posix.close(timerFd)

    let asyncFd = AsyncFD(timerFd)
    let fired = waitReadable(asyncFd).valueOr:
      discard posix.close(timerFd)
      timerFd = -1
      debug "Boot-time sleep falling back to Chronos clock", error = error
      await sleepAsync(duration)
      return
    defer:
      discard removeReader2(asyncFd)
      discard unregister2(asyncFd)

    await fired

else:
  proc bootTimeSleep*(duration: Duration) {.async: (raises: [CancelledError]).} =
    await sleepAsync(duration)
