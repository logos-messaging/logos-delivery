{.used.}

## Drives the real C ABI: `onNodeError` reaches a listener registered with
## `logosdelivery_add_event_listener` when the ip colocation limit is exceeded.
##
## Node A runs with `ipColocationLimit: 1` and a fixed node key. Nodes B and C
## dial A as static nodes from 127.0.0.1, so A prunes one of them and reports
## it through `onNodeError`.
##
## Requires the shared library (`make liblogosdelivery`, or the build of
## `make check-warnings`). Override its location with LIBLOGOSDELIVERY=<path>.
##
## Not registered in an aggregate -- it needs the shared library built first.
## Run:
##   make test tests/ffi/test_ffi_node_error_event.nim

import std/[atomics, dynlib, json, os, strutils]
import testutils/unittests
import libp2p/[crypto/crypto, crypto/secp, peerid]

const
  RetOk = 0
  NodeKeyA = "4f3edf983ac636a65a842ce7c78d9aa706d3b113bce9c46f30d7d21715b23b1d"
  TcpPortA = 61701
  LibSuffix =
    when defined(macosx):
      ".dylib"
    elif defined(windows):
      ".dll"
    else:
      ".so"

type
  FfiCallback = proc(callerRet: cint, msg: ptr cchar, len: csize_t, userData: pointer) {.
    cdecl, gcsafe, raises: []
  .}
  # Requests are CBOR maps of the call's parameters.
  CreateNodeFn = proc(
    reqCbor: ptr byte, reqCborLen: csize_t, cb: FfiCallback, userData: pointer
  ): pointer {.cdecl, gcsafe.}
  CtxFn = proc(
    ctx: pointer,
    cb: FfiCallback,
    userData: pointer,
    reqCbor: ptr byte,
    reqCborLen: csize_t,
  ): cint {.cdecl, gcsafe.}
  DestroyFn = proc(ctx: pointer): cint {.cdecl, gcsafe.}
  AddListenerFn = proc(
    ctx: pointer, eventName: cstring, cb: FfiCallback, userData: pointer
  ): uint64 {.cdecl, gcsafe.}

  Api = object
    createNode: CreateNodeFn
    startNode: CtxFn
    destroy: DestroyFn
    addListener: AddListenerFn

  Slot = object
    ## Callbacks fire on the library's threads, so nothing GC'd crosses them.
    done: Atomic[int]
    ret: Atomic[int]
    len: Atomic[int]
    buf: array[4096, char]

proc libPath(): string =
  let fromEnv = getEnv("LIBLOGOSDELIVERY")
  if fromEnv.len > 0:
    return fromEnv
  return getCurrentDir() / "build" / ("liblogosdelivery" & LibSuffix)

proc onDone(
    callerRet: cint, msg: ptr cchar, len: csize_t, userData: pointer
) {.cdecl, gcsafe, raises: [].} =
  let s = cast[ptr Slot](userData)
  if s.isNil():
    return
  let n = min(int(len), s.buf.len - 1)
  if n > 0 and not msg.isNil():
    copyMem(addr s.buf[0], msg, n)
  s.buf[n] = '\0'
  s.len.store(n)
  s.ret.store(int(callerRet))
  s.done.store(1)

proc arm(s: ptr Slot) =
  s.done.store(0)
  s.ret.store(-1)
  s.len.store(0)

proc awaitSlot(
    s: ptr Slot, timeoutMs = 60_000
): tuple[ok: bool, ret: int, msg: string] =
  var waited = 0
  while s.done.load() == 0 and waited < timeoutMs:
    sleep(20)
    waited += 20
  if s.done.load() == 0:
    return (false, -1, "timeout after " & $timeoutMs & "ms")
  let n = s.len.load()
  var m = newString(n)
  if n > 0:
    copyMem(addr m[0], addr s.buf[0], n)
  return (true, s.ret.load(), m)

proc need(lib: LibHandle, name: string): pointer =
  let p = lib.symAddr(name)
  if p.isNil():
    quit("missing symbol " & name & " in " & libPath(), 2)
  return p

proc loadApi(): Api =
  let lib = loadLib(libPath())
  if lib.isNil():
    quit("cannot load " & libPath(), 2)
  return Api(
    createNode: cast[CreateNodeFn](lib.need("logosdelivery_create_node")),
    startNode: cast[CtxFn](lib.need("logosdelivery_start_node")),
    destroy: cast[DestroyFn](lib.need("logosdelivery_destroy")),
    addListener: cast[AddListenerFn](lib.need("logosdelivery_add_event_listener")),
  )

proc nodeConfig(index: int, extra: JsonNode): string =
  let conf = %*{
    "mode": "Core",
    "relay": true,
    "tcp-port": TcpPortA + index,
    "discv5-discovery": false,
    "discv5-udp-port": TcpPortA + 100 + index,
    "dns-discovery": false,
    "peer-exchange": false,
    "rest": false,
    "local-storage-path": getTempDir() / ("node_error_event_" & $index),
  }
  for key, value in extra:
    conf[key] = value
  return $conf

proc cborText(text: string): seq[byte] =
  ## CBOR text string (major type 3), lengths up to 65535.
  var encoded: seq[byte]
  if text.len < 24:
    encoded = @[byte(0x60 + text.len)]
  elif text.len < 256:
    encoded = @[byte(0x78), byte(text.len)]
  else:
    encoded = @[byte(0x79), byte(text.len shr 8), byte(text.len and 0xff)]
  for c in text:
    encoded.add(byte(c))
  return encoded

proc jsonPayload(msg: string): string =
  ## Event payloads may arrive as a CBOR text string around the JSON.
  let start = msg.find('{')
  if start < 0:
    return msg
  return msg[start ..^ 1]

proc startCtx(api: Api, s: ptr Slot, config: string): pointer =
  var createReq = @[byte(0xA1)] & cborText("configJson") & cborText(config)
  var startReq = @[byte(0xA0)]
  arm(s)
  let ctx = api.createNode(addr createReq[0], csize_t(createReq.len), onDone, s)
  doAssert not ctx.isNil(), "create_node returned nil"
  let created = awaitSlot(s)
  doAssert created.ok and created.ret == RetOk, "create_node failed: " & created.msg
  arm(s)
  discard api.startNode(ctx, onDone, s, addr startReq[0], csize_t(startReq.len))
  let started = awaitSlot(s)
  doAssert started.ok and started.ret == RetOk, "start_node failed: " & started.msg
  return ctx

suite "FFI - onNodeError":
  test "exceeding the ip colocation limit reaches an onNodeError listener":
    let api = loadApi()
    let peerIdA =
      PeerId.init(PrivateKey.init(SkPrivateKey.init(NodeKeyA).tryGet())).tryGet()
    let addrA = "/ip4/127.0.0.1/tcp/" & $TcpPortA & "/p2p/" & $peerIdA

    let (slotA, slotB, slotC, events) =
      (createShared(Slot), createShared(Slot), createShared(Slot), createShared(Slot))
    defer:
      for s in [slotA, slotB, slotC, events]:
        freeShared(s)

    let ctxA = api.startCtx(
      slotA, nodeConfig(0, %*{"nodekey": NodeKeyA, "ipColocationLimit": 1})
    )
    arm(events)
    check api.addListener(ctxA, "onNodeError", onDone, events) > 0

    let ctxB = api.startCtx(slotB, nodeConfig(1, %*{"staticnode": [addrA]}))
    let ctxC = api.startCtx(slotC, nodeConfig(2, %*{"staticnode": [addrA]}))

    let received = awaitSlot(events)
    check:
      received.ok
      received.ret == RetOk
    let event = parseJson(jsonPayload(received.msg))
    check:
      event["eventType"].getStr() == "node_error"
      event["kind"].getStr() == "IpColocationLimitExceeded"
      event["details"]["ip"].getStr() == "127.0.0.1"
      event["details"]["colocationLimit"].getStr() == "1"
      event["details"]["prunedPeers"].getStr().len > 0

    for ctx in [ctxC, ctxB, ctxA]:
      check api.destroy(ctx) == RetOk
