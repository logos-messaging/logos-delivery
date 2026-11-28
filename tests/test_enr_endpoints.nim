{.used.}

## The ENR carries the bound ports, and a host only when one is known from
## outside the node.

import results
import std/[net, sequtils, strutils]
import testutils/unittests, chronos
import libp2p/[multiaddress, wire]
import libp2p/crypto/crypto as libp2pcrypto
import eth/common/keys, eth/p2p/discoveryv5/enr
import eth/p2p/discoveryv5/node as discv5_node
import eth/p2p/discoveryv5/protocol as discv5_protocol
import stew/byteutils
import
  ../logos_delivery/waku/discovery/waku_discv5,
  ../logos_delivery/waku/net/net_config,
  ../logos_delivery/waku/node/enr_addresses,
  ../logos_delivery/waku/node/waku_node,
  ../logos_delivery/waku/waku,
  ../logos_delivery/waku/waku_enr,
  ../logos_delivery/waku/waku_core/peers
import ./testlib/[wakucore, wakunode]

proc tcpOf(record: enr.Record): Opt[uint16] =
  record.toTyped().expect("typed").tcp()

proc udpOf(record: enr.Record): Opt[uint16] =
  record.toTyped().expect("typed").udp()

proc ipOf(record: enr.Record): Opt[array[4, byte]] =
  record.toTyped().expect("typed").ip()

proc multiaddrsOf(record: enr.Record): seq[MultiAddress] =
  record.toTyped().expect("typed").multiaddrs().expect("multiaddrs field")

proc paddedRecordOfSize(
    key: libp2pcrypto.PrivateKey, seqNum: uint64, size: int
): Opt[enr.Record] =
  ## A record with only a pad field, of exactly `size` bytes.
  for padLen in countdown(255, 0):
    var builder = EnrBuilder.init(key, seqNum)
    builder.addFieldPair("pad", newSeq[byte](padLen))
    let record = builder.build().valueOr:
      continue
    if record.raw.len == size:
      return Opt.some(record)
  return Opt.none(enr.Record)

procSuite "ENR endpoints":
  test "a wildcard bind host and port 0 are left out before start":
    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("0.0.0.0"), Port(0), quicEnabled = false
    )
    check:
      node.enr.ipOf().isNone()
      node.enr.tcpOf().isNone()

  asyncTest "start fills the bound port and still carries no host":
    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("0.0.0.0"), Port(0), quicEnabled = false
    )
    await node.start()

    let bound = getPorts(node.switch.peerInfo.listenAddrs).expect("bound ports")
    check:
      node.enr.ipOf().isNone()
      node.enr.tcpOf().get() == uint16(bound.tcpPort.get())
      node.enr.multiaddrsOf().len == 0
      node.announcedAddresses.allIt("0.0.0.0" notin $it)
    await node.stop()

  asyncTest "a concrete bind host is a chosen host and is carried":
    let node =
      newTestWakuNode(generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0))
    await node.start()

    let bound = getPorts(node.switch.peerInfo.listenAddrs).expect("bound ports")
    check:
      node.enr.ipOf().get() == [127'u8, 0, 0, 1]
      node.enr.tcpOf().get() == uint16(bound.tcpPort.get())
      node.enr.multiaddrsOf().len > 0
    await node.stop()

  asyncTest "a mapper addition is carried, the wildcard stand-in is not":
    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("0.0.0.0"), Port(0), quicEnabled = false
    )
    await node.start()
    check node.enrAddresses().len == 0

    let granted = MultiAddress.init("/ip4/203.0.113.55/tcp/60555").get()
    node.switch.peerInfo.addressMappers.add(
      proc(
          addrs: seq[MultiAddress]
      ): Future[seq[MultiAddress]] {.gcsafe, async: (raises: [CancelledError]).} =
        return addrs & @[granted]
    )
    await node.switch.peerInfo.update()

    check:
      node.enrAddresses() == @[granted]
      node.enr.ipOf().get() == [203'u8, 0, 113, 55]
      node.enr.tcpOf().get() == 60555'u16
      node.enr.multiaddrsOf() == @[granted]
    await node.stop()

  asyncTest "a configured external port stays beside its configured host":
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      parseIpAddress("0.0.0.0"),
      Port(0),
      extIp = Opt.some(parseIpAddress("203.0.113.9")),
      extPort = Opt.some(Port(1234)),
      quicEnabled = false,
    )
    check:
      node.enrBaseline().ip.get() == parseIpAddress("203.0.113.9")
      node.enrBaseline().tcp.get() == Port(1234)

    await node.start()
    check:
      node.enr.ipOf().get() == [203'u8, 0, 113, 9]
      node.enr.tcpOf().get() == 1234'u16
    await node.stop()

  test "a rebuild keeps every field that is not an address":
    let key = generateSecp256k1Key()
    var builder = EnrBuilder.init(key)
    builder
      .withWakuRelaySharding(RelayShards(clusterId: 1, shardIds: @[0'u16, 5]))
      .expect("shards")
    builder.withWakuCapabilities(Capabilities.Relay)
    var record = builder.build().expect("record")
    let seqBefore = record.seqNum

    let announced = @[MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get()]
    check record
      .updateEnrAddresses(
        key, announced, (ip: Opt.none(IpAddress), tcp: Opt.none(Port))
      )
      .isOk()

    check:
      record.seqNum > seqBefore
      record.ipOf().get() == [203'u8, 0, 113, 9]
      record.tcpOf().get() == 60000'u16
      record.toTyped().expect("typed").relaySharding().isSome()
      record.getCapabilities() == @[Capabilities.Relay]

  test "a host that went away goes away with its endpoint":
    let key = generateSecp256k1Key()
    var record = EnrBuilder.init(key).build().expect("record")

    let granted = @[MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get()]
    let none = (ip: Opt.none(IpAddress), tcp: Opt.none(Port))
    check record.updateEnrAddresses(key, granted, none).isOk()
    check record.ipOf().isSome()

    check record.updateEnrAddresses(key, @[], none).isOk()
    check:
      record.ipOf().isNone()
      record.tcpOf().isNone()
      record.multiaddrsOf().len == 0

  test "the host discv5 learned decides the scalars":
    let key = generateSecp256k1Key()
    var record = EnrBuilder.init(key).build().expect("record")
    let learned = Opt.some((ip: parseIpAddress("198.51.100.4"), udp: Port(30303)))

    ## No announced endpoint on the learned host and no baseline: no tcp.
    check record
      .updateEnrAddresses(
        key,
        @[MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get()],
        (ip: Opt.none(IpAddress), tcp: Opt.none(Port)),
        learned,
      )
      .isOk()
    check:
      record.ipOf().get() == [198'u8, 51, 100, 4]
      record.udpOf().get() == 30303'u16
      record.tcpOf().isNone()

    ## An announced endpoint on the learned host: its port goes beside it.
    check record
      .updateEnrAddresses(
        key,
        @[MultiAddress.init("/ip4/198.51.100.4/tcp/60123").get()],
        (ip: Opt.none(IpAddress), tcp: Opt.none(Port)),
        learned,
      )
      .isOk()
    check:
      record.ipOf().get() == [198'u8, 51, 100, 4]
      record.tcpOf().get() == 60123'u16

  test "a learned host keeps the baseline port when nothing announced matches":
    ## Discovery is on by default, so this is the common server: bound to the
    ## wildcard with no --ext-ip, it announces no host of its own, and discv5
    ## learns one. Dropping tcp here left it undialable over TCP.
    let key = generateSecp256k1Key()
    let learned = Opt.some((ip: parseIpAddress("198.51.100.4"), udp: Port(30303)))
    let baseline = (ip: Opt.none(IpAddress), tcp: Opt.some(Port(60000)))

    ## Nothing announced at all: the bound port stays beside the learned host.
    var wildcardBound = EnrBuilder.init(key).build().expect("record")
    check wildcardBound.updateEnrAddresses(key, @[], baseline, learned).isOk()
    check:
      wildcardBound.ipOf().get() == [198'u8, 51, 100, 4]
      wildcardBound.tcpOf().get() == 60000'u16

    ## A dns4 name carries no IP, so it never matches the learned host.
    var named = EnrBuilder.init(key).build().expect("record")
    check named
      .updateEnrAddresses(
        key,
        @[MultiAddress.init("/dns4/node.example/tcp/60000").get()],
        baseline,
        learned,
      )
      .isOk()
    check:
      named.ipOf().get() == [198'u8, 51, 100, 4]
      named.tcpOf().get() == 60000'u16

    ## An --ext-ip the peers do not see: the configured port stays.
    var mismatched = EnrBuilder.init(key).build().expect("record")
    check mismatched
      .updateEnrAddresses(
        key,
        @[MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get()],
        (ip: Opt.some(parseIpAddress("203.0.113.9")), tcp: Opt.some(Port(1234))),
        learned,
      )
      .isOk()
    check:
      mismatched.ipOf().get() == [198'u8, 51, 100, 4]
      mismatched.tcpOf().get() == 1234'u16

  test "a UDP port replaces the old UDP port and keeps the host, the TCP port and the other fields":
    let key = generateSecp256k1Key()
    for host in [parseIpAddress("203.0.113.9"), parseIpAddress("2001:db8::9")]:
      var builder = EnrBuilder.init(key)
      builder.withIpAddressAndPorts(
        ipAddr = Opt.some(host),
        tcpPort = Opt.some(Port(60000)),
        udpPort = Opt.some(Port(30000)),
      )
      builder.addFieldPair("pad", @[1'u8, 2, 3])
      var record = builder.build().expect("record")
      let seqBefore = record.seqNum

      check record.setUdpPortForDiscv5Start(key, Port(50123)).isOk()
      let typed = record.toTyped().expect("typed")
      check:
        typed.udp.get() == 50123'u16
        typed.tcp.get() == 60000'u16
        record.tryGet("pad", seq[byte]) == Opt.some(@[1'u8, 2, 3])
        record.seqNum == seqBefore
      if host.family == IpAddressFamily.IPv4:
        check typed.ip.get() == host.address_v4
      else:
        check typed.ip6.get() == host.address_v6

  test "a UDP port drops only the last multiaddr of a full record":
    let key = generateSecp256k1Key()
    let addrs = @[
      MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get(),
      MultiAddress.init("/ip4/203.0.113.9/tcp/60001/ws").get(),
      MultiAddress.init("/ip4/203.0.113.9/udp/60002/quic-v1").get(),
    ]
    let baseline = (ip: Opt.none(IpAddress), tcp: Opt.none(Port))

    ## A record that has all the multiaddrs but no room for a UDP port.
    var record: enr.Record
    for padLen in countdown(255, 0):
      var builder = EnrBuilder.init(key)
      builder.addFieldPair("pad", newSeq[byte](padLen))
      var candidate = builder.build().valueOr:
        continue
      if candidate.updateEnrAddresses(key, addrs, baseline).isOk() and
          candidate.multiaddrsOf() == addrs:
        record = candidate
        break
    check record.raw.len > 293

    ## The port takes 7 bytes, and the last multiaddr takes more, so only it goes.
    check record.setUdpPortForDiscv5Start(key, Port(50123)).isOk()
    check:
      record.udpOf().get() == 50123'u16
      record.ipOf().get() == [203'u8, 0, 113, 9]
      record.multiaddrsOf() == addrs[0 ..< addrs.len - 1]
      record.tryGet("pad", seq[byte]).isSome()

  test "a UDP port keeps all the multiaddrs of a record that has room":
    let key = generateSecp256k1Key()
    let addrs = @[
      MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get(),
      MultiAddress.init("/ip4/203.0.113.9/tcp/60001/ws").get(),
    ]
    var record = EnrBuilder.init(key).build().expect("record")
    check record
      .updateEnrAddresses(key, addrs, (ip: Opt.none(IpAddress), tcp: Opt.none(Port)))
      .isOk()

    check record.setUdpPortForDiscv5Start(key, Port(50123)).isOk()
    check:
      record.udpOf().get() == 50123'u16
      record.tcpOf().get() == 60000'u16
      record.multiaddrsOf() == addrs

  test "a UDP port that does not fit a record with no multiaddrs is an error":
    let key = generateSecp256k1Key()

    ## A record with no multiaddrs to drop and no room for a UDP port.
    var record: enr.Record
    for padLen in countdown(299, 0):
      var builder = EnrBuilder.init(key)
      builder.addFieldPair("pad", newSeq[byte](padLen))
      record = builder.build().valueOr:
        continue
      break
    check record.raw.len > 293
    let before = record

    check record.setUdpPortForDiscv5Start(key, Port(50123)).isErr()
    check record == before

  test "a UDP port drops the last multiaddr so that the record fits at 128":
    let key = generateSecp256k1Key()
    let ethKey = keys.PrivateKey.fromRaw(key.getRawBytes().get()).get()
    let addrs = @[
      MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get(),
      MultiAddress.init("/ip4/203.0.113.9/tcp/60001/ws").get(),
      MultiAddress.init("/ip4/203.0.113.9/udp/60002/quic-v1").get(),
    ]
    let baseline = (ip: Opt.none(IpAddress), tcp: Opt.none(Port))

    ## A record at sequence number 127, which nim-eth signs again at 128.
    ## With the port and all the multiaddrs it has 300 bytes, and 128 is one byte wider.
    var record: enr.Record
    var found = false
    for padLen in countdown(255, 0):
      var builder = EnrBuilder.init(key, seqNum = 126)
      builder.addFieldPair("pad", newSeq[byte](padLen))
      var candidate = builder.build().valueOr:
        continue
      if candidate.updateEnrAddresses(key, addrs, baseline).isErr() or
          candidate.multiaddrsOf() != addrs:
        continue
      let recordWithPort = enr.Record.init(
        127,
        ethKey,
        Opt.some(parseIpAddress("203.0.113.9")),
        Opt.some(Port(60000)),
        Opt.some(Port(50123)),
        [
          toFieldPair("pad", newSeq[byte](padLen)),
          toFieldPair(MultiaddrEnrField, encodeMultiaddrs(addrs)),
        ],
      )
      if recordWithPort.isOk() and recordWithPort.get().raw.len == 300:
        record = candidate
        found = true
        break
    check found
    check record.seqNum == 127

    ## The last multiaddr goes, so nim-eth can sign the record again at 128.
    check record.setUdpPortForDiscv5Start(key, Port(50123)).isOk()
    var next = record
    check:
      record.seqNum == 127
      record.udpOf().get() == 50123'u16
      record.multiaddrsOf() == addrs[0 ..< addrs.len - 1]
      next.update(ethKey).isOk()

  test "a UDP port drops an empty multiaddrs field when the record has no room for it":
    let key = generateSecp256k1Key()
    let baseline =
      (ip: Opt.some(parseIpAddress("203.0.113.9")), tcp: Opt.some(Port(60000)))

    ## A record with an empty multiaddrs field and no room for a UDP port next to it.
    var record: enr.Record
    for padLen in countdown(255, 0):
      var builder = EnrBuilder.init(key)
      builder.addFieldPair("pad", newSeq[byte](padLen))
      var candidate = builder.build().valueOr:
        continue
      if candidate.updateEnrAddresses(key, @[], baseline).isOk():
        record = candidate
        break
    check:
      record.raw.len > 293
      record.toTyped().expect("typed").multiaddrs() == Opt.some(newSeq[MultiAddress]())

    check record.setUdpPortForDiscv5Start(key, Port(50123)).isOk()
    check:
      record.udpOf().get() == 50123'u16
      record.ipOf().get() == [203'u8, 0, 113, 9]
      record.toTyped().expect("typed").multiaddrs().isNone()
      record.tryGet("pad", seq[byte]).isSome()

  test "a UDP port keeps the sequence number of a record that it fills to 300 bytes":
    let key = generateSecp256k1Key()
    let ethKey = keys.PrivateKey.fromRaw(key.getRawBytes().get()).get()

    ## A record at sequence number 126 with 293 bytes, so the port makes it 300 bytes.
    var record = paddedRecordOfSize(key, 126, 293).expect("a record of 293 bytes")

    ## The record keeps 126, so nim-eth signs it at 127, as wide as 126.
    check record.setUdpPortForDiscv5Start(key, Port(50123)).isOk()
    var next = record
    check:
      record.seqNum == 126
      record.raw.len == 300
      record.udpOf().get() == 50123'u16
      next.update(ethKey).isOk()

  test "a UDP port that does not fit at the next sequence number is an error":
    let key = generateSecp256k1Key()

    ## A record at sequence number 127 with 293 bytes, so the port makes it 300 bytes.
    var record = paddedRecordOfSize(key, 127, 293).expect("a record of 293 bytes")
    let before = record

    ## nim-eth would sign it at 128, which takes one more byte than 127.
    check record.setUdpPortForDiscv5Start(key, Port(50123)).isErr()
    check record == before

  asyncTest "a wildcard-bound node stays dialable once discv5 learns its host":
    ## End to end over the production refresh, not the writer alone.
    let key = generateSecp256k1Key()
    let node =
      newTestWakuNode(key, parseIpAddress("0.0.0.0"), Port(0), quicEnabled = false)
    await node.start()

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.none(Port),
      previousRecord = Opt.some(node.enr),
      bindPort = Port(9913),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)
    proto.localNode.record = node.enr

    let bound = getPorts(node.switch.peerInfo.listenAddrs).expect("bound ports")
    check proto.localNode
      .update(
        ethPk,
        ip = Opt.some(parseIpAddress("198.51.100.4")),
        udpPort = Opt.some(Port(30303)),
      )
      .isOk()
    check reconcileEnrAddrs(node, key, wd).expect("reconcile") == true

    check:
      node.enr.ipOf().get() == [198'u8, 51, 100, 4]
      node.enr.tcpOf().get() == uint16(bound.tcpPort.get())
      node.enr.toRemotePeerInfo().isOk()
    await node.stop()

  test "a record is dialable through its multiaddrs field alone":
    ## The scalars hold one IPv4 host, so a dns4 name or a relay route lives
    ## only in the multiaddrs field. A record carrying one is still dialable.
    let key = generateSecp256k1Key()
    let baseline = (ip: Opt.none(IpAddress), tcp: Opt.none(Port))

    var bare = EnrBuilder.init(key).build().expect("record")
    check bare.updateEnrAddresses(key, @[], baseline).isOk()
    check not bare.hasDialableAddress()

    var named = EnrBuilder.init(key).build().expect("record")
    check named
      .updateEnrAddresses(
        key, @[MultiAddress.init("/dns4/node.example/tcp/60000").get()], baseline
      )
      .isOk()
    check named.hasDialableAddress()

    var relayed = EnrBuilder.init(key).build().expect("record")
    let circuit = MultiAddress
      .init(
        "/ip4/198.51.100.7/tcp/60000/p2p/" &
          "16Uiu2HAmPLe6a5Cu1kHUwKmVXQBQNjhZnToF9Y2AcYiFAAvbZBMc/p2p-circuit"
      )
      .get()
    check relayed.updateEnrAddresses(key, @[circuit], baseline).isOk()
    check relayed.hasDialableAddress()

    ## The scalars alone are enough, with nothing in the field.
    var hosted = EnrBuilder.init(key).build().expect("record")
    check hosted
      .updateEnrAddresses(
        key,
        @[],
        (ip: Opt.some(parseIpAddress("203.0.113.9")), tcp: Opt.some(Port(60000))),
      )
      .isOk()
    check hosted.hasDialableAddress()

  test "with discv5, a host that goes away goes away and a new one replaces it":
    ## The refresh writes discv5's cached address from the record it just
    ## wrote. Reading that back as the learned host pins the first address
    ## the node ever advertised, so a NAT mapping could never expire or move.
    let key = generateSecp256k1Key()
    ## discv5 enabled, so the record carries a `udp`: without one the
    ## endpoint the refresh writes back is never whole, and the loop this
    ## guards against cannot form.
    let node = newTestWakuNode(
      key,
      parseIpAddress("0.0.0.0"),
      Port(0),
      quicEnabled = false,
      discv5UdpPort = Opt.some(Port(9912)),
    )

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.none(Port),
      previousRecord = Opt.some(node.enr),
      bindPort = Port(9912),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)
    proto.localNode.record = node.enr

    ## A NAT mapping arrives.
    node.announcedAddresses = @[MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get()]
    check refreshEnrAddrs(node, key, wd).isOk()
    check:
      node.enr.ipOf().get() == [203'u8, 0, 113, 9]
      node.enr.tcpOf().get() == 60000'u16

    ## It expires.
    node.announcedAddresses = @[]
    check refreshEnrAddrs(node, key, wd).isOk()
    check node.enr.ipOf().isNone()

    ## A new one arrives, on a different host.
    node.announcedAddresses = @[MultiAddress.init("/ip4/198.51.100.7/tcp/60001").get()]
    check refreshEnrAddrs(node, key, wd).isOk()
    check:
      node.enr.ipOf().get() == [198'u8, 51, 100, 7]
      node.enr.tcpOf().get() == 60001'u16

  test "a host discv5 learned outranks the announced addresses and survives them":
    ## The other direction: what peers voted for is stronger evidence than a
    ## local mapping, so it stays until discv5 itself says otherwise.
    let key = generateSecp256k1Key()
    let node =
      newTestWakuNode(key, parseIpAddress("127.0.0.1"), Port(0), quicEnabled = false)

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.none(Port),
      previousRecord = Opt.some(node.enr),
      bindPort = Port(9914),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)
    proto.localNode.record = node.enr
    node.announcedAddresses = @[MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get()]

    check proto.localNode
      .update(
        ethPk,
        ip = Opt.some(parseIpAddress("198.51.100.4")),
        udpPort = Opt.some(Port(30303)),
      )
      .isOk()
    check reconcileEnrAddrs(node, key, wd).expect("reconcile") == true
    check node.enr.ipOf().get() == [198'u8, 51, 100, 4]

    ## A later refresh keeps it, though nothing announced is on that host.
    check refreshEnrAddrs(node, key, wd).isOk()
    check:
      node.enr.ipOf().get() == [198'u8, 51, 100, 4]
      node.enr.udpOf().get() == 30303'u16

  test "a shard update is not mistaken for a host discv5 learned":
    ## `updateENRShards` writes the live record too. Only a moved endpoint
    ## means discv5 learned something.
    let key = generateSecp256k1Key()
    ## discv5 enabled, so the record carries a `udp`: without one the
    ## endpoint the refresh writes back is never whole, and the loop this
    ## guards against cannot form.
    let node = newTestWakuNode(
      key,
      parseIpAddress("0.0.0.0"),
      Port(0),
      quicEnabled = false,
      discv5UdpPort = Opt.some(Port(9915)),
    )

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.none(Port),
      previousRecord = Opt.some(node.enr),
      bindPort = Port(9915),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)
    proto.localNode.record = node.enr

    node.announcedAddresses = @[MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get()]
    check refreshEnrAddrs(node, key, wd).isOk()

    ## A shard-only write, leaving the endpoint where it was.
    check proto.updateRecord([("rs", @[0'u8, 0, 0])]).isOk()
    check reconcileEnrAddrs(node, key, wd).expect("reconcile") == true
    check node.enrLearnedEndpoint.isNone()

    ## So the mapping can still expire.
    node.announcedAddresses = @[]
    check refreshEnrAddrs(node, key, wd).isOk()
    check node.enr.ipOf().isNone()

  test "a refresh between discv5 writes keeps what discv5 learned":
    ## A commit can land before the reconcile tick. Rebuilding from the
    ## cached endpoint then overwrites the live record, and the next
    ## reconcile sees two equal records and never notices what was lost.
    let key = generateSecp256k1Key()
    let node = newTestWakuNode(
      key,
      parseIpAddress("0.0.0.0"),
      Port(0),
      quicEnabled = false,
      discv5UdpPort = Opt.some(Port(9916)),
    )

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.none(Port),
      previousRecord = Opt.some(node.enr),
      bindPort = Port(9916),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)
    proto.localNode.record = node.enr

    node.announcedAddresses = @[MultiAddress.init("/ip4/203.0.113.9/tcp/60000").get()]
    check refreshEnrAddrs(node, key, wd).isOk()
    check node.enr.ipOf().get() == [203'u8, 0, 113, 9]

    ## discv5 learns a host and writes its own record.
    check proto.localNode
      .update(
        ethPk,
        ip = Opt.some(parseIpAddress("198.51.100.4")),
        udpPort = Opt.some(Port(30303)),
      )
      .isOk()

    ## A mapping changes and commits before the reconcile tick.
    node.announcedAddresses = @[MultiAddress.init("/ip4/203.0.113.9/tcp/60001").get()]
    check refreshEnrAddrs(node, key, wd).isOk()

    check:
      node.enr.ipOf().get() == [198'u8, 51, 100, 4]
      node.enr.udpOf().get() == 30303'u16
      node.enr == proto.localNode.record

  asyncTest "an address on a host discv5 confirmed reaches the record":
    ## A server with its public address on the interface, bound to the
    ## wildcard: the resolved base is not operator intent, so it is withheld
    ## until discv5 confirms that host from outside. The filter is the same
    ## for every transport, so a QUIC entry on that host travels with it.
    let key = generateSecp256k1Key()
    let node = newTestWakuNode(
      key,
      parseIpAddress("0.0.0.0"),
      Port(0),
      quicEnabled = false,
      discv5UdpPort = Opt.some(Port(9917)),
    )
    await node.start()

    require node.announcedAddresses.len == 1
    let resolved = node.announcedAddresses[0]
    let host = resolved.getIp().expect("resolved host")

    ## Known only from the inside, so nothing is carried yet.
    check:
      node.enrAddresses().len == 0
      node.enr.multiaddrsOf().len == 0

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.none(Port),
      previousRecord = Opt.some(node.enr),
      bindPort = Port(9917),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)
    proto.localNode.record = node.enr

    check proto.localNode
      .update(ethPk, ip = Opt.some(host), udpPort = Opt.some(Port(30303)))
      .isOk()
    check reconcileEnrAddrs(node, key, wd).expect("reconcile") == true

    ## Confirmed from outside, so it is carried, with its own transport port
    ## and not the one discv5 learned.
    check:
      node.enrAddresses() == @[resolved]
      node.enr.multiaddrsOf() == @[resolved]
      node.enr.udpOf().get() == 30303'u16
    await node.stop()

  asyncTest "the bound endpoints move onto a host discv5 learned behind a NAT":
    ## The interface holds a private address and discv5 reports a different,
    ## public one. The scalars already pair that host with the bound TCP
    ## port, so the other transports travel with it on the same terms.
    let key = generateSecp256k1Key()
    let node = newTestWakuNode(
      key,
      parseIpAddress("0.0.0.0"),
      Port(0),
      quicEnabled = false,
      discv5UdpPort = Opt.some(Port(9918)),
    )
    await node.start()

    require node.announcedAddresses.len == 1
    let bound = node.announcedAddresses[0]
    let boundPort = initTAddress(bound).expect("bound endpoint").port

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.none(Port),
      previousRecord = Opt.some(node.enr),
      bindPort = Port(9918),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)
    proto.localNode.record = node.enr

    let public = parseIpAddress("198.51.100.7")
    check proto.localNode
      .update(ethPk, ip = Opt.some(public), udpPort = Opt.some(Port(30303)))
      .isOk()
    check reconcileEnrAddrs(node, key, wd).expect("reconcile") == true

    let carried = node.enr.multiaddrsOf()
    check:
      carried.len == 1
      carried[0].getIp().expect("host") == public
      initTAddress(carried[0]).expect("endpoint").port == boundPort
      node.enr.ipOf().get() == [198'u8, 51, 100, 7]
      node.enr.toRemotePeerInfo().isOk()
    await node.stop()

  test "the reconcile loop follows a discv5 record write":
    let key = generateSecp256k1Key()
    let node =
      newTestWakuNode(key, parseIpAddress("127.0.0.1"), Port(0), quicEnabled = false)

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.none(Port),
      previousRecord = Opt.some(node.enr),
      bindPort = Port(9911),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)
    node.announcedAddresses = @[MultiAddress.init("/ip4/198.51.100.4/tcp/60123").get()]

    ## `updateWaku` seeds the live record from the node's copy.
    proto.localNode.record = node.enr

    ## Nothing moved yet, so nothing to write.
    check reconcileEnrAddrs(node, key, wd).expect("reconcile") == false

    ## discv5 learns its host and writes its own record, telling nobody.
    check proto.localNode
      .update(
        ethPk,
        ip = Opt.some(parseIpAddress("198.51.100.4")),
        udpPort = Opt.some(Port(30303)),
      )
      .isOk()

    check reconcileEnrAddrs(node, key, wd).expect("reconcile") == true
    check:
      node.enr == proto.localNode.record
      node.enr.ipOf().get() == [198'u8, 51, 100, 4]
      node.enr.tcpOf().get() == 60123'u16
      node.enr.udpOf().get() == 30303'u16

  test "the discv5 address follows the endpoint the record advertises":
    ## discv5 compares the host its peers vote for with this address. Left
    ## unset, it never matches, and a node with auto-update off warns at
    ## every vote interval.
    let key = generateSecp256k1Key()
    let node = newTestWakuNode(
      key,
      parseIpAddress("127.0.0.1"),
      Port(0),
      quicEnabled = false,
      discv5UdpPort = Opt.some(Port(9000)),
    )
    node.announcedAddresses = @[MultiAddress.init("/ip4/198.51.100.4/tcp/60123").get()]

    let keyBytes = key.getRawBytes().expect("raw")
    let ethPk = keys.PrivateKey.fromHex(byteutils.toHex(keyBytes)).expect("pk")
    let proto = discv5_protocol.newProtocol(
      ethPk,
      enrIp = Opt.none(IpAddress),
      enrTcpPort = Opt.none(Port),
      enrUdpPort = Opt.some(Port(9000)),
      previousRecord = Opt.some(node.enr),
      bindPort = Port(9000),
      bindIp = Opt.none(IpAddress),
    )
    let wd = WakuDiscoveryV5(protocol: proto)

    ## `updateWaku` seeds the live record and drops the address that came
    ## with it.
    proto.localNode.record = node.enr
    proto.localNode.address = Opt.none(discv5_node.Address)

    check refreshEnrAddrs(node, key, wd).isOk()
    check:
      node.enr.ipOf().get() == [198'u8, 51, 100, 4]
      node.enr.udpOf().get() == 9000'u16
      proto.localNode.address ==
        Opt.some(
          discv5_node.Address(ip: parseIpAddress("198.51.100.4"), port: Port(9000))
        )
