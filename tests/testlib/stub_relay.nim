## A switch that speaks the relay protocol with no GossipSub behind it.

import chronos, libp2p/switch, libp2p/protocols/protocol
import logos_delivery/waku/waku_relay/protocol, ./wakucore

proc newRelayStubSwitch*(): Switch =
  ## A bare switch with a stub of the relay protocol that keeps each stream open.
  let switch = newTestSwitch()
  let relayStub = LPProtocol(codecs: @[WakuRelayCodec])
  relayStub.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    await stream.join()
  switch.mount(relayStub)
  return switch

proc openRelayStream*(dialer, responder: Switch) {.async.} =
  ## Opens a relay stream on a new connection that `dialer` dials.
  let responderId = responder.peerInfo.peerId
  await dialer.connect(responderId, responder.peerInfo.addrs, reuseConnection = false)
  discard await dialer.dial(responderId, WakuRelayCodec)
