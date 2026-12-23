{.used.}

import std/[options, tables]
import chronos, results, testutils/unittests
import brokers/broker_context
import
  logos_delivery,
  logos_delivery/waku/requests/node_state_requests,
  logos_delivery/waku/discovery/plugin/service_discovery_accessor,
  logos_delivery/waku/waku_archive,
  library/logos_delivery_api/node_api {.all.},
  ./ffi_nimmain_stub,
  ../testlib/wakunodeconf

proc archiveNodeConf(plugin = false, storeSync = false): NodeAppConf =
  var kernel = defaultTestWakuNodeConf()
  kernel.store = Opt.some(true)
  kernel.storeSync = storeSync
  kernel.storeMessageDbUrl = "sqlite://:memory:"
  if plugin:
    kernel.enableKadDiscovery = Opt.some(true)
    kernel.pluginKadDiscovery = Opt.some(true)
  return testNodeConf(kernel)

proc nodeStateProvided(ctx: BrokerContext): seq[bool] =
  return @[
    GetNodeSwitch.getCurrentProviderNoArgs(ctx).isSome(),
    GetNodePeerManager.getCurrentProviderNoArgs(ctx).isSome(),
    GetNodeEnr.getCurrentProviderNoArgs(ctx).isSome(),
    GetNodeKey.getCurrentProviderNoArgs(ctx).isSome(),
    GetNodePeerInfo.getCurrentProviderNoArgs(ctx).isSome(),
    GetDynamicBootstrapNodes.getCurrentProviderNoArgs(ctx).isSome(),
  ]

suite "FFI node API destroyNode":
  asyncTest "destroyNode closes a never-started node with store sync and archive":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let delivery = (
        await LogosDelivery.new(archiveNodeConf(plugin = true, storeSync = true))
      ).valueOr:
        raiseAssert error
      defer:
        await delivery.destroyNode()
      delivery.registerFFIEventListeners().isOkOr:
        raiseAssert error
      discard delivery.restOf()
      require not delivery.waku.node.wakuArchive.isNil()

      let openQuery = await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())
      check:
        openQuery.isOk()
        nodeStateProvided(ctx) == @[true, true, true, true, true, true]
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isSome()
        SetServiceDiscoveryPlugin.getCurrentProvider(ctx).isSome()
        ClearServiceDiscoveryPlugin.getCurrentProviderNoArgs(ctx).isSome()
        $delivery.waku.brokerCtx in restServices

      await delivery.destroyNode()

      let closedQuery =
        await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())
      check:
        closedQuery.isErr()
        nodeStateProvided(ctx) == @[false, false, false, false, false, false]
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isNone()
        SetServiceDiscoveryPlugin.getCurrentProvider(ctx).isNone()
        ClearServiceDiscoveryPlugin.getCurrentProviderNoArgs(ctx).isNone()
        $delivery.waku.brokerCtx notin restServices

  asyncTest "destroyNode closes the archive driver after start and stop":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let delivery = (await LogosDelivery.new(archiveNodeConf())).valueOr:
        raiseAssert error
      defer:
        await delivery.destroyNode()
      delivery.registerFFIEventListeners().isOkOr:
        raiseAssert error
      require not delivery.waku.node.wakuArchive.isNil()

      (await delivery.start()).isOkOr:
        raiseAssert "start: " & error
      (await delivery.stopNode()).isOkOr:
        raiseAssert "stopNode: " & error

      # Stopping keeps the archive open and discovery requirements alive for restart.
      let stoppedQuery =
        await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())
      check:
        stoppedQuery.isOk()
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isSome()
        $delivery.waku.brokerCtx in restServices

      await delivery.destroyNode()

      let closedQuery =
        await delivery.waku.node.wakuArchive.findMessages(ArchiveQuery())
      check:
        closedQuery.isErr()
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isNone()
        $delivery.waku.brokerCtx notin restServices

  asyncTest "destroyNode stops a running node and closes its archive driver":
    lockNewGlobalBrokerContext:
      let ctx = globalBrokerContext()
      let delivery = (await LogosDelivery.new(archiveNodeConf())).valueOr:
        raiseAssert error
      defer:
        await delivery.destroyNode()
      delivery.registerFFIEventListeners().isOkOr:
        raiseAssert error
      require not delivery.waku.node.wakuArchive.isNil()

      (await delivery.start()).isOkOr:
        raiseAssert "start: " & error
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
        nodeStateProvided(ctx) == @[false, false, false, false, false, false]
        GetDiscoveryRequirements.getCurrentProviderNoArgs(ctx).isNone()
        $delivery.waku.brokerCtx notin restServices
