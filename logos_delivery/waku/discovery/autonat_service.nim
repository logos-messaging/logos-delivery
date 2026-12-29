{.push raises: [].}

import std/[sequtils, sets, tables], results
import
  chronos,
  chronicles,
  libp2p/[
    address_manager, connmanager, multiaddress, multicodec, peerid, peerstore, switch,
    wire,
  ],
  libp2p/crypto/crypto,
  libp2p/muxers/muxer,
  libp2p/protocols/connectivity/autonat/[client, service, types],
  libp2p/protocols/connectivity/autonatv2/client as autonatv2_client,
  libp2p/protocols/connectivity/autonatv2/service as autonatv2_service,
  libp2p/protocols/connectivity/autonatv2/types as autonatv2_types,
  libp2p/protocols/connectivity/autonatv2/utils as autonatv2_utils,
  libp2p/protocols/connectivity/relay/relay,
  libp2p/stream/connection,
  libp2p/utils/future
import ../net/net_config

logScope:
  topics = "waku autonat"

const
  AutonatCheckInterval = chronos.seconds(30)
  V1Quorum = 3 ## The last answers of AutoNAT v1, which must all be the same.
  MaxV2PeersAsked = 3 ## The AutoNAT v2 peers that check an address at the same time.
  V2Quorum = 2 ## The AutoNAT v2 peers that must give the same answer.
  V2StopGrace = chronos.seconds(5)
    ## A dial-back makes a peer ineligible until its connection closes.
    ## AutoNAT v2 stops only when it has too few eligible peers for all this time.
  DialBackCloseTimeout = chronos.seconds(1)
    ## The time that a peer gets to close its dial-back connection after its answer.
  DefaultNoResultDelay = 3 * AutonatCheckInterval
    ## AutoNAT v1 needs three answers, and a dial-back that fails can take 15 s.
    ## So a node behind a NAT can get its first result 75 s after its start.

type
  V1Vote = object ## An answer of AutoNAT v1.
    group: string ## The IP group of the peer that gave it.
    selected: HashSet[PeerId]
      ## The peers of this group that `AutonatService` selected since then.

  WakuAutonatClient = ref object of AutonatClient
    ## An AutoNAT v1 client that asks only the peers that can give a correct answer.
    ## The peers on one public IP address have one vote in each check.
    votes: seq[V1Vote] ## One vote for each of the last groups that answered.

  WakuAutonatV2Client = ref object of AutonatV2Client
    ## An AutoNAT v2 client that asks several peers and needs two equal answers.
    switch: Switch
    v2Rng: crypto.Rng ## The base type has a private field with the name `rng`.
    pendingUnreachable: HashSet[MultiAddress]
      ## The confirmed addresses whose last check failed.

  DualAutonatService* = ref object of Service
    ## Uses AutoNAT v1, and also AutoNAT v2 while two outbound peers support it.
    ## The peers on one public IP address count as one peer.
    ## A result of AutoNAT v2 has priority over all results of AutoNAT v1.
    autonatService*: AutonatService
    v1Client: WakuAutonatClient
    autonatV2Service: AutonatV2Service
    reachabilityObservers*: ReachabilityObservers
      ## The subscribers of each result that is not `Unknown`.
    v1Reachability: NetworkReachability
    v1Confidence: Opt[float]
    v2Reachability: NetworkReachability
    v2ClientMounted: bool
    v2Running: bool
    v2StopGrace: Duration
    peersChanged: AsyncEvent
    syncFut: Future[void] ## The last start or stop of AutoNAT v2.
    keepsV2Results: bool
      ## AutoNAT v2 stopped, and its results stay until AutoNAT v1 has one.
    tcpMapper: AddressMapper ## Announces the TCP address that AutoNAT v1 found.
    noResultDelay: Duration ## The time from a start to `noResultNotice`.
    noResultNotice: Future[void]
    connectHandler: ConnEventHandler
    disconnectHandler: ConnEventHandler
    switch: Switch
    started: bool
    stopping: bool

proc allConnections(switch: Switch, peerId: PeerId): seq[RawConn] =
  return switch.connManager.getConnections(peerId).valueOr(@[]).mapIt(it.connection)

proc isQuic(connection: RawConn): bool =
  let localAddr = connection.localAddr.valueOr:
    return false
  return localAddr.isQuicAddress()

proc tcpPort(address: MultiAddress): Opt[MultiAddress] =
  ## The `/tcp/PORT` part of the address.
  return address.getPart(multiCodec("tcp")).optValue()

proc usesListenPort(switch: Switch, connection: RawConn): bool =
  ## True for a TCP connection whose local port is also a listen port of this node.
  let localAddr = connection.localAddr.valueOr:
    return false
  let port = localAddr.tcpPort()
  return port.isSome() and switch.peerInfo.listenAddrs.anyIt(it.tcpPort() == port)

proc remotePublicIp(connection: RawConn): Opt[IpAddress] =
  let remoteAddr = connection.observedAddr.valueOr:
    return Opt.none(IpAddress)
  return remoteAddr.publicIp()

proc isInLocalNetwork(switch: Switch, peerId: PeerId): bool =
  ## A peer on the same side of the NAT can give a false answer in two ways.
  ## It can dial this node although the NAT stops the peers on the Internet.
  ## Without NAT loopback, it cannot dial this node although those peers can.
  ## A dial-back can come from a private address, for example through a port of Docker.
  ## So only the connections that this node dialed show where the peer is.
  # TODO: workaround until nim-libp2p `AutonatV2Verifier` skips a peer of this kind.
  # All the peers of a node that listens only on loopback are on loopback too.
  if switch.peerInfo.listenAddrs.len > 0 and
      switch.peerInfo.listenAddrs.allIt(it.isLoopbackMA()):
    return false
  return switch.allConnections(peerId).anyIt(
      it.dir == Direction.Out and it.remotePublicIp().isNone()
    )

proc peerIpGroup(switch: Switch, peerId: PeerId): string =
  ## The peers of one group have one vote, because one host can have many peer IDs.
  ## A group is one public IPv4 address or one public IPv6 /56, as in `AddressManager`.
  ## A peer without a public IP address has its own vote.
  ## Only a node that listens only on loopback asks such a peer.
  let ownGroup = "peer/" & $peerId
  let muxer = switch.connManager.selectMuxer(peerId, Direction.Out)
  if muxer.isNil():
    return ownGroup
  let remoteIp = muxer.connection.remotePublicIp().valueOr:
    return ownGroup
  case remoteIp.family
  of IpAddressFamily.IPv4:
    return "ip4/" & $remoteIp.address_v4
  of IpAddressFamily.IPv6:
    return "ip6/" & $remoteIp.address_v6[0 .. 6]

proc hasVoted(self: WakuAutonatClient, group: string, pid: PeerId): bool =
  ## True when a peer of `group` already gave an answer in the present check.
  ## `AutonatService` selects each peer one time in a check.
  ## Thus, a peer that it selects again after the vote is in a new check.
  for vote in self.votes.mitems:
    if vote.group == group:
      return not vote.selected.containsOrIncl(pid)
  return false

proc addVote(self: WakuAutonatClient, group: string, pid: PeerId) =
  ## A check ends after `V1Quorum` answers, so an older vote is not from this check.
  self.votes.keepItIf(it.group != group)
  self.votes.add(V1Vote(group: group, selected: [pid].toHashSet()))
  if self.votes.len > V1Quorum:
    self.votes.delete(0)

method dialMe*(
    self: WakuAutonatClient,
    switch: Switch,
    pid: PeerId,
    addrs: seq[MultiAddress] = newSeq[MultiAddress](),
): Future[MultiAddress] {.
    async: (raises: [AutonatError, AutonatUnreachableError, CancelledError])
.} =
  ## The NAT lets a peer dial back through the port of a connection that is open.
  ## Such a dial-back does not show that other peers can dial this node.
  ## A relayed peer does not know the IP address of this node.
  ## `AutonatService` counts the error as no answer, and asks the next peer.
  # TODO: workaround until the fleet supports AutoNAT v2 and AutoNAT v1 is removed.
  let connections = switch.allConnections(pid)
  if connections.anyIt(it.isRelayed() or it.isQuic() or switch.usesListenPort(it)):
    raise newException(AutonatError, "An open connection makes the answer unreliable")
  if switch.isInLocalNetwork(pid):
    raise newException(AutonatError, "The peer has no public IP address")
  let group = switch.peerIpGroup(pid)
  if self.hasVoted(group, pid):
    raise newException(AutonatError, "A peer with the same IP address already answered")
  try:
    let dialedAddr = await procCall AutonatClient(self).dialMe(switch, pid, addrs)
    self.addVote(group, pid)
    return dialedAddr
  except AutonatUnreachableError as e:
    self.addVote(group, pid)
    raise e

proc outboundV2Peers(switch: Switch): seq[PeerId] =
  ## The connected peers that this node dialed and that support AutoNAT v2.
  ## A relayed peer does not know the IP address of this node, so it does not count.
  ## A peer in the local network does not count either.
  return switch.connectedPeers(Direction.Out).filterIt(
      $AutonatV2Codec.DialRequest in switch.peerStore[ProtoBook][it] and
        not switch.isInLocalNetwork(it) and
        not switch.allConnections(it).anyIt(it.isRelayed())
    )

proc eligibleV2Peers(switch: Switch): seq[PeerId] =
  ## A peer that dialed this node has a path to it, so its answer proves nothing.
  return switch.outboundV2Peers().filterIt(not switch.hasIncomingConn(it))

proc canVerify(switch: Switch, peerId: PeerId, testAddrs: seq[MultiAddress]): bool =
  ## The NAT lets a peer dial back to the local port of a connection that is open.
  ## Such a dial-back does not show that other peers can dial this node.
  ## A QUIC connection uses the QUIC listen port, and TCP can use the TCP listen port.
  # TODO: workaround until nim-libp2p `AutonatV2Verifier` skips a peer of this kind.
  let hasQuic = testAddrs.anyIt(it.isQuicAddress())
  let hasTcp = testAddrs.anyIt(it.tcpPort().isSome())
  return not switch.allConnections(peerId).anyIt(
    (hasQuic and it.isQuic()) or (hasTcp and switch.usesListenPort(it))
  )

proc new(T: type WakuAutonatV2Client, rng: crypto.Rng): T =
  let client = autonatv2_client.new(WakuAutonatV2Client, rng)
  client.v2Rng = rng
  return client

proc setSwitch(self: WakuAutonatV2Client, switch: Switch) =
  ## Call this before the first request, because `setup` keeps only the dialer.
  self.switch = switch

proc selectPeers(
    self: WakuAutonatV2Client, pid: PeerId, testAddrs: seq[MultiAddress]
): seq[PeerId] =
  ## Selects random groups, and then one peer of each selected group.
  ## So a host does not get more votes when it has more peer IDs.
  ## `pid` is the peer of its group, when that group is one of them.
  var peersOfGroup: Table[string, seq[PeerId]]
  for peerId in self.switch.eligibleV2Peers():
    if self.switch.canVerify(peerId, testAddrs):
      peersOfGroup.mgetOrPut(self.switch.peerIpGroup(peerId)).add(peerId)
  var groups = toSeq(peersOfGroup.values)
  self.v2Rng.shuffle(groups)
  # Each dial-back takes an incoming slot, and a different peer can take one too.
  let freeSlots = self.switch.connManager.availableSlots(Direction.In) - 1
  groups.setLen(min(groups.len, clamp(freeSlots, 0, MaxV2PeersAsked)))
  return groups.mapIt(
    if pid in it:
      pid
    else:
      self.v2Rng.pickOne(it).get(pid)
  )

proc askPeer(
    self: WakuAutonatV2Client, peerId: PeerId, testAddrs: seq[MultiAddress]
): Future[AutonatV2Response] {.async: (raises: [CancelledError]).} =
  ## A request that fails gives the answer `Unknown`.
  try:
    return await procCall AutonatV2Client(self).sendDialRequest(peerId, testAddrs)
  except LPError as e:
    debug "AutoNAT v2 request failed", peerId = peerId, error = e.msg
    return AutonatV2Response(reachability: NetworkReachability.Unknown)

proc askForQuorum(
    self: WakuAutonatV2Client, peers: seq[PeerId], testAddrs: seq[MultiAddress]
): Future[AutonatV2Response] {.async: (raises: [CancelledError]).} =
  ## Returns the first answer that `V2Quorum` peers give, or `Unknown`.
  ## A failed dial-back takes 15 s and the verifier waits 30 s for all of this.
  ## Thus, the requests run at the same time.
  var pending = peers.mapIt(self.askPeer(it, testAddrs))
  try:
    var answers: array[NetworkReachability, int]
    while pending.len > 0:
      let answered = await race(pending[0], pending[1 .. ^1])
      pending.keepItIf(it != answered)
      let response = await answered
      let reachability = response.reachability
      answers[reachability].inc()
      if reachability != NetworkReachability.Unknown and
          answers[reachability] == V2Quorum:
        return response
    return AutonatV2Response(reachability: NetworkReachability.Unknown)
  finally:
    for fut in pending:
      await noCancel fut.cancelAndWait()

proc waitForDialBackClose(
    switch: Switch, peers: seq[PeerId]
) {.async: (raises: [CancelledError]).} =
  ## A peer closes its dial-back connection after its answer.
  ## Until then, it is a peer that dialed this node, and it cannot verify an address.
  let dialBacks = peers
    .mapIt(switch.connManager.selectMuxer(it, Direction.In))
    .filterIt(not it.isNil())
    .mapIt(it.connection.join())
  try:
    await dialBacks.allFuturesWaitOrTimeout(DialBackCloseTimeout)
  finally:
    for fut in dialBacks:
      if not fut.finished():
        fut.cancelSoon()

proc needTwoFailures(
    self: WakuAutonatV2Client, address: MultiAddress, response: AutonatV2Response
): AutonatV2Response =
  ## A confirmed address becomes unreachable when two checks in a row fail.
  ## The first of them gives the answer `Unknown`, and the address keeps its state.
  # TODO: workaround until nim-libp2p `AddressManager` needs two failed checks for this.
  case response.reachability
  of NetworkReachability.Unknown:
    return response
  of NetworkReachability.Reachable:
    self.pendingUnreachable.excl(address)
    return response
  of NetworkReachability.NotReachable:
    let confirmed = self.switch.addressManager.confirmedAddrs().toHashSet()
    self.pendingUnreachable = self.pendingUnreachable * confirmed
    if address in confirmed and not self.pendingUnreachable.containsOrIncl(address):
      debug "AutoNAT v2 checks a confirmed address again after a failure",
        address = address
      return AutonatV2Response(reachability: NetworkReachability.Unknown)
    self.pendingUnreachable.excl(address)
    return response

method sendDialRequest*(
    self: WakuAutonatV2Client, pid: PeerId, testAddrs: seq[MultiAddress]
): Future[AutonatV2Response] {.
    async: (raises: [AutonatV2Error, CancelledError, DialFailedError, LPStreamError])
.} =
  ## One peer can give a false answer, so two different peers must agree.
  ## The verifier counts the error as no answer, and the address keeps its state.
  # TODO: workaround until nim-libp2p `AddressManager` compares the answers of peers.
  let peers = self.selectPeers(pid, testAddrs)
  if peers.len < V2Quorum:
    raise newException(AutonatV2Error, "Not enough eligible AutoNAT v2 peers")
  let response = await self.askForQuorum(peers, testAddrs)
  await self.switch.waitForDialBackClose(peers)
  # The verifier always asks about one address.
  if testAddrs.len != 1:
    return response
  return self.needTwoFailures(testAddrs[0], response)

proc getAutonatService(rng: crypto.Rng, v1Client: WakuAutonatClient): AutonatService =
  ## AutonatService request other peers to dial us back
  ## flagging us as Reachable or NotReachable.
  ## minConfidence is used as threshold to determine the state.
  ## If maxQueueSize > numPeersToAsk past samples are considered
  ## in the calculation.
  ## With fewer groups than `V1Quorum`, the answers of more than one check decide.
  return AutonatService.new(
    autonatClient = v1Client,
    rng = rng,
    scheduleInterval = Opt.some(AutonatCheckInterval),
    askNewConnectedPeers = false,
    numPeersToAsk = V1Quorum,
    maxQueueSize = V1Quorum,
    minConfidence = 0.7,
  )

proc getAutonatV2Service(rng: crypto.Rng): AutonatV2Service =
  ## AutoNAT v2 asks a peer to dial back one address, and has a state for each address.
  return AutonatV2Service.new(
    rng,
    WakuAutonatV2Client.new(rng),
    AutonatV2ServiceConfig.new(
      scheduleInterval = Opt.some(AutonatCheckInterval),
      enableAddressMapper = true,
      enableDialableCandidates = true,
    ),
  )

proc notify(
    self: DualAutonatService, reachability: NetworkReachability, confidence: Opt[float]
) {.async: (raises: [CancelledError]).} =
  debug "Peer reachability status",
    networkReachability = reachability, confidence = confidence
  await self.reachabilityObservers.notify(reachability, confidence)

proc dropV2Results(
    self: DualAutonatService, switch: Switch
) {.async: (raises: [CancelledError]).} =
  ## AutoNAT v1 decides now, so no address keeps a result of AutoNAT v2.
  self.keepsV2Results = false
  for candidate in switch.addressManager.candidates():
    switch.addressManager.update(candidate.address, AddrState.Unverified)
  await switch.peerInfo.update()

proc v1StatusHandler(
    self: DualAutonatService, reachability: NetworkReachability, confidence: Opt[float]
) {.async: (raises: [CancelledError]).} =
  if self.stopping or confidence.isNone() or reachability == NetworkReachability.Unknown:
    return
  self.v1Reachability = reachability
  self.v1Confidence = confidence
  if self.keepsV2Results:
    await self.dropV2Results(self.switch)
  if not self.stopping and self.v2Reachability == NetworkReachability.Unknown:
    await self.notify(reachability, confidence)

proc v2StatusHandler(
    self: DualAutonatService, reachability: NetworkReachability
) {.async: (raises: [CancelledError]).} =
  ## AutoNAT v2 reports no confidence.
  if self.stopping:
    return
  self.v2Reachability = reachability
  if reachability != NetworkReachability.Unknown:
    await self.notify(reachability, Opt.none(float))
  elif self.v1Reachability != NetworkReachability.Unknown:
    await self.notify(self.v1Reachability, self.v1Confidence)

proc withExternalTcp(
    self: DualAutonatService, addrs: seq[MultiAddress]
): seq[MultiAddress] =
  ## AutoNAT v1 decides for the TCP address until AutoNAT v2 has a result for it.
  ## The mapper of `AutonatService` marks each address of AutoNAT v1 as a guess.
  ## While AutoNAT v2 runs, libp2p announces a guess only after a peer confirms it.
  ## With no announced address, this node gets false answers from AutoNAT v1 peers.
  ## The QUIC address stays a guess, because peers dial it before the TCP address.
  ## With a closed port, each of these dials takes 3 s.
  # TODO: workaround until the fleet supports AutoNAT v2 and AutoNAT v1 is removed.
  if self.v1Reachability != NetworkReachability.Reachable:
    return addrs
  return addrs.mapIt(
    if it.isPublicMA() or it.isQuicAddress():
      it
    else:
      self.switch.addressManager.externalAddrFor(it)
  )

proc new(
    T: type DualAutonatService,
    autonatService: AutonatService,
    autonatV2Service: AutonatV2Service,
    noResultDelay = DefaultNoResultDelay,
    v2StopGrace = V2StopGrace,
    v1Client: WakuAutonatClient = nil,
): T =
  ## The node logs one notice when AutoNAT has no result `noResultDelay` after a start.
  let self = T(
    autonatService: autonatService,
    v1Client: v1Client,
    autonatV2Service: autonatV2Service,
    noResultDelay: noResultDelay,
    v2StopGrace: v2StopGrace,
    peersChanged: newAsyncEvent(),
    reachabilityObservers: ReachabilityObservers.new(),
  )
  self.tcpMapper = proc(
      addrs: seq[MultiAddress]
  ): Future[seq[MultiAddress]] {.async: (raises: [CancelledError]).} =
    return self.withExternalTcp(addrs)
  discard autonatService.reachabilityObservers.add(
    proc(
        reachability: NetworkReachability,
        confidence: Opt[float],
        dialBackAddr: Opt[MultiAddress],
    ) {.async: (raises: [CancelledError]).} =
      await self.v1StatusHandler(reachability, confidence)
  )
  discard autonatV2Service.reachabilityObservers.add(
    proc(
        reachability: NetworkReachability,
        confidence: Opt[float],
        dialBackAddr: Opt[MultiAddress],
    ) {.async: (raises: [CancelledError]).} =
      await self.v2StatusHandler(reachability)
  )
  return self

proc new*(
    T: type DualAutonatService,
    rng: crypto.Rng,
    noResultDelay = DefaultNoResultDelay,
    v2StopGrace = V2StopGrace,
): T =
  let v1Client = WakuAutonatClient.new()
  return T.new(
    getAutonatService(rng, v1Client),
    getAutonatV2Service(rng),
    noResultDelay,
    v2StopGrace,
    v1Client,
  )

proc hasEnoughV2Peers(switch: Switch): bool =
  ## With AutoNAT v2, the node announces a guess only after two peers confirm it.
  ## With fewer eligible peers, that would hide the QUIC address that AutoNAT v1 finds.
  return
    switch.eligibleV2Peers().mapIt(switch.peerIpGroup(it)).toHashSet().len >= V2Quorum

proc hasOutboundV2Peers(switch: Switch): bool =
  return
    switch.outboundV2Peers().mapIt(switch.peerIpGroup(it)).toHashSet().len >= V2Quorum

proc startV2(
    self: DualAutonatService, switch: Switch
): Future[bool] {.async: (raises: [CancelledError]).} =
  self.v2Running = true
  self.keepsV2Results = false
  try:
    await self.autonatV2Service.start(switch)
    return true
  except LPError as e:
    self.v2Running = false
    warn "Could not start AutoNAT v2", error = e.msg
    return false

proc stopV2(
    self: DualAutonatService, switch: Switch
) {.async: (raises: [CancelledError]).} =
  ## AutoNAT v1 decides again, but it can have no result yet.
  ## Then a confirmed public address stays announced until AutoNAT v1 has one.
  await self.autonatV2Service.stop(switch)
  self.v2Running = false
  if self.v1Reachability == NetworkReachability.Unknown:
    self.keepsV2Results = true
  else:
    await self.dropV2Results(switch)
  await self.v2StatusHandler(NetworkReachability.Unknown)

proc waitForV2Recovery(
    self: DualAutonatService, switch: Switch
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## Waits up to `v2StopGrace` when inbound connections hide outbound v2 peers.
  ## Returns false immediately if outbound v2 peers themselves drop below quorum.
  let deadline = Moment.now() + self.v2StopGrace
  while self.started and not hasEnoughV2Peers(switch) and hasOutboundV2Peers(switch):
    let remaining = deadline - Moment.now()
    if remaining <= ZeroDuration:
      return false
    self.peersChanged.clear()
    if hasEnoughV2Peers(switch):
      return true
    if not hasOutboundV2Peers(switch):
      return false
    let changed = self.peersChanged.wait()
    if not await changed.withTimeout(remaining):
      return hasEnoughV2Peers(switch)
  return self.started and hasEnoughV2Peers(switch)

proc syncV2(
    self: DualAutonatService, switch: Switch
) {.async: (raises: [CancelledError]).} =
  ## Starts or stops AutoNAT v2 until its state agrees with the connected peers.
  # The switch can be in a loop over the event handlers that a start or a stop changes.
  await stepsAsync(1)
  while self.started and hasEnoughV2Peers(switch) != self.v2Running:
    if self.v2Running:
      if await self.waitForV2Recovery(switch):
        continue
      if not self.started:
        return
      await self.stopV2(switch)
    else:
      if not await self.startV2(switch):
        break

proc scheduleSync(self: DualAutonatService, switch: Switch) =
  ## Call this when a connection changes or when the protocols of a peer change.
  self.peersChanged.fire()
  let isSyncing = not self.syncFut.isNil() and not self.syncFut.finished()
  if self.started and not isSyncing and hasEnoughV2Peers(switch) != self.v2Running:
    self.syncFut = self.syncV2(switch)

proc mountV2Client(
    self: DualAutonatService, switch: Switch
) {.async: (raises: [CancelledError, LPError]).} =
  ## The client and the `ProtoBook` handler stay in the switch until the node ends.
  let client = self.autonatV2Service.client
  if client of WakuAutonatV2Client:
    WakuAutonatV2Client(client).setSwitch(switch)
  # A switch that runs accepts only a protocol that started.
  await client.start()
  switch.mount(client)
  switch.peerStore[ProtoBook].addHandler(
    proc(peerId: PeerId) {.gcsafe, raises: [].} =
      self.scheduleSync(switch)
  )
  self.v2ClientMounted = true

proc reportNoResult(
    self: DualAutonatService, switch: Switch
) {.async: (raises: [CancelledError]).} =
  await sleepAsync(self.noResultDelay)
  let outboundPeers = switch.connectedPeers(Direction.Out).len
  if outboundPeers == 0 or
      self.reachabilityObservers.lastReachability != NetworkReachability.Unknown:
    return
  notice "AutoNAT has no result yet, so this node does not know if peers can dial it. " &
    "AutoNAT asks only the peers that have a public IP address. AutoNAT v1 asks no " &
    "peer that has a QUIC connection. AutoNAT v2 needs peers on 4 different IP " &
    "addresses to find an address that is not configured. Connect this node to more " &
    "public peers. If peers can dial it, set its public address, for example with " &
    "--nat=extip:<IP>.",
    outboundPeers = outboundPeers, autonatV2Peers = switch.outboundV2Peers().len

method start*(
    self: DualAutonatService, switch: Switch
) {.async: (raises: [CancelledError, LPError]).} =
  if self.started:
    return
  self.started = true
  self.stopping = false
  self.switch = switch
  # An address gets the source of the first mapper that returns it.
  # So this mapper must come before the one that `AutonatService` adds.
  switch.addressManager.addMapper(self.tcpMapper, AddrSource.Listen)
  self.connectHandler = proc(
      peerId: PeerId, event: ConnEvent
  ) {.async: (raises: [CancelledError]).} =
    self.scheduleSync(switch)
  switch.addConnEventHandler(self.connectHandler, ConnEventKind.Connected)
  self.disconnectHandler = proc(
      peerId: PeerId, event: ConnEvent
  ) {.async: (raises: [CancelledError]).} =
    self.scheduleSync(switch)
  switch.addConnEventHandler(self.disconnectHandler, ConnEventKind.Disconnected)
  var isComplete = false
  defer:
    # A start that fails or is cancelled must not block the next start.
    if not isComplete:
      await noCancel self.stop(switch)
  if not self.v2ClientMounted:
    await self.mountV2Client(switch)
  await self.autonatService.start(switch)
  isComplete = true
  self.noResultNotice = self.reportNoResult(switch)
  self.scheduleSync(switch)

method stop*(
    self: DualAutonatService, switch: Switch
) {.async: (raises: [CancelledError]).} =
  ## A second stop does nothing, so a cancelled one still does all these steps.
  if not self.started:
    return
  self.started = false
  self.stopping = true
  defer:
    self.stopping = false
  switch.addressManager.removeMapper(self.tcpMapper)
  switch.removeConnEventHandler(self.connectHandler, ConnEventKind.Connected)
  switch.removeConnEventHandler(self.disconnectHandler, ConnEventKind.Disconnected)
  if not self.noResultNotice.isNil():
    await noCancel (move self.noResultNotice).cancelAndWait()
  if not self.syncFut.isNil():
    await noCancel (move self.syncFut).cancelAndWait()
  if self.v2Running:
    self.v2Running = false
    await noCancel self.autonatV2Service.stop(switch)
  if not self.v1Client.isNil():
    self.v1Client.votes.setLen(0)
  let client = self.autonatV2Service.client
  if client of WakuAutonatV2Client:
    WakuAutonatV2Client(client).pendingUnreachable.clear()
  await noCancel self.autonatService.stop(switch)
  self.keepsV2Results = false
  self.v1Reachability = NetworkReachability.Unknown
  self.v1Confidence = Opt.none(float)
  self.v2Reachability = NetworkReachability.Unknown
  self.reachabilityObservers.reset()
