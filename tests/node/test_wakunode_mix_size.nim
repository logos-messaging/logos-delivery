{.used.}

## The size limit of a mix send, against the real mix library.

import std/strutils, testutils/unittests, chronos, results
import
  logos_delivery/waku/[waku, waku_core, waku_node],
  logos_delivery/waku/node/waku_node/lightpush,
  logos_delivery/api/types,
  logos_delivery/api/conf/modes,
  logos_delivery/api/events/messaging_client_events,
  logos_delivery/messaging/delivery_service/send_service/
    [send_service, delivery_task, mix_processor],
  ../testlib/[testasync, wakucore, mix_size_network]

proc sizedTask(size: int): DeliveryTask =
  ## A task whose lightpush request over mix has `size` bytes.
  const contentTopic = "/mix-size/1/probe/proto"
  for n in 0 .. size:
    let msg = fakeWakuMessage(payload = newSeq[byte](n), contentTopic = contentTopic)
    if mixLightpushSize(DefaultPubsubTopic, msg).size == size:
      return DeliveryTask(
        pubsubTopic: DefaultPubsubTopic,
        msg: msg,
        msgHash: computeMessageHash(DefaultPubsubTopic, msg),
        state: DeliveryState.Entry,
      )
  raiseAssert "no payload gives a request of " & $size & " bytes"

suite "Waku Mix - the size of a mix send":
  asyncTest "the largest message that fits goes over mix, and one more byte is refused at send":
    let net = await startMixNodes()
    defer:
      await net.stop(@[])
    let waku = await net.startMixSender()
    defer:
      discard await waku.stop()

    var errors: seq[string]
    let listener = MessageErrorEvent
      .listen(
        waku.brokerCtx,
        proc(event: MessageErrorEvent) {.async: (raises: []).} =
          errors.add(event.error),
      )
      .expect("listen")
    defer:
      await MessageErrorEvent.dropListener(waku.brokerCtx, listener)
    let service = newSendService(waku, AnonymityLevel.Required)
    defer:
      await service.stopSendService()
    let limit = mixLightpushSize(DefaultPubsubTopic, fakeWakuMessage()).limit

    let tooLarge = sizedTask(limit + 1)
    let refused = service.enqueue(tooLarge)
    check refused.isErr()
    let error = refused.error
    check:
      error.kind == SendErrorKind.TooLarge
      error.desc.startsWith(MixTooLargeReason)
      tooLarge.tryCount == 0
      tooLarge.state == DeliveryState.Entry

    let fits = sizedTask(limit)
    let accepted = service.enqueue(fits)
    check:
      accepted.isOk()
      accepted.value == fits.msgHash
    checkUntilTimeout:
      fits.state == DeliveryState.SuccessfullyPropagated
    check:
      fits.state == DeliveryState.SuccessfullyPropagated
      fits.propagatedAnonymously
      errors.len == 0
