{.used.}

import std/tables
import chronos, results, testutils/unittests
import brokers/broker_context
import
  logos_delivery,
  logos_delivery/waku/waku_archive,
  library/logos_delivery_api/node_api {.all.},
  ./ffi_nimmain_stub,
  tests/testlib/wakunodeconf

proc buildArchiveNode(): Future[LogosDelivery] {.async.} =
  var kernel = defaultTestWakuNodeConf()
  kernel.store = Opt.some(true)
  kernel.storeMessageDbUrl = "sqlite://:memory:"
  let delivery = (await LogosDelivery.new(testNodeConf(kernel))).valueOr:
    raiseAssert error
  return delivery

suite "FFI node API destroyNode":
  asyncTest "destroyNode closes a never-started node and drops FFI state":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let delivery = await buildArchiveNode()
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
      require not delivery.restOf().isNil()
      require not delivery.waku.node.wakuArchive.isNil()

      (await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())).isOkOr:
        raiseAssert "archive query before destroy: " & $error
      check $delivery.waku.brokerCtx in restServices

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
        $delivery.waku.brokerCtx notin restServices

  asyncTest "destroyNode closes the archive driver after start and stop":
    lockNewGlobalBrokerContext:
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

      # Stopping keeps the archive open for restart and skips allocating a REST entry.
      (await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())).isOkOr:
        raiseAssert "archive query after stop: " & $error
      check $delivery.waku.brokerCtx notin restServices

      await delivery.destroyNode()

      let closedQuery =
        await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())
      check:
        closedQuery.isErr()
        delivery.lifecycleState == LifecycleState.Closed
