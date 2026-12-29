## Loopback nodes for the circuit relay tests.

import std/[importutils, sequtils, sets, times]
import
  chronos,
  results,
  testutils/unittests,
  libp2p/[multiaddress, peerid, switch],
  libp2p/protocols/protocol,
  libp2p/protocols/connectivity/autonat/types as autonat_types,
  libp2p/protocols/connectivity/relay/[messages, utils as relay_utils],
  libp2p/services/reachabilityobservers
import
  logos_delivery/conf/kernel_conf,
  logos_delivery/waku/[
    waku,
    waku_core/message/default_values,
    discovery/autonat_service,
    node/circuit_relay_client,
    node/reachability_service,
    node/relay_reservations,
    node/waku_node,
  ],
  ./[testasync, wakucore, wakunode]

privateAccess(Waku)
privateAccess(DualAutonatService)
privateAccess(ReachabilityService)
privateAccess(RelayReservations)

const
  EchoCodec = "/test/circuit-relay-echo/1.0.0"
  MaxEchoSize = 2 * DefaultMaxWakuMessageSize.int

type
  SetOptions* = proc(conf: var KernelConf) {.gcsafe, raises: [].}
  FalseAnswer* = proc(): seq[MultiAddress] {.gcsafe, raises: [].}

proc newLoopbackWaku*(
    externalAddress = false,
    relay = true,
    hop = true,
    client = false,
    setOptions: SetOptions = nil,
): Future[Waku] {.async.} =
  ## `hop` and `client` are the circuit relay roles of the node.
  var conf = defaultTestKernelConf()
  conf.protocolsConf.relay = relay
  conf.networkConf.discovery.rendezvous = Opt.some(false)
  conf.nodeConf.transport.address = parseIpAddress("127.0.0.1")
  conf.nodeConf.transport.circuitRelayHop.enabled = hop
  conf.nodeConf.transport.circuitRelayClient = Opt.some(client)
  if externalAddress:
    conf.nodeConf.transport.nat = parseNatStrategy("extip:127.0.0.1").get()
  if not setOptions.isNil():
    setOptions(conf)
  return (await Waku.new(conf)).valueOr:
    raiseAssert "Failed to create Waku: " & error

proc startNodes*(nodes: seq[Waku]) {.async.} =
  for node in nodes:
    (await node.start()).isOkOr:
      raiseAssert "Failed to start the node: " & error

proc stopNodes*(nodes: seq[Waku]) {.async.} =
  for node in nodes:
    (await node.stop()).isOkOr:
      raiseAssert "Failed to stop the node: " & error

proc peerId*(waku: Waku): PeerId =
  return waku.node.switch.peerInfo.peerId

proc newPeerId*(): PeerId =
  return PeerId.init(generateSecp256k1Key()).get()

proc address*(text: string): MultiAddress =
  return MultiAddress.init(text).get()

proc routeOver*(relay: PeerId, relayAddress: string): MultiAddress =
  return address(relayAddress & "/p2p/" & $relay & "/p2p-circuit")

proc routes*(relay: Waku): seq[MultiAddress] =
  ## The routes that `relay` gives with a reservation.
  return relay.node.switch.peerInfo.addrs.mapIt(relay.peerId().routeOver($it))

proc protocols*(waku: Waku): seq[string] =
  return waku.node.switch.peerInfo.protocols

proc connect*(dialer, responder: Waku) {.async.} =
  let listenAddrs = responder.node.switch.peerInfo.listenAddrs
  await dialer.node.switch.connect(responder.peerId(), listenAddrs)

proc connectThrough*(dialer, relay, responder: Waku) {.async.} =
  ## Connects to `responder` over a circuit of `relay`.
  let relayed = relay.peerId().routeOver($relay.node.switch.peerInfo.listenAddrs[0])
  await dialer.node.switch.connect(responder.peerId(), @[relayed])

proc reservations*(waku: Waku): RelayReservations =
  return waku.node.relayReservations

proc findRelayClient*(waku: Waku): CircuitRelayClient =
  for holder in waku.node.switch.ms.handlers:
    if holder.protocol of CircuitRelayClient:
      return CircuitRelayClient(holder.protocol)
  raiseAssert "CircuitRelayClient not mounted on switch"

proc notifyReachability*(waku: Waku, reachability: NetworkReachability) {.async.} =
  ## Reports `reachability` like AutoNAT v1 does when it has enough answers.
  let autonatV1 = waku.reachabilityService.autonatService.autonatService
  await autonatV1.reachabilityObservers.notify(reachability, Opt.some(1.0))

proc reserveOn*(client, relay: Waku) {.async.} =
  ## Gets a reservation like a node behind NAT does.
  await client.connect(relay)
  await client.notifyReachability(NetworkReachability.NotReachable)
  checkUntilTimeout:
    relay.peerId() in client.reservations.authorizedStopPeers

proc mountFalseRelay*(waku: Waku, answer: FalseAnswer) =
  ## Gives each peer a reservation with the addresses of `answer`.
  let proto = LPProtocol(codecs: @[relay_utils.RelayV2HopCodec])
  proto.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    let reservation =
      Reservation(expire: Opt.some(uint64(getTime().toUnix() + 3600)), addrs: answer())
    let response = HopMessage(
      msgType: Opt.some(HopMessageType.Status),
      status: Opt.some(StatusV2.Ok),
      reservation: Opt.some(reservation),
    )
    try:
      discard await stream.readLp(1024)
      await stream.writeLp(encode(response))
    except LPStreamError:
      discard
    finally:
      await stream.close()
  waku.node.switch.mount(proto)

proc mountEcho*(waku: Waku) =
  let proto = LPProtocol(codecs: @[EchoCodec])
  proto.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    try:
      let data = await stream.readLp(MaxEchoSize)
      await stream.writeLp(data)
    except LPStreamError:
      discard
    finally:
      await stream.close()
  waku.node.switch.mount(proto)

proc sendEcho*(
    dialer, responder: Waku, message: seq[byte]
): Future[seq[byte]] {.async.} =
  ## The answer of the echo protocol of `responder`.
  let stream = await dialer.node.switch.dial(responder.peerId(), EchoCodec)
  defer:
    await stream.close()
  await stream.writeLp(message)
  return await stream.readLp(MaxEchoSize)
