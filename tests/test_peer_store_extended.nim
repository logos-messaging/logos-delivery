{.used.}

import
  std/[sequtils, times],
  chronos,
  libp2p/crypto/crypto,
  libp2p/peerid,
  libp2p/peerstore,
  libp2p/multiaddress,
  eth/common/keys as ethkeys,
  eth/p2p/discoveryv5/enr,
  testutils/unittests
import
  logos_delivery/waku/[node/peer_manager/waku_peer_store, waku_core/peers],
  ./testlib/wakucore

suite "Extended nim-libp2p Peer Store":
  # Valid peerId missing the last digit. Useful for creating new peerIds
  # basePeerId & "1"
  # basePeerId & "2"
  let basePeerId = "QmeuZJbXrszW2jdT7GdduSjQskPU3S7vvGWKtKgDfkDvW"

  setup:
    # Setup a nim-libp2p peerstore with some peers
    let peerStore = PeerStore.new(nil, capacity = 50)
    var p1, p2, p3, p4, p5, p6: PeerId

    # create five peers basePeerId + [1-5]
    require p1.init(basePeerId & "1")
    require p2.init(basePeerId & "2")
    require p3.init(basePeerId & "3")
    require p4.init(basePeerId & "4")
    require p5.init(basePeerId & "5")

    # peer6 is not part of the peerstore
    require p6.init(basePeerId & "6")

    # Peer1: Connected
    peerStore.addPeer(
      RemotePeerInfo.init(
        peerId = p1,
        addrs = @[MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()],
        protocols = @["/vac/waku/relay/2.0.0-beta1", "/vac/waku/store/2.0.0"],
        publicKey = generateEcdsaKeyPair().pubkey,
        agent = "nwaku",
        protoVersion = "protoVersion1",
        connectedness = Connected,
        disconnectTime = 0,
        origin = Discv5,
        direction = Inbound,
        lastFailedConn = Moment.init(1001, Second),
        numberFailedConn = 1,
      )
    )

    # Peer2: Connected
    peerStore.addPeer(
      RemotePeerInfo.init(
        peerId = p2,
        addrs = @[MultiAddress.init("/ip4/127.0.0.1/tcp/2").tryGet()],
        protocols = @["/vac/waku/relay/2.0.0", "/vac/waku/store/2.0.0"],
        publicKey = generateEcdsaKeyPair().pubkey,
        agent = "nwaku",
        protoVersion = "protoVersion2",
        connectedness = Connected,
        disconnectTime = 0,
        origin = Discv5,
        direction = Inbound,
        lastFailedConn = Moment.init(1002, Second),
        numberFailedConn = 2,
      )
    )

    # Peer3: Connected
    peerStore.addPeer(
      RemotePeerInfo.init(
        peerId = p3,
        addrs = @[MultiAddress.init("/ip4/127.0.0.1/tcp/3").tryGet()],
        protocols = @["/vac/waku/lightpush/2.0.0", "/vac/waku/store/2.0.0-beta1"],
        publicKey = generateEcdsaKeyPair().pubkey,
        agent = "gowaku",
        protoVersion = "protoVersion3",
        connectedness = Connected,
        disconnectTime = 0,
        origin = Discv5,
        direction = Inbound,
        lastFailedConn = Moment.init(1003, Second),
        numberFailedConn = 3,
      )
    )

    # Peer4: Added but never connected
    peerStore.addPeer(
      RemotePeerInfo.init(
        peerId = p4,
        addrs = @[MultiAddress.init("/ip4/127.0.0.1/tcp/4").tryGet()],
        protocols = @[],
        publicKey = generateEcdsaKeyPair().pubkey,
        agent = "",
        protoVersion = "",
        connectedness = NotConnected,
        disconnectTime = 0,
        origin = Discv5,
        direction = Inbound,
        lastFailedConn = Moment.init(1004, Second),
        numberFailedConn = 4,
      )
    )

    # Peer5: Connected
    peerStore.addPeer(
      RemotePeerInfo.init(
        peerId = p5,
        addrs = @[MultiAddress.init("/ip4/127.0.0.1/tcp/5").tryGet()],
        protocols = @["/vac/waku/swap/2.0.0", "/vac/waku/store/2.0.0-beta2"],
        publicKey = generateEcdsaKeyPair().pubkey,
        agent = "gowaku",
        protoVersion = "protoVersion5",
        connectedness = CanConnect,
        disconnectTime = 1000,
        origin = Discv5,
        direction = Outbound,
        lastFailedConn = Moment.init(1005, Second),
        numberFailedConn = 5,
      )
    )

  test "get() returns the correct StoredInfo for a given PeerId":
    # When
    let peer1 = peerStore.getPeer(p1)
    let peer6 = peerStore.getPeer(p6)

    # Then
    check:
      # regression on nim-libp2p fields
      peer1.peerId == p1
      peer1.addrs == @[MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()]
      peer1.protocols == @["/vac/waku/relay/2.0.0-beta1", "/vac/waku/store/2.0.0"]
      peer1.agent == "nwaku"
      peer1.protoVersion == "protoVersion1"

      # our extended fields
      peer1.connectedness == Connected
      peer1.disconnectTime == 0
      peer1.origin == Discv5
      peer1.numberFailedConn == 1
      peer1.lastFailedConn == Moment.init(1001, Second)

    check:
      # fields are empty, not part of the peerstore
      peer6.peerId == p6
      peer6.addrs.len == 0
      peer6.protocols.len == 0
      peer6.agent == default(string)
      peer6.protoVersion == default(string)
      peer6.connectedness == default(Connectedness)
      peer6.disconnectTime == default(int)
      peer6.origin == default(PeerOrigin)
      peer6.numberFailedConn == default(int)
      peer6.lastFailedConn == default(Moment)

  test "getPeer() lists the dialled address first and never the inbound source":
    let
      listenAddr = MultiAddress.init("/ip4/127.0.0.1/tcp/60001").tryGet()
      dialledAddr = MultiAddress.init("/ip4/127.0.0.1/tcp/60002").tryGet()
      sourceAddr = MultiAddress.init("/ip4/127.0.0.1/tcp/50123").tryGet()
    var outboundOnly, inboundOnly, inboundNoListen, both: PeerId
    require outboundOnly.init(basePeerId & "7")
    require inboundOnly.init(basePeerId & "8")
    require inboundNoListen.init(basePeerId & "9")
    require both.init(basePeerId & "A")

    # Outbound only: the node dialled the peer.
    peerStore[AddressBook][outboundOnly] = @[listenAddr]
    peerStore[LastSeenBook][outboundOnly] = Opt.some(dialledAddr)
    peerStore[LastSeenOutboundBook][outboundOnly] = Opt.some(dialledAddr)

    # Inbound only: identify gave the listen address.
    peerStore[AddressBook][inboundOnly] = @[listenAddr]
    peerStore[LastSeenBook][inboundOnly] = Opt.some(sourceAddr)

    # Inbound only, before identify: no listen address is known.
    peerStore[LastSeenBook][inboundNoListen] = Opt.some(sourceAddr)

    # Both: an inbound connection came after an outbound one.
    peerStore[AddressBook][both] = @[listenAddr]
    peerStore[LastSeenBook][both] = Opt.some(sourceAddr)
    peerStore[LastSeenOutboundBook][both] = Opt.some(dialledAddr)

    check:
      peerStore.getPeer(outboundOnly).addrs == @[dialledAddr, listenAddr]
      peerStore.getPeer(inboundOnly).addrs == @[listenAddr]
      peerStore.getPeer(inboundNoListen).addrs.len == 0
      peerStore.getPeer(both).addrs == @[dialledAddr, listenAddr]

  test "a peer known only by its relay routes has no direct address":
    let
      wildcard = MultiAddress.init("/ip4/0.0.0.0/tcp/60001").tryGet()
      direct = MultiAddress.init("/ip4/1.2.3.5/tcp/60001").tryGet()
      route =
        MultiAddress.init("/ip4/1.2.3.4/tcp/60001/p2p/" & $p1 & "/p2p-circuit").tryGet()

    peerStore[AddressBook][p6] = @[route, direct]
    check peerStore.hasDirectAddress(p6)

    peerStore[AddressBook][p6] = @[route, wildcard]
    check not peerStore.hasDirectAddress(p6)

    peerStore[LastSeenOutboundBook][p6] = Opt.some(route)
    check not peerStore.hasDirectAddress(p6)

    # The address that this node dialed stays when the peer announces only a wildcard.
    peerStore[LastSeenOutboundBook][p6] = Opt.some(direct)
    check peerStore.hasDirectAddress(p6)

  test "peers() returns all StoredInfo of the PeerStore":
    # When
    let allPeers = peerStore.peers()

    # Then
    check:
      allPeers.len == 5
      allPeers.anyIt(it.peerId == p1)
      allPeers.anyIt(it.peerId == p2)
      allPeers.anyIt(it.peerId == p3)
      allPeers.anyIt(it.peerId == p4)
      allPeers.anyIt(it.peerId == p5)

    let p3 = allPeers.filterIt(it.peerId == p3)[0]

    check:
      # regression on nim-libp2p fields
      p3.addrs == @[MultiAddress.init("/ip4/127.0.0.1/tcp/3").tryGet()]
      p3.protocols == @["/vac/waku/lightpush/2.0.0", "/vac/waku/store/2.0.0-beta1"]
      p3.agent == "gowaku"
      p3.protoVersion == "protoVersion3"

      # our extended fields
      p3.connectedness == Connected
      p3.disconnectTime == 0
      p3.origin == Discv5
      p3.numberFailedConn == 3
      p3.lastFailedConn == Moment.init(1003, Second)

  test "peers() skips peers known only by expired addresses":
    let
      ma = MultiAddress.init("/ip4/127.0.0.1/tcp/6").tryGet()
      expired = AddressEntry(
        address: ma,
        confidence: AddressConfidence.Low,
        lastUpdated: Moment.now() - peerStore[AddressBook].ttls.low - chronos.seconds(1),
      )

    # Only an address, as for a peer named in a Kademlia reply.
    peerStore[AddressBook].book[p6] = @[expired]
    # p1 is also in the other books, so it stays listed.
    peerStore[AddressBook].book[p1] = @[expired]
    check:
      not peerStore.peers().anyIt(it.peerId == p6)
      peerStore.peers().anyIt(it.peerId == p1)

    # A connected peer keeps its addresses past the TTL.
    peerStore.markPeerConnected(p6)
    check peerStore.peers().filterIt(it.peerId == p6).mapIt(it.addrs) == @[@[ma]]
    peerStore.markPeerDisconnected(p6)

    # Hearing about the peer again lists it again.
    peerStore[AddressBook].book[p6] = @[expired]
    check not peerStore.peers().anyIt(it.peerId == p6)
    peerStore[AddressBook].extend(p6, @[ma], AddressConfidence.Low)
    check peerStore.peers().anyIt(it.peerId == p6)

  test "getPeersByProtocol() returns all StoredInfo matching a specific protocol":
    # When
    let storePeers = peerStore.getPeersByProtocol("/vac/waku/store/2.0.0")
    let lpPeers = peerStore.getPeersByProtocol("/vac/waku/lightpush/2.0.0")

    # Then
    check:
      # Only p1 and p2 support that protocol
      storePeers.len == 2
      storePeers.anyIt(it.peerId == p1)
      storePeers.anyIt(it.peerId == p2)

    check:
      # Only p3 supports that protocol
      lpPeers.len == 1
      lpPeers.anyIt(it.peerId == p3)
      lpPeers[0].protocols ==
        @["/vac/waku/lightpush/2.0.0", "/vac/waku/store/2.0.0-beta1"]

  test "toRemotePeerInfo() converts a StoredInfo to a RemotePeerInfo":
    # Given
    let peer1 = peerStore.getPeer(p1)

    # Then
    check:
      peer1.peerId == p1
      peer1.addrs == @[MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()]
      peer1.protocols == @["/vac/waku/relay/2.0.0-beta1", "/vac/waku/store/2.0.0"]

  test "connectedness() returns the connection status of a given PeerId":
    check:
      # peers tracked in the peerstore
      peerStore.connectedness(p1) == Connected
      peerStore.connectedness(p2) == Connected
      peerStore.connectedness(p3) == Connected
      peerStore.connectedness(p4) == NotConnected
      peerStore.connectedness(p5) == CanConnect

      # peer not tracked in the peerstore
      peerStore.connectedness(p6) == NotConnected

  test "hasPeer() returns true if the peer supports a given protocol":
    check:
      peerStore.hasPeer(p1, "/vac/waku/relay/2.0.0-beta1")
      peerStore.hasPeer(p1, "/vac/waku/store/2.0.0")
      not peerStore.hasPeer(p1, "it-does-not-contain-this-protocol")

      peerStore.hasPeer(p2, "/vac/waku/relay/2.0.0")
      peerStore.hasPeer(p2, "/vac/waku/store/2.0.0")

      peerStore.hasPeer(p3, "/vac/waku/lightpush/2.0.0")
      peerStore.hasPeer(p3, "/vac/waku/store/2.0.0-beta1")

      # we have no knowledge of p4 supported protocols
      not peerStore.hasPeer(p4, "/vac/waku/lightpush/2.0.0")

      peerStore.hasPeer(p5, "/vac/waku/swap/2.0.0")
      peerStore.hasPeer(p5, "/vac/waku/store/2.0.0-beta2")
      not peerStore.hasPeer(p5, "another-protocol-not-contained")

      # peer 6 is not in the PeerStore
      not peerStore.hasPeer(p6, "/vac/waku/lightpush/2.0.0")

  test "hasPeers() returns true if any peer in the PeerStore supports a given protocol":
    check:
      peerStore.hasPeers("/vac/waku/relay/2.0.0-beta1")
      peerStore.hasPeers("/vac/waku/store/2.0.0")
      peerStore.hasPeers("/vac/waku/lightpush/2.0.0")
      not peerStore.hasPeers("/vac/waku/does-not-exist/2.0.0")

  test "getPeersByDirection()":
    # When
    let inPeers = peerStore.getPeersByDirection(Inbound)
    let outPeers = peerStore.getPeersByDirection(Outbound)

    # Then
    check:
      inPeers.len == 4
      outPeers.len == 1

  test "getDisconnectedPeers()":
    # When
    let disconnedtedPeers = peerStore.getDisconnectedPeers()

    # Then
    check:
      disconnedtedPeers.len == 2
      disconnedtedPeers.anyIt(it.peerId == p4)
      disconnedtedPeers.anyIt(it.peerId == p5)
      not disconnedtedPeers.anyIt(it.connectedness == Connected)

  test "hasConnectedPeers() returns true only when a peer is connected":
    # Given p1, p2 and p3 are connected
    check peerStore.hasConnectedPeers()

    # When no peer is connected
    for peer in peerStore.getConnectedPeers():
      peerStore[ConnectionBook][peer.peerId] = NotConnected

    # Then
    check not peerStore.hasConnectedPeers()

  test "del() successfully deletes waku custom books":
    # Given
    let peerStore = PeerStore.new(nil, capacity = 5)
    var p1: PeerId
    require p1.init("QmeuZJbXrszW2jdT7GdduSjQskPU3S7vvGWKtKgDfkDvW1")

    let remotePeer = RemotePeerInfo.init(
      peerId = p1,
      addrs = @[MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()],
      protocols = @["proto"],
      publicKey = generateEcdsaKeyPair().pubkey,
      agent = "agent",
      protoVersion = "version",
      lastFailedConn = Moment.init(getTime().toUnix, Second),
      numberFailedConn = 1,
      connectedness = Connected,
      disconnectTime = 0,
      origin = Discv5,
      direction = Inbound,
    )

    peerStore.addPeer(remotePeer)

    # When
    peerStore.delete(p1)

    # Then
    check:
      peerStore[AddressBook][p1] == newSeq[MultiAddress](0)
      peerStore[ProtoBook][p1] == newSeq[string](0)
      peerStore[KeyBook][p1] == default(crypto.PublicKey)
      peerStore[AgentBook][p1] == ""
      peerStore[ProtoVersionBook][p1] == ""
      peerStore[LastFailedConnBook][p1] == default(Moment)
      peerStore[NumberFailedConnBook][p1] == 0
      peerStore[ConnectionBook][p1] == default(Connectedness)
      peerStore[DisconnectBook][p1] == 0
      peerStore[SourceBook][p1] == default(PeerOrigin)
      peerStore[DirectionBook][p1] == default(PeerDirection)

  test "admitMixRecord() refuses a record older than the newest one admitted":
    let peerStore = PeerStore.new(nil, capacity = 5)
    var p1: PeerId
    require p1.init("QmeuZJbXrszW2jdT7GdduSjQskPU3S7vvGWKtKgDfkDvW1")

    check:
      peerStore.admitMixRecord(p1, 10)
      not peerStore.admitMixRecord(p1, 9)
      peerStore.admitMixRecord(p1, 10)
      peerStore.admitMixRecord(p1, 11)
      not peerStore.admitMixRecord(p1, 10)

    # A deleted peer starts again: nothing is known about its records.
    peerStore.delete(p1)
    check peerStore.admitMixRecord(p1, 1)

  test "pruneStaleEnrs() only drops stale, non-connected, discovered ENRs":
    let peerStore = PeerStore.new(nil, capacity = 5)
    let enrRecord =
      enr.Record.init(1, ethkeys.PrivateKey.random(ethkeys.newRng()[])).tryGet()
    var ids: array[3, PeerId]
    for i in 0 ..< 3:
      require ids[i].init(basePeerId & $(i + 1))

    # discovered + stale + not connected, discovered + stale + connected, static + stale
    let setups = [(Discv5, NotConnected), (Discv5, Connected), (Static, NotConnected)]
    for i in 0 ..< 3:
      peerStore.addPeer(
        RemotePeerInfo.init(
          peerId = ids[i],
          addrs = @[MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()],
          enr = Opt.some(enrRecord),
          publicKey = generateEcdsaKeyPair().pubkey,
          connectedness = setups[i][1],
          origin = setups[i][0],
        )
      )
      peerStore[ENRAliveBook][ids[i]] =
        Moment.now() - DiscoveredEnrTtl - chronos.seconds(1)

    check:
      peerStore.pruneStaleEnrs() == 1
      peerStore[ENRBook][ids[0]] == default(enr.Record)
      peerStore[ENRBook][ids[1]] == enrRecord
      peerStore[ENRBook][ids[2]] == enrRecord
      peerStore.hasFreshEnr(ids[1])
      not peerStore.hasFreshEnr(ids[2])

  test "knownShards prefers metadata shards over advertised shards":
    peerStore[AdvertisedShardBook][p6] = @[1'u16, 2'u16]
    check peerStore.knownShards(p6) == @[1'u16, 2'u16]

    peerStore.setShardInfo(p6, @[3'u16])
    check peerStore.knownShards(p6) == @[3'u16]

  test "hasDirectAddress checks LastSeenOutboundBook and AddressBook TTL":
    let ma = MultiAddress.init("/ip4/127.0.0.1/tcp/6").tryGet()
    check not peerStore.hasDirectAddress(p6)

    # An expired entry still sitting in AddressBook.book is not dialable.
    peerStore[AddressBook].book[p6] = @[
      AddressEntry(
        address: ma,
        confidence: AddressConfidence.Medium,
        lastUpdated:
          Moment.now() - peerStore[AddressBook].ttls.medium - chronos.seconds(1),
      )
    ]
    check:
      p6 in peerStore[AddressBook].book
      not peerStore.hasDirectAddress(p6)

    # LastSeenOutboundBook Opt.none stays undialable while Opt.some is dialable.
    peerStore[LastSeenOutboundBook][p6] = Opt.none(MultiAddress)
    check not peerStore.hasDirectAddress(p6)
    peerStore[LastSeenOutboundBook][p6] = Opt.some(ma)
    check peerStore.hasDirectAddress(p6)

    # A fresh AddressBook entry is dialable without LastSeenOutboundBook.
    peerStore[LastSeenOutboundBook][p6] = Opt.none(MultiAddress)
    peerStore[AddressBook][p6] = @[ma]
    check peerStore.hasDirectAddress(p6)

  test "keepNewerRecord preserves existing addresses on equal or older seqNo":
    let liveAddr = MultiAddress.init("/ip4/203.0.113.10/tcp/60001").tryGet()
    let cachedAddr = MultiAddress.init("/ip4/203.0.113.11/tcp/60001").tryGet()
    peerStore[ServiceRecordSeqBook][p6] = 10'u64
    peerStore[AddressBook][p6] = @[liveAddr]

    let sameSeq = RemotePeerInfo.init(p6, @[cachedAddr])
    peerStore.keepNewerRecord(sameSeq, 10'u64)
    check sameSeq.addrs == @[liveAddr]

    let newerSeq = RemotePeerInfo.init(p6, @[cachedAddr])
    peerStore.keepNewerRecord(newerSeq, 11'u64)
    check newerSeq.addrs == @[cachedAddr]
