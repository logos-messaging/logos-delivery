{.used.}

## A node with kademlia on and `plugin-kad-discovery` unset picks the host at
## its first start: the plugin if one is registered and starts, in-process
## otherwise. The pick holds for the node's lifetime.

import std/atomics
import chronos, results, testutils/unittests
import brokers/broker_context
import logos_delivery
import
  logos_delivery/waku/api/events/discovery_events,
  logos_delivery/waku/requests/node_state_requests,
  logos_delivery/waku/discovery/external_service_discovery
import tests/testlib/wakunodeconf

var refuseStart: Atomic[bool]
var pluginRunning: Atomic[bool]
var stopCalls: Atomic[int]

proc setErr(errBuf: cstring, errBufLen: csize_t, msg: string) =
  let buf = cast[ptr UncheckedArray[char]](errBuf)
  let n = min(msg.len, errBufLen.int - 1)
  for i in 0 ..< n:
    buf[i] = msg[i]
  buf[n] = '\0'

proc stubStart(
    ctx: pointer, errBuf: cstring, errBufLen: csize_t
): cint {.cdecl, gcsafe, raises: [].} =
  if refuseStart.load():
    setErr(errBuf, errBufLen, "libp2p_module is not available")
    return LdDiscoError
  pluginRunning.store(true)
  LdDiscoOk

proc stubStop(
    ctx: pointer, errBuf: cstring, errBufLen: csize_t
): cint {.cdecl, gcsafe, raises: [].} =
  pluginRunning.store(false)
  discard stopCalls.fetchAdd(1)
  LdDiscoOk

proc emptyJson(outJson: ptr cstring) =
  let buf = cast[cstring](allocShared0(3))
  copyMem(buf, "[]".cstring, 2)
  outJson[] = buf

proc stubLookup(
    ctx: pointer,
    key: cstring,
    limit: int64,
    outJson: ptr cstring,
    errBuf: cstring,
    errBufLen: csize_t,
): cint {.cdecl, gcsafe, raises: [].} =
  emptyJson(outJson)
  LdDiscoOk

proc stubRandomLookup(
    ctx: pointer, outJson: ptr cstring, errBuf: cstring, errBufLen: csize_t
): cint {.cdecl, gcsafe, raises: [].} =
  emptyJson(outJson)
  LdDiscoOk

proc stubFreeString(ctx: pointer, s: cstring) {.cdecl, gcsafe, raises: [].} =
  if not s.isNil():
    deallocShared(s)

proc stubStartAdvertising(
    ctx: pointer,
    key: cstring,
    data: ptr UncheckedArray[uint8],
    dataLen: csize_t,
    record: ptr UncheckedArray[uint8],
    recordLen: csize_t,
    errBuf: cstring,
    errBufLen: csize_t,
): cint {.cdecl, gcsafe, raises: [].} =
  LdDiscoOk

proc stubKeyOp(
    ctx: pointer, key: cstring, errBuf: cstring, errBufLen: csize_t
): cint {.cdecl, gcsafe, raises: [].} =
  LdDiscoOk

proc stubPlugin(): ServiceDiscoveryPlugin =
  ServiceDiscoveryPlugin(
    abiVersion: LdDiscoAbiVersion,
    pluginCtx: nil,
    requestTimeoutMs: 2000,
    start: stubStart,
    stop: stubStop,
    lookup: stubLookup,
    randomLookup: stubRandomLookup,
    freeString: stubFreeString,
    startAdvertising: stubStartAdvertising,
    stopAdvertising: stubKeyOp,
    registerInterest: stubKeyOp,
    unregisterInterest: stubKeyOp,
  )

proc kadConf(pluginKad = Opt.none(bool)): LogosDeliveryNodeConf =
  var kernel = defaultTestWakuNodeConf()
  kernel.enableKadDiscovery = Opt.some(true)
  kernel.pluginKadDiscovery = pluginKad
  testNodeConf(kernel, EntryLayer.messaging)

proc install(ctx: BrokerContext) {.async.} =
  (await SetServiceDiscoveryPlugin.request(ctx, stubPlugin())).isOkOr:
    raiseAssert "install: " & error

suite "Kademlia host chosen at start":
  setup:
    refuseStart.store(false)
    pluginRunning.store(false)
    stopCalls.store(0)

  asyncTest "without a plugin, kademlia runs in-process":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let node = (await LogosDelivery.new(kadConf())).valueOr:
        raiseAssert error
      let req = GetDiscoveryRequirements.request(ctx).valueOr:
        raiseAssert error
      check:
        req.isExternalServiceDiscoveryProvided
        not req.isPluginRequired

      (await node.start()).isOkOr:
        raiseAssert "start: " & error
      check:
        node.waku.kadHost == KadHost.InProcess
        not node.waku.node.wakuKademlia.isNil()
        ServicePeersRequest.getCurrentProvider(ctx).isSome()
      (await node.stop()).isOkOr:
        raiseAssert error

  asyncTest "a registered plugin hosts kademlia across restarts":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let node = (await LogosDelivery.new(kadConf())).valueOr:
        raiseAssert error
      await install(ctx)

      (await node.start()).isOkOr:
        raiseAssert "start: " & error
      check:
        node.waku.kadHost == KadHost.Plugin
        node.waku.node.wakuKademlia.isNil()
        pluginRunning.load()

      (await node.stop()).isOkOr:
        raiseAssert error
      check not pluginRunning.load()
      (await node.start()).isOkOr:
        raiseAssert "restart: " & error
      check:
        node.waku.kadHost == KadHost.Plugin
        pluginRunning.load()
      (await node.stop()).isOkOr:
        raiseAssert error

  asyncTest "a plugin that fails to start leaves kademlia in-process":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let node = (await LogosDelivery.new(kadConf())).valueOr:
        raiseAssert error
      await install(ctx)
      refuseStart.store(true)

      (await node.start()).isOkOr:
        raiseAssert "start: " & error
      check:
        node.waku.kadHost == KadHost.InProcess
        not node.waku.node.wakuKademlia.isNil()
        node.waku.node.wakuKademlia.protocol.started
        ServicePeersRequest.getCurrentProvider(ctx).isSome()
        stopCalls.load() == 1
        node.waku.externalDiscovery.abandonedWorkerCount() == 0

      (await node.stop()).isOkOr:
        raiseAssert error
      refuseStart.store(false)
      (await node.start()).isOkOr:
        raiseAssert "restart: " & error
      check:
        node.waku.kadHost == KadHost.InProcess
        not pluginRunning.load()
      (await node.stop()).isOkOr:
        raiseAssert error

  asyncTest "a required plugin that fails to start fails the start":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let node = (await LogosDelivery.new(kadConf(Opt.some(true)))).valueOr:
        raiseAssert error
      let req = GetDiscoveryRequirements.request(ctx).valueOr:
        raiseAssert error
      check req.isPluginRequired
      await install(ctx)
      refuseStart.store(true)

      check (await node.start()).isErr()
      check node.waku.node.wakuKademlia.isNil()
