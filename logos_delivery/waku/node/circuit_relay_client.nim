{.push raises: [].}

## The circuit-relay v2 client of a node.
## With it, a node dials a peer through a relay.
## A node behind NAT also gets its reservations and its relayed connections with it.

import
  std/[sequtils, sets],
  chronos,
  chronicles,
  results,
  libp2p/[multiaddress, muxers/muxer, peerid, peerstore, switch, wire],
  libp2p/protocols/protocol,
  libp2p/protocols/connectivity/relay/[client, messages, utils as relay_utils],
  libp2p/stream/connection
import ../net/[net_config, relay_route], ./prefixed_stream

logScope:
  topics = "waku circuit relay"

const
  MaxClientInboundStop* = 128
    ## The STOP streams that a node accepts from all its relays together.
  MaxClientInboundStopPerPeer* = 32
  DefaultStopHandshakeTimeout = chronos.seconds(10)
  MaxDnsHostnameLen = 253
    ## RFC 1035 maximum hostname length, since MultiAddress caps only at 1024 bytes.
  MaxRelayReservationAddrs* = 8
    ## Caps addresses kept per relay so one hop cannot overflow MaxIdentifyAddrs (64).

type
  RelayStopAuthorizer* = proc(peerId: PeerId): bool {.gcsafe, raises: [].}

  CircuitRelayClient* = ref object of RelayClient
    allowInboundStop*: RelayStopAuthorizer
      ## Says which peers can open a STOP stream.
      ## Nil refuses all of them.
    stopHandshakeTimeout*: chronos.Duration

# TODO: workaround until nim-libp2p skips deletesReservation() on RelayClient.
# RelayClient inherits Relay.start(), spawning a reaper that zeros the hop server gauge.
# Then drop these start/stop overrides and let RelayClient inherit LPProtocol lifecycle.
method start*(self: CircuitRelayClient) {.async: (raises: [CancelledError]).} =
  await procCall LPProtocol(self).start()

method stop*(self: CircuitRelayClient) {.async: (raises: []).} =
  await procCall LPProtocol(self).stop()

# TODO: workaround until nim-libp2p gates reservations and drops v1 STOP in RelayClient.
# Advertise only v2 STOP, bound STOP readLp, and reset refused STOP streams.
# Then drop this handler wrapper and keep only stream limits or an upstream policy hook.
proc new*(T: typedesc[CircuitRelayClient]): T =
  let self = client.new(T)
  self.stopHandshakeTimeout = DefaultStopHandshakeTimeout
  self.codecs = @[relay_utils.RelayV2StopCodec]
  self.setStreamLimits(
    maxIncomingStreamsTotal = MaxClientInboundStop,
    maxIncomingStreamsPerPeer = MaxClientInboundStopPerPeer,
  )
  let innerHandler = self.handler
  self.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    if self.allowInboundStop.isNil() or not self.allowInboundStop(stream.peerId):
      debug "Refusing an inbound circuit-relay STOP stream",
        peerId = shortLog(stream.peerId)
      await stream.reset()
      return
    let rawStop =
      try:
        await stream.readLp(self.msgSize).wait(self.stopHandshakeTimeout)
      except AsyncTimeoutError:
        debug "Circuit-relay STOP handshake timed out", peerId = shortLog(stream.peerId)
        await stream.reset()
        return
      except LPStreamError as e:
        trace "Circuit-relay STOP handshake read failed",
          peerId = shortLog(stream.peerId), error = e.msg
        await stream.reset()
        return
    if self.allowInboundStop.isNil() or not self.allowInboundStop(stream.peerId):
      debug "Refusing an inbound circuit-relay STOP stream after handshake read",
        peerId = shortLog(stream.peerId)
      await stream.reset()
      return
    let replayStream = PrefixedStream.new(stream, encodePrefixedLp(rawStop))
    await innerHandler(replayStream, proto)
  return self

proc hasPublicRemote(stream: Stream): bool =
  let remoteAddr = stream.observedAddr.valueOr:
    return false
  return remoteAddr.publicIp().isSome()

# TODO: workaround until nim-libp2p `RelayClient.toRsvp` checks the addresses.
# The filter keeps only dialable direct addresses of the relay that fit `/p2p-circuit`.
# From a relay on a public IP address, it keeps only public unicast addresses and DNS.
# A private address would send the peers that dial it to a host in their own network.
# An answer that keeps no address becomes a refusal.
# `AutoRelayService` would hold an empty reservation until it expires.
# After the libp2p change, `DeliveryDialer` gives the stream to `RelayClient` as it is.
proc newReservationStream*(stream: Stream, relayId: PeerId): Stream =
  ## The stream of a reservation request to `relayId`.
  let isPublicRelay = stream.hasPublicRemote()

  proc isUsable(address: MultiAddress): bool =
    let (peerId, relayAddress) = address.parseFullAddress().valueOr:
      return false
    if peerId != relayId or address.isCircuitRelayMA():
      return false
    if not relayAddress.isDirectAddress() or not relayAddress.isDialableTransport():
      return false
    if DNS.matchPartial(relayAddress):
      let hostPart = relayAddress[0].valueOr:
        return false
      let hostBytes = hostPart.protoArgument().valueOr:
        return false
      if hostBytes.len == 0 or hostBytes.len > MaxDnsHostnameLen:
        return false
    if isPublicRelay and not relayAddress.isPublicRelayAddress():
      return false
    # AutoRelayService appends `/p2p-circuit` with `.tryGet()`.
    if MultiAddress.init($address & "/p2p-circuit").isErr():
      return false
    return true

  proc keepUsableAddresses(answer: seq[byte]): seq[byte] {.gcsafe, raises: [].} =
    var message = HopMessage.decode(answer).valueOr:
      return answer
    var reservation = message.reservation.valueOr:
      return answer
    var kept: seq[MultiAddress]
    var seen: HashSet[string]
    for address in reservation.addrs:
      if not address.isUsable():
        continue
      if not seen.containsOrIncl($address):
        kept.add(address)
        if kept.len == MaxRelayReservationAddrs:
          break
    reservation.addrs = kept
    if reservation.addrs.len > 0:
      message.reservation = Opt.some(reservation)
    else:
      debug "Refusing a reservation that has no usable address of its relay",
        relayId = shortLog(relayId)
      message.reservation = Opt.none(Reservation)
      message.status = Opt.some(StatusV2.ReservationRefused)
    return message.encode()

  return PrefixedStream.new(stream, @[], onFirstMessage = keepUsableAddresses)

proc isConnectedHopPeer*(switch: Switch, peerId: PeerId): bool =
  ## True for a peer that this node dialed and that advertises the hop protocol.
  if relay_utils.RelayV2HopCodec notin switch.peerStore[ProtoBook][peerId]:
    return false
  return switch.connManager.getConnections(peerId).valueOr(@[]).anyIt(
      it.connection.transportDir == Direction.Out and not it.connection.closed()
    )

proc connectedHopRelays*(switch: Switch, routes: openArray[MultiAddress]): seq[PeerId] =
  ## The relays of `routes` that are connected hop peers, in their order.
  ## A relay supplies its routes, so a route can also name a peer that is no relay.
  return extractRelayPeerIds(routes).filterIt(switch.isConnectedHopPeer(it))

proc countInboundStops*(switch: Switch, peerId: PeerId): int =
  ## The STOP streams that `peerId` has open to this node.
  var count = 0
  for muxer in switch.connManager.getConnections(peerId).valueOr(@[]):
    count.inc(
      muxer.getStreams().countIt(
        it.protocol == relay_utils.RelayV2StopCodec and it.dir == Direction.In and
          not it.closed()
      )
    )
  return count

{.pop.}
