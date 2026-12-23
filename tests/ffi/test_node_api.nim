{.used.}

import std/[options, tables]
import chronos, results, testutils/unittests
import brokers/broker_context
import
  logos_delivery,
  logos_delivery/waku/requests/node_state_requests,
  logos_delivery/waku/discovery/plugin/service_discovery_accessor,
  logos_delivery/waku/waku_archive,
  logos_delivery/waku/rln/rln_plugin,
  library/logos_delivery_api/node_api {.all.},
  ./ffi_nimmain_stub,
  tests/testlib/[broker_state, wakunodeconf]

proc archiveNodeConf(plugin = false, storeSync = false): NodeAppConf =
  var kernel = defaultTestWakuNodeConf()
  kernel.store = Opt.some(true)
  kernel.storeSync = storeSync
  kernel.storeMessageDbUrl = "sqlite://:memory:"
  if plugin:
    kernel.enableKadDiscovery = Opt.some(true)
    kernel.pluginKadDiscovery = Opt.some(true)
  return testNodeConf(kernel)

proc buildArchiveNode(
    plugin = false, storeSync = false
): Future[LogosDelivery] {.async.} =
  let delivery = (
    await LogosDelivery.new(archiveNodeConf(plugin = plugin, storeSync = storeSync))
  ).valueOr:
    raiseAssert error
  return delivery

suite "FFI node API destroyNode":
  asyncTest "destroyNode closes a never-started node with store sync and archive":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let delivery = await buildArchiveNode(plugin = true, storeSync = true)
      defer:
        await noCancel delivery.destroyNode()

      # Probe listener on the same broker scope verifies teardownFFIEventScope drops it.
      var probeHits = 0
      MessageSentEvent.listen(
        ctx,
        proc(ev: MessageSentEvent) {.async: (raises: []).} =
          inc probeHits
        ,
      ).isOkOr:
        raiseAssert error
      MessageSentEvent.emit(
        ctx, MessageSentEvent(messageHash: "before", anonymized: false)
      )
      check probeHits == 1

      delivery.registerFFIEventListeners().isOkOr:
        raiseAssert error
      # Seed the threadvar table to verify destroyNode removes REST entries.
      discard delivery.restOf()
      require not delivery.waku.node.wakuArchive.isNil()

      (await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())).isOkOr:
        raiseAssert "archive query before destroy: " & $error
      check:
        nodeStateProvided(ctx) == @[true, true, true, true, true, true]
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isSome()
        SetServiceDiscoveryPlugin.getCurrentProvider(ctx).isSome()
        ClearServiceDiscoveryPlugin.getCurrentProviderNoArgs(ctx).isSome()
        $delivery.waku.brokerCtx in restServices

      await delivery.destroyNode()

      MessageSentEvent.emit(
        ctx, MessageSentEvent(messageHash: "after", anonymized: false)
      )
      let closedQuery =
        await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())
      check:
        probeHits == 1
        closedQuery.isErr()
        delivery.lifecycleState == LifecycleState.Closed
        nodeStateProvided(ctx) == @[false, false, false, false, false, false]
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isNone()
        SetServiceDiscoveryPlugin.getCurrentProvider(ctx).isNone()
        ClearServiceDiscoveryPlugin.getCurrentProviderNoArgs(ctx).isNone()
        $delivery.waku.brokerCtx notin restServices

  asyncTest "destroyNode closes the archive driver after start and stop":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let delivery = await buildArchiveNode()
      defer:
        await noCancel delivery.destroyNode()
      delivery.registerFFIEventListeners().isOkOr:
        raiseAssert error
      require not delivery.waku.node.wakuArchive.isNil()

      (await delivery.start()).isOkOr:
        raiseAssert "start: " & error
      (await delivery.stopNode()).isOkOr:
        raiseAssert "stopNode: " & error

      # Stopping keeps the archive open and discovery requirements alive for restart.
      # It must not allocate a REST table entry when REST was never started.
      (await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())).isOkOr:
        raiseAssert "archive query after stop: " & $error
      check:
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isSome()
        $delivery.waku.brokerCtx notin restServices

      await delivery.destroyNode()

      let closedQuery =
        await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())
      check:
        closedQuery.isErr()
        delivery.lifecycleState == LifecycleState.Closed
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isNone()

  asyncTest "destroyNode stops a running node and closes its archive driver":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let delivery = await buildArchiveNode()
      defer:
        await noCancel delivery.destroyNode()
      delivery.registerFFIEventListeners().isOkOr:
        raiseAssert error
      require not delivery.waku.node.wakuArchive.isNil()

      (await delivery.start()).isOkOr:
        raiseAssert "start: " & error
      # Seed the threadvar table to verify destroyNode removes REST entries.
      discard delivery.restOf()
      check:
        delivery.isRunning()
        $delivery.waku.brokerCtx in restServices

      await delivery.destroyNode()

      let closedQuery =
        await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())
      check:
        not delivery.isRunning()
        closedQuery.isErr()
        delivery.lifecycleState == LifecycleState.Closed
        nodeStateProvided(ctx) == @[false, false, false, false, false, false]
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isNone()
        $delivery.waku.brokerCtx notin restServices

  asyncTest "cancelled destroyNode still drops REST state, FFI listeners, and providers":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let delivery = await buildArchiveNode(plugin = true)
      defer:
        if not delivery.waku.node.wakuArchive.isNil():
          (await noCancel delivery.waku.node.wakuArchive.close()).isOkOr:
            raiseAssert "defer archive close: " & error
      var probeHits = 0
      MessageSentEvent.listen(
        ctx,
        proc(ev: MessageSentEvent) {.async: (raises: []).} =
          inc probeHits
        ,
      ).isOkOr:
        raiseAssert error
      MessageSentEvent.emit(
        ctx, MessageSentEvent(messageHash: "before", anonymized: false)
      )
      check probeHits == 1

      delivery.registerFFIEventListeners().isOkOr:
        raiseAssert error
      discard delivery.restOf()

      let stopEntered = newAsyncEvent()
      let blockStop = newFuture[void]("block-rln-stop")
      delivery.waku.node.rlnPlugin = Opt.some(
        RlnPlugin(
          name: "hanging-stop",
          stop: proc(): Future[void] {.async.} =
            stopEntered.fire()
            await blockStop
          ,
        )
      )

      let destroyFut = delivery.destroyNode()
      await stopEntered.wait()
      await destroyFut.cancelAndWait()

      MessageSentEvent.emit(
        ctx, MessageSentEvent(messageHash: "after", anonymized: false)
      )
      check:
        destroyFut.cancelled()
        probeHits == 1
        delivery.lifecycleState == LifecycleState.Closed
        $delivery.waku.brokerCtx notin restServices
        nodeStateProvided(ctx) == @[false, false, false, false, false, false]
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isNone()
        SetServiceDiscoveryPlugin.getCurrentProvider(ctx).isNone()
        ClearServiceDiscoveryPlugin.getCurrentProviderNoArgs(ctx).isNone()
