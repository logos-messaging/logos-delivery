{.used.}

## libp2p resolves peerInfo.addrs inside switch.start, before the mounted
## protocols start. These tests check that result and its copies (ENR, API).

import results
import std/[net, sequtils, strutils]
import testutils/unittests, chronos
import libp2p/[address_manager, multiaddress, switch, wire]
import libp2p/crypto/crypto as libp2pcrypto
import libp2p/protocols/protocol
import libp2p/stream/connection
import libp2p/services/natservice
import chronos/transports/osnet
import libp2p/services/nat/portmapper
import eth/p2p/discoveryv5/protocol as discv5_protocol
import ../logos_delivery/waku/discovery/waku_discv5
import eth/common/keys, eth/p2p/discoveryv5/enr
import stew/byteutils
import
  ../logos_delivery/waku/net/net_config,
  ../logos_delivery/waku/node/waku_node,
  ../logos_delivery/waku/waku,
  ../logos_delivery/waku/waku_enr
import ./testlib/[common, wakucore, wakunode]

const LoopbackIp = parseIpAddress("127.0.0.1")

const CircuitAddr =
  "/ip4/93.184.216.34/tcp/4001/p2p/" &
  "16Uiu2HAm7YEh2wwbYNvayrSQe2bdm1aL4FnhCLkvSNaScMxcgt4n/p2p-circuit"

type RecordingMapper = ref object of PortMapper
  grantIp: IpAddress
  grantPort: Port
  mappedInternal: seq[Port]

method map(
    self: RecordingMapper, internalPort: Port, externalPort: Port, proto: MapProto
): Future[LPResult[MappedPort]] {.async: (raises: [CancelledError]), gcsafe.} =
  self.mappedInternal.add(internalPort)
  return ok(MappedPort(externalIp: self.grantIp, externalPort: self.grantPort))

method unmap(
    self: RecordingMapper, externalPort: Port, proto: MapProto
): Future[LPResult[void]] {.async: (raises: [CancelledError]), gcsafe.} =
  return ok()

method close(self: RecordingMapper) {.async: (raises: []), gcsafe.} =
  discard

type UpdateBeforeBind = ref object of Service
  ## Calls peerInfo.update() before the transports bind, as libp2p's AutonatService
  ## does in production. The base mapper must drop port-0 entries in that update.

method start(
    self: UpdateBeforeBind, switch: Switch
) {.async: (raises: [CancelledError, LPError]).} =
  await switch.peerInfo.update()

method stop(
    self: UpdateBeforeBind, switch: Switch
) {.async: (raises: [CancelledError]).} =
  discard

proc recordPublished(node: WakuNode): ref seq[seq[MultiAddress]] =
  ## Gets each address list that the node copies, and then publishes in its ENR.
  let published = new(seq[seq[MultiAddress]])
  node.onCommittedAddresses = proc() {.gcsafe, raises: [].} =
    published[].add(node.announcedAddresses)
  return published

const PrivateInterfaceIp = static(parseIpAddress("192.168.9.9"))

proc privateInterfaceProvider(
    addrFamily: AddressFamily
): seq[InterfaceAddress] {.gcsafe, raises: [].} =
  ## A deterministic stand-in for the primary interface: a private IPv4.
  if addrFamily != AddressFamily.IPv4:
    return @[]
  @[InterfaceAddress.init(initTAddress(PrivateInterfaceIp, Port(0)), 24)]

type AddressProbe = ref object of LPProtocol
  ## Records peerInfo.addrs when the switch starts the mounted protocols.
  switch: Switch
  addrsAtStart: seq[MultiAddress]

method start(p: AddressProbe) {.async: (raises: [CancelledError]).} =
  p.addrsAtStart = p.switch.peerInfo.addrs
  p.started = true

procSuite "Announced addresses":
  asyncTest "the resolved base reaches peerInfo and the API projection":
    let node =
      newTestWakuNode(generateSecp256k1Key(), parseIpAddress("0.0.0.0"), Port(0))
    await node.start()
    check:
      node.announcedAddresses.len > 0
      node.announcedAddresses == node.switch.peerInfo.addrs
      node.announcedAddresses.allIt("/tcp/0" notin $it and "/udp/0/" notin $it)
      node.announcedAddresses.allIt("0.0.0.0" notin $it)
    await node.stop()

  asyncTest "a wildcard bind is resolved in peerInfo.addrs before the mounted protocols start":
    ## The helper rewrites 0.0.0.0 to loopback when quic is on, so quic is off.
    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("0.0.0.0"), Port(0), quicEnabled = false
    )
    let probe = AddressProbe(switch: node.switch)
    probe.codec = "/waku/test/address-probe/1.0.0"
    probe.handler = proc(
        stream: Stream, proto: string
    ) {.async: (raises: [CancelledError]).} =
      discard
    node.switch.mount(probe)

    await node.start()
    check:
      probe.addrsAtStart.len > 0
      probe.addrsAtStart.allIt("0.0.0.0" notin $it and "/tcp/0" notin $it)
      ## Nothing after switch.start changed peerInfo.addrs.
      probe.addrsAtStart == node.switch.peerInfo.addrs
      probe.addrsAtStart == node.announcedAddresses
    await node.stop()

  asyncTest "a loopback bind stays loopback in the base":
    ## Rewriting loopback to the LAN IP once crashed the test suite
    ## because it announces endpoints nothing listens on.
    let node =
      newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
    await node.start()
    check:
      node.announcedAddresses.len > 0
      node.announcedAddresses.allIt("/ip4/127.0.0.1/" in $it)
    await node.stop()

  asyncTest "an operator host containing the wildcard substring survives intact":
    ## The host string contains "0.0.0.0". Text replacement corrupted it.
    ## Matching the parsed IP keeps it unchanged.
    let tricky = MultiAddress.init("/ip4/10.0.0.0/tcp/60123").get()
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      parseIpAddress("127.0.0.1"),
      Port(0),
      extMultiAddrs = @[tricky],
    )
    await node.start()
    check:
      tricky in node.announcedAddresses
    await node.stop()

  asyncTest "the ipv4-mapped wildcard is rewritten like the plain one":
    ## `::ffff:0.0.0.0` is the wildcard host too, so it has to be replaced by
    ## the primary IP rather than dropped from what the node announces.
    let mapped = MultiAddress.init("/ip6/::ffff:0.0.0.0/tcp/60123").get()
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      parseIpAddress("127.0.0.1"),
      Port(0),
      extMultiAddrs = @[mapped],
    )
    await node.start()
    check:
      node.announcedAddresses.allIt(not it.getIp().get(LoopbackIp).isWildcard())
      node.announcedAddresses.anyIt("/tcp/60123" in $it)
    await node.stop()

  asyncTest "a circuit route flows through the chain, and removal converges on the next update":
    let node =
      newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
    await node.start()

    let circuit = MultiAddress.init(CircuitAddr).get()
    var injecting = true
    node.switch.peerInfo.addressMappers.add(
      proc(
          addrs: seq[MultiAddress]
      ): Future[seq[MultiAddress]] {.gcsafe, async: (raises: [CancelledError]).} =
        if injecting:
          return @[circuit] & addrs
        return addrs
    )

    ## The service's own update carries the route.
    await node.switch.peerInfo.update()
    check:
      circuit in node.switch.peerInfo.addrs
      circuit in node.announcedAddresses
      node.announcedAddresses.anyIt(not it.isCircuitRelayMA())

    ## libp2p keeps peerInfo unchanged on removal.
    ## The stale route stays until the next update.
    injecting = false
    check circuit in node.announcedAddresses ## stale until next update
    await node.switch.peerInfo.update() ## any later natural commit
    check:
      circuit notin node.switch.peerInfo.addrs
      circuit notin node.announcedAddresses
    await node.stop()

  asyncTest "NAT restart derives from the configured intent":
    var recorders: seq[RecordingMapper]
    var grantPort = Port(62001)
    let grantIp = parseIpAddress("203.0.113.77")
    let factory = proc(mode: PortMappingMode): Opt[PortMapper] {.gcsafe, raises: [].} =
      let rec = RecordingMapper(grantIp: grantIp, grantPort: grantPort)
      {.gcsafe.}:
        recorders.add(rec)
      Opt.some(PortMapper(rec))

    ## A private configured address for NATService to map.
    ## The test runs the same on every machine.
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      parseIpAddress("127.0.0.1"),
      Port(0),
      extMultiAddrs = @[MultiAddress.init("/ip4/192.168.77.7/tcp/60111").get()],
    )
    let natSvc = NATService.new(upnpConfig(), rng(), portMapperFactory = factory)
    ## NAT first, then the update, as in Waku.new.
    node.switch.services.add(Service(natSvc))
    node.switch.services.add(Service(UpdateBeforeBind()))

    await node.start()
    let mappersAfterFirstStart = node.switch.peerInfo.addressMappers.len
    check node.announcedAddresses.anyIt("203.0.113.77" in $it and "62001" in $it)
    await node.stop()

    grantPort = Port(62002)
    await node.start()
    check:
      ## The mapper count stays flat across restarts.
      node.switch.peerInfo.addressMappers.len == mappersAfterFirstStart
      ## The new grant is announced. The mapper got the configured address.
      node.announcedAddresses.anyIt("203.0.113.77" in $it and "62002" in $it)
      ## The grant takes the place of the private address.
      node.announcedAddresses.allIt("192.168.77.7" notin $it)
      recorders.allIt(Port(0) notin it.mappedInternal)
    await node.stop()

  asyncTest "a configured address stays announced in each state that a peer gives it":
    let
      direct = MultiAddress.init("/ip4/93.184.216.34/tcp/4001").get()
      named = MultiAddress.init("/dns4/node.example.org/tcp/443/wss").get()
      route = MultiAddress.init(CircuitAddr).get()
      node = newTestWakuNode(
        generateSecp256k1Key(),
        parseIpAddress("0.0.0.0"),
        extMultiAddrs = @[direct, named, route],
        quicEnabled = false,
      )
      manager = node.switch.addressManager
    manager.networkInterfaceProvider = privateInterfaceProvider
    for _ in 0 ..< 2:
      await node.start()
      let
        bound = MultiAddress.init(PrivateInterfaceIp, tcpProtocol, node.boundTcpPort())
        announced = @[bound, direct, named, route]
      check node.announcedAddresses == announced

      ## libp2p drops an address that a peer could not dial, so it comes last.
      ## It also drops a relay route when a peer confirmed a direct address.
      for (state, expected) in [
        (AddrState.Unreachable, @[bound, route, direct, named]),
        (AddrState.Confirmed, announced),
      ]:
        for address in [direct, named]:
          check manager.update(address, state)
        await node.switch.peerInfo.update()
        check:
          node.switch.peerInfo.addrs == expected
          node.announcedAddresses == announced
      await node.stop()

  asyncTest "a relay route stays before a configured private address":
    let
      route = MultiAddress.init(CircuitAddr).get()
      node = newTestWakuNode(
        generateSecp256k1Key(), parseIpAddress("127.0.0.1"), quicEnabled = false
      )
    await node.start()
    let bound = MultiAddress.init("/ip4/127.0.0.1/tcp/" & $node.boundTcpPort()).get()
    check node.announcedAddresses == @[bound]

    ## `AutoRelayService` also adds a mapper that puts the relay routes first.
    let relayMapper = proc(
        addrs: seq[MultiAddress]
    ): Future[seq[MultiAddress]] {.gcsafe, async: (raises: [CancelledError]).} =
      return @[route] & addrs
    node.switch.addressManager.addMapper(relayMapper, AddrSource.Circuit)
    await node.switch.peerInfo.update()
    check node.announcedAddresses == @[route, bound]
    await node.stop()

  asyncTest "NAT maps the port a wildcard bind actually bound":
    ## The wildcard bind resolves onto the provider's interface before the NAT
    ## mapper runs, so NAT maps the bound port and the granted address is announced.
    var recorders: seq[RecordingMapper]
    let grantIp = parseIpAddress("203.0.113.77")
    let factory = proc(mode: PortMappingMode): Opt[PortMapper] {.gcsafe, raises: [].} =
      let rec = RecordingMapper(grantIp: grantIp, grantPort: Port(62010))
      {.gcsafe.}:
        recorders.add(rec)
      Opt.some(PortMapper(rec))

    ## The helper rewrites 0.0.0.0 to loopback when quic is on, so quic is off.
    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("0.0.0.0"), Port(0), quicEnabled = false
    )
    node.switch.addressManager.networkInterfaceProvider = privateInterfaceProvider
    node.switch.services.add(
      Service(NATService.new(upnpConfig(), rng(), portMapperFactory = factory))
    )

    await node.start()
    let bound = node.boundTcpPort()
    check:
      bound != Port(0)
      recorders.len >= 1
      recorders.allIt(it.mappedInternal.len >= 1)
      recorders.allIt(it.mappedInternal.allIt(it == bound))
      node.announcedAddresses.anyIt("203.0.113.77" in $it and "62010" in $it)
    await node.stop()

  asyncTest "a fixed port is mapped in both mapper runs and announced once":
    ## Production binds a fixed port and AutonatService updates peerInfo during the
    ## bind, so the mappers run twice. Both runs map the configured port, never 0.
    var recorders: seq[RecordingMapper]
    let grantIp = parseIpAddress("203.0.113.77")
    let factory = proc(mode: PortMappingMode): Opt[PortMapper] {.gcsafe, raises: [].} =
      let rec = RecordingMapper(grantIp: grantIp, grantPort: Port(62020))
      {.gcsafe.}:
        recorders.add(rec)
      Opt.some(PortMapper(rec))

    const FixedPort = Port(61020)
    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("0.0.0.0"), FixedPort, quicEnabled = false
    )
    node.switch.addressManager.networkInterfaceProvider = privateInterfaceProvider
    node.switch.services.add(
      Service(NATService.new(upnpConfig(), rng(), portMapperFactory = factory))
    )
    node.switch.services.add(Service(UpdateBeforeBind()))

    await node.start()
    check:
      recorders.len >= 1
      recorders.allIt(it.mappedInternal == @[FixedPort, FixedPort])
      node.announcedAddresses.filterIt("203.0.113.77" in $it and "62020" in $it).len == 1
    await node.stop()

  asyncTest "a protocol change while the mappers run publishes no empty list":
    ## A port mapper can need seconds, and `peerInfo.addrs` is empty until the commit.
    let node =
      newTestWakuNode(generateSecp256k1Key(), LoopbackIp, Port(0), quicEnabled = false)
    node.switch.peerInfo.addressMappers.add(
      proc(
          addrs: seq[MultiAddress]
      ): Future[seq[MultiAddress]] {.gcsafe, async: (raises: [CancelledError]).} =
        node.switch.peerInfo.notifyObservers()
        return addrs
    )
    let published = node.recordPublished()

    await node.start()
    defer:
      await node.stop()
    let bound = MultiAddress.init("/ip4/127.0.0.1/tcp/" & $node.boundTcpPort()).get()
    # The commit gives the first copy, and the end of the start gives the second one.
    check published[] == @[@[bound], @[bound]]

  asyncTest "an update before the bind publishes no incomplete list":
    ## The external address is known then, but the listen port is still 0.
    let ext = MultiAddress.init("/dns4/node.test/tcp/443/wss").get()
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      LoopbackIp,
      Port(0),
      extMultiAddrs = @[ext],
      quicEnabled = false,
    )
    node.switch.services.add(Service(UpdateBeforeBind()))
    let published = node.recordPublished()

    await node.start()
    defer:
      await node.stop()
    let bound = MultiAddress.init("/ip4/127.0.0.1/tcp/" & $node.boundTcpPort()).get()
    check published[] == @[@[bound, ext], @[bound, ext]]

  asyncTest "a later update announces the current primary interface":
    ## The provider runs on every update, so a changed primary IP replaces the old one.
    var primary = parseIpAddress("192.168.9.9")
    let movingProvider = proc(
        addrFamily: AddressFamily
    ): seq[InterfaceAddress] {.gcsafe, raises: [].} =
      if addrFamily != AddressFamily.IPv4:
        return @[]
      {.gcsafe.}:
        @[InterfaceAddress.init(initTAddress(primary, Port(0)), 24)]

    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("0.0.0.0"), Port(0), quicEnabled = false
    )
    node.switch.addressManager.networkInterfaceProvider = movingProvider
    await node.start()
    let bound = node.boundTcpPort()
    check node.announcedAddresses ==
      @[MultiAddress.init("/ip4/192.168.9.9/tcp/" & $bound).get()]

    primary = parseIpAddress("192.168.9.10")
    await node.switch.peerInfo.update()
    check node.announcedAddresses ==
      @[MultiAddress.init("/ip4/192.168.9.10/tcp/" & $bound).get()]
    await node.stop()

  asyncTest "an unchanged owned update needs the explicit copy":
    let node =
      newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
    await node.start()
    let committed = node.switch.peerInfo.addrs

    node.announcedAddresses = @[]
    await node.switch.peerInfo.update()
    check node.announcedAddresses.len == 0 ## unchanged commit, observer silent

    node.copyCommittedAddresses()
    check node.announcedAddresses == committed
    await node.stop()

  asyncTest "ext-multiaddr-only bypasses the chain from before start":
    let ext = MultiAddress.init("/ip4/203.0.113.44/tcp/60123").get()
    var recorders: seq[RecordingMapper]
    let grantIp = parseIpAddress("203.0.113.77")
    let factory = proc(mode: PortMappingMode): Opt[PortMapper] {.gcsafe, raises: [].} =
      let rec = RecordingMapper(grantIp: grantIp, grantPort: Port(62003))
      {.gcsafe.}:
        recorders.add(rec)
      Opt.some(PortMapper(rec))

    let node = newTestWakuNode(
      generateSecp256k1Key(),
      parseIpAddress("127.0.0.1"),
      Port(0),
      extMultiAddrs = @[ext],
      extMultiAddrsOnly = true,
    )
    ## The override is active from construction, before any start.
    check node.switch.peerInfo.announcedAddrs == @[ext]

    node.switch.services.add(Service(UpdateBeforeBind()))
    node.switch.services.add(
      Service(NATService.new(upnpConfig(), rng(), portMapperFactory = factory))
    )
    await node.start()
    check:
      node.announcedAddresses == @[ext]
      node.switch.peerInfo.addrs == @[ext]
      ## The mappers ran over the configured list, which has nothing private to map.
      ## libp2p announced that list itself. Every mapper stayed idle.
      recorders.len >= 1
      recorders.allIt(it.mappedInternal.len == 0)
    await node.stop()

  test "the ENR refresh trims to the largest fitting prefix and keeps shards":
    let key = generateSecp256k1Key()
    let node = newTestWakuNode(key, parseIpAddress("127.0.0.1"), Port(0))
    var builder = EnrBuilder.init(key)
    builder
      .withWakuRelaySharding(RelayShards(clusterId: 1, shardIds: @[0'u16, 1, 2, 3]))
      .expect("shards")
    node.enr = builder.build().expect("record")

    var addrs: seq[MultiAddress]
    for i in 0 ..< 6:
      addrs.add(MultiAddress.init(CircuitAddr).get())
      addrs.add(MultiAddress.init("/ip4/203.0.113." & $i & "/tcp/60000").get())
    node.announcedAddresses = addrs

    check refreshEnrAddrs(node, key, nil).isOk()

    let typed = node.enr.toTyped().expect("typed")
    let decoded = typed.multiaddrs.expect("multiaddrs field")
    check:
      decoded.len > 0
      decoded.len < addrs.len ## oversized input was trimmed
      decoded[0].isCircuitRelayMA() ## relay routes sort first and stay
      node.enr.toTyped().expect("typed").relaySharding().isSome()

  test "an empty committed set clears the ENR multiaddrs field":
    let key = generateSecp256k1Key()
    let node = newTestWakuNode(key, parseIpAddress("127.0.0.1"), Port(0))
    node.announcedAddresses = @[MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get()]
    check refreshEnrAddrs(node, key, nil).isOk()
    node.announcedAddresses = @[]
    check refreshEnrAddrs(node, key, nil).isOk()
    let typed = node.enr.toTyped().expect("typed")
    check typed.multiaddrs.expect("field").len == 0

  test "the live discv5 record takes the refresh and copies back":
    let key = generateSecp256k1Key()
    let node = newTestWakuNode(key, parseIpAddress("127.0.0.1"), Port(0))

    var builder = EnrBuilder.init(key)
    builder
      .withWakuRelaySharding(RelayShards(clusterId: 1, shardIds: @[0'u16, 5]))
      .expect("shards")
    let seedRecord = builder.build().expect("record")

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.none(Port),
      previousRecord = Opt.some(seedRecord),
      bindPort = Port(9909),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)
    let seqBefore = proto.localNode.record.seqNum

    node.announcedAddresses = @[
      MultiAddress.init(CircuitAddr).get(),
      MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get(),
    ]
    check refreshEnrAddrs(node, key, wd).isOk()

    let live = proto.localNode.record
    let typed = live.toTyped().expect("typed")
    check:
      typed.multiaddrs.expect("field").len == 2
      typed.relaySharding().isSome() ## shards stay after the field update
      live.seqNum > seqBefore
      node.enr == live ## copy-back
