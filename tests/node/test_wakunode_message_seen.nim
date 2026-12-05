{.used.}

## A mix send completes when the sender gets its message back from the network.
## It also completes when a mix exit rejects the message as already seen.
## The relay, lightpush and mix nodes are real.

import std/sequtils
import chronos, testutils/unittests, results, brokers/broker_context, metrics
import libp2p/[peerid, peerinfo, switch]
import libp2p_mix/mix_protocol
import
  logos_delivery/waku/[waku, waku_core, waku_node, waku_lightpush],
  logos_delivery/waku/node/subscription_manager,
  logos_delivery/waku/node/waku_node/relay,
  logos_delivery/waku/waku_archive,
  logos_delivery/waku/api/publish,
  logos_delivery/waku/waku_core/metric_labels,
  logos_delivery/api/types,
  logos_delivery/api/conf/modes,
  logos_delivery/api/events/kernel_events,
  logos_delivery/messaging/messaging_metrics,
  logos_delivery/messaging/delivery_service/send_service/[send_service, delivery_task]
import ../testlib/[futures, testasync, wakucore, wakunode, mix_size_network]

proc newTask(id: string): DeliveryTask =
  ## A task with the message `id` on the default shard.
  let msg = fakeWakuMessage(payload = id, contentTopic = "/message-seen/1/probe/proto")
  return DeliveryTask(
    pubsubTopic: DefaultPubsubTopic,
    msg: msg,
    msgHash: computeMessageHash(DefaultPubsubTopic, msg),
    state: DeliveryState.Entry,
  )

proc dropReplies(exit: WakuNode) =
  ## The exit publishes each message and never replies.
  ## A NAT in front of the sender that drops the reply does the same.
  let publish = exit.wakuLightPush.pushHandler
  exit.wakuLightPush.pushHandler = proc(
      peerId: PeerId, pubsubTopic: PubsubTopic, message: WakuMessage
  ): Future[WakuLightPushResult] {.async.} =
    let published = await publish(peerId, pubsubTopic, message)
    await newFuture[void]("a reply that the exit never sends")
    return published

type StallingArchiveDriver = ref object of ArchiveDriver
  ## Each write to the archive waits until `finish` completes.
  finish: Future[void]

method put(
    driver: StallingArchiveDriver,
    messageHash: WakuMessageHash,
    pubsubTopic: PubsubTopic,
    message: WakuMessage,
): Future[ArchiveDriverResult[bool]] {.async.} =
  await driver.finish
  return ok(true)

suite "Sent messages that come back from the network":
  asyncTest "a mix send whose reply is lost completes when its message comes back":
    let net = await startMixNodes()
    defer:
      await net.stop(@[])
    net.exit.dropReplies()
    let waku = await net.startMixSender()
    defer:
      discard await waku.stop()
    waku.node.subscriptionManager.subscribeShard(DefaultPubsubTopic).expect("subscribe")
    checkUntilTimeout:
      waku.node.hasMeshPeer(DefaultPubsubTopic, net.exit.peerInfo.peerId)
    let service = newSendService(waku, AnonymityLevel.Required)
    defer:
      await service.stopSendService()
    let task = newTask("lost-reply")
    let seenBefore = logos_delivery_mix_send_attempts.value(
      [enumLabel(MixAttemptResult.SeenOnNetwork)]
    )

    check service.enqueue(task).isOk()

    checkUntilTimeout:
      task.state == DeliveryState.SuccessfullyPropagated
    check:
      task.seenOnNetwork
      task.propagatedAnonymously
      waku.node.wakuMix.surbCredsLen() == 0
      # A `SeenOnNetwork` attempt ended when the message came back, not at its time limit.
      logos_delivery_mix_send_attempts.value(
        [enumLabel(MixAttemptResult.SeenOnNetwork)]
      ) == seenBefore + 1

  asyncTest "a slow archive write does not delay MessageSeenEvent":
    ## `MessageSeenEvent` comes before the archive write ends.
    ## A `Preferred` send takes the plain path after `MixWindow` (10 s).
    ## So a slow archive write must not delay the event.
    var receiver: WakuNode
    lockNewGlobalBrokerContext:
      receiver = newTestWakuNode(generateSecp256k1Key())
    let publisher = newTestWakuNode(generateSecp256k1Key())
    let nodes = @[receiver, publisher]
    for node in nodes:
      (await node.mountRelay()).expect("mount relay")
      await node.start()
    defer:
      await allFutures(nodes.mapIt(it.stop()))
    let archive = StallingArchiveDriver(finish: newFuture[void]("archive write"))
    receiver.wakuArchive = WakuArchive.new(driver = archive).expect("archive")
    proc handle(topic: PubsubTopic, message: WakuMessage) {.async.} =
      discard

    for node in nodes:
      node.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), handle).expect(
        "subscribe"
      )
    await receiver.switch.connect(
      publisher.peerInfo.peerId, publisher.peerInfo.listenAddrs
    )
    checkUntilTimeout:
      publisher.hasMeshPeer(DefaultPubsubTopic, receiver.peerInfo.peerId)
    let seen = newFuture[void]("seen")
    let listener = MessageSeenEvent
      .listen(
        receiver.brokerCtx,
        proc(event: MessageSeenEvent) {.async: (raises: []).} =
          if not seen.finished():
            seen.complete()
        ,
      )
      .expect("listen")
    defer:
      await MessageSeenEvent.dropListener(receiver.brokerCtx, listener)

    let published =
      await publisher.publish(Opt.some(DefaultPubsubTopic), fakeWakuMessage())

    check:
      published.isOk()
      await seen.withTimeout(FUTURE_TIMEOUT_MEDIUM)
    archive.finish.complete()

  asyncTest "a stop during a mix attempt ends its publish":
    ## A stop that cancels `publishUntilSeenOnNetwork` also cancels its publish.
    ## A publish that continues keeps its SURB credentials until its time limit.
    let net = await startMixNodes()
    defer:
      await net.stop(@[])
    net.exit.dropReplies()
    let waku = await net.startMixSender()
    defer:
      discard await waku.stop()
    # The message does not come back, so the attempt waits for the reply.
    waku.node.subscriptionManager.unsubscribeShard(DefaultPubsubTopic).expect(
      "unsubscribe"
    )
    let service = newSendService(waku, AnonymityLevel.Required)
    let task = newTask("stop-in-attempt")
    check service.enqueue(task).isOk()
    checkUntilTimeout:
      waku.node.wakuMix.surbCredsLen() == 1

    await service.stopSendService()

    check:
      waku.node.wakuMix.surbCredsLen() == 0
      task.state == DeliveryState.NextRoundRetry

  asyncTest "a mix send completes when the exit has already seen the message":
    let net = await startMixNodes()
    defer:
      await net.stop(@[])
    let waku = await net.startMixSender()
    defer:
      discard await waku.stop()
    # The message does not come back, so only the reply of the exit completes the send.
    waku.node.subscriptionManager.unsubscribeShard(DefaultPubsubTopic).expect(
      "unsubscribe"
    )
    let task = newTask("exit-duplicate")
    let seenBefore = logos_delivery_mix_send_attempts.value(
      [enumLabel(MixAttemptResult.SeenOnNetwork)]
    )
    # A first publish over mix spreads the message through relay to each node.
    # So the exit of the next attempt rejects the message as already seen.
    let published =
      await waku.lightpushPublishToAny(task.pubsubTopic, task.msg, mixify = true)
    check published.isOk()
    let service = newSendService(waku, AnonymityLevel.Required)
    defer:
      await service.stopSendService()

    check service.enqueue(task).isOk()

    checkUntilTimeout:
      task.state == DeliveryState.SuccessfullyPropagated
    check:
      task.seenOnNetwork
      task.propagatedAnonymously
      logos_delivery_mix_send_attempts.value(
        [enumLabel(MixAttemptResult.SeenOnNetwork)]
      ) == seenBefore + 1
