{.used.}

import
  std/[algorithm, importutils, sequtils, tables],
  results,
  chronos,
  stew/byteutils,
  testutils/unittests,
  libp2p/builders,
  libp2p/crypto/curve25519,
  libp2p/protocols/rendezvous,
  libp2p/signed_envelope,
  libp2p_mix/pool
from libp2p_mix/curve25519 import generateKeyPair
from libp2p/protocols/rendezvous/protobuf import
  DiscoverResponse, Message, MessageType, Register, ResponseStatus, decode, encode

import
  logos_delivery/waku/discovery/delivery_advert,
  logos_delivery/waku/waku_enr/capabilities,
  logos_delivery/waku/waku_core/peers,
  logos_delivery/waku/waku_core/codecs,
  logos_delivery/waku/waku_core,
  logos_delivery/waku/node/waku_node,
  logos_delivery/waku/node/waku_node/relay,
  logos_delivery/waku/node/peer_manager/peer_manager,
  logos_delivery/waku/waku_rendezvous/protocol {.all.},
  logos_delivery/waku/waku_rendezvous/common,
  logos_delivery/waku/waku_rendezvous/waku_peer_record,
  logos_delivery/waku/waku_rendezvous/client {.all.},
  logos_delivery/waku/common/protobuf,
  ./testlib/[protobuf_errors, quic_streams, wakucore, wakunode]

proc addRendezvousPeer(node: WakuNode, listener: StreamServer) =
  ## A rendezvous peer at `listener`'s address in `node`'s peer store.
  node.peerManager.addPeer(
    RemotePeerInfo.init(
      PeerId.init(generateSecp256k1Key()).tryGet(),
      @[
        MultiAddress.init("/ip4/127.0.0.1/tcp/" & $listener.localAddress().port).tryGet()
      ],
      protocols = @[WakuRendezVousCodec],
    )
  )

proc newMuteRendezvousPeer(requested: AsyncEvent, release: AsyncEvent): Switch =
  ## A switch serving the rendezvous codec that reads a request and never answers
  ## it, holding the stream open until `release` fires.
  proc hold(conn: Connection, proto: string) {.async: (raises: [CancelledError]).} =
    try:
      discard await conn.readLp(4096)
    except LPStreamError:
      return
    requested.fire()
    await release.wait()
    await conn.close()

  let switch = newTestSwitch()
  switch.mount(LPProtocol.new(codecs = @[WakuRendezVousCodec], handler = hold))
  return switch

proc addMuteRendezvousPeer(node: WakuNode, peer: Switch) =
  let peerInfo = peer.peerInfo.toRemotePeerInfo()
  peerInfo.protocols = @[WakuRendezVousCodec]
  node.peerManager.addPeer(peerInfo)

proc newRegistration(
    seqNo: uint64, ttl = Opt.some(60'u64), mixKey = "", key = generateSecp256k1Key()
): Register =
  let
    address = MultiAddress.init("/ip4/127.0.0.1/tcp/60000").get()
    record = WakuPeerRecord.init(PeerId.init(key).get(), seqNo, @[address], mixKey)
    signed = SignedPayload[WakuPeerRecord].init(key, record).get()
  return Register(ns: "ns", signedPeerRecord: signed.encode(), ttl: ttl)

suite "Records of a rendezvous lookup":
  test "newestRecords keeps newest valid records up to limit":
    let
      key = generateSecp256k1Key()
      other = newRegistration(7)
      noTtl = newRegistration(8, ttl = Opt.none(uint64))
      invalid = @[
        noTtl,
        newRegistration(9, ttl = Opt.some(61'u64)),
        Register(ns: "ns", signedPeerRecord: @[1'u8], ttl: Opt.some(60'u64)),
      ]
      valid = @[
        newRegistration(1, key = key),
        newRegistration(3, ttl = Opt.some(30'u64), mixKey = "short", key = key),
        newRegistration(3, mixKey = "long", key = key),
        newRegistration(2, key = key),
        other,
      ]
    for registrations in [invalid & valid, reversed(invalid & valid)]:
      let records = newestRecords(registrations, limit = 10, maxTTL = 60)
      check records.mapIt((it.seqNo, it.mixKey)).sorted() ==
        @[(3'u64, "long"), (7'u64, "")]

    let capped = newestRecords(invalid & other & valid, limit = 1, maxTTL = 60)
    check:
      capped.mapIt(it.seqNo) == @[7'u64]
      newestRecords(@[noTtl], limit = 1, maxTTL = high(uint64)).len == 0
    for limit in [0, -1]:
      check newestRecords(valid, limit, maxTTL = 60).len == 0

suite "mixPubKeyFromHex":
  test "wrong decoded length returns none":
    check:
      mixPubKeyFromHex("").isNone()
      mixPubKeyFromHex("ff").isNone()
      mixPubKeyFromHex("zz").isNone()
      mixPubKeyFromHex(byteutils.toHex(newSeq[byte](Curve25519KeySize - 1))).isNone()
      mixPubKeyFromHex(byteutils.toHex(newSeq[byte](Curve25519KeySize + 1))).isNone()

  test "32-byte hex is accepted, with or without 0x":
    var bytes = newSeq[byte](Curve25519KeySize)
    for i in 0 ..< bytes.len:
      bytes[i] = byte(i)
    let hex = byteutils.toHex(bytes)
    check:
      mixPubKeyFromHex(hex).get().getBytes() == bytes
      mixPubKeyFromHex("0x" & hex).get().getBytes() == bytes

suite "WakuPeerRecord codec":
  test "a record without addresses is refused":
    let peerId = PeerId.init(generateSecp256k1Key()).get()
    let record = WakuPeerRecord.init(peerId, seqNo = 1, addresses = @[], mixKey = "")
    let res = WakuPeerRecord.decode(record.encode())
    check:
      res.isErr()
      res.error == ProtobufError.missingRequiredField("addresses")

  test "a record without a peer id is refused":
    # Field 2 (seqNo 1) and field 3 (one address), and no field 1.
    let res = WakuPeerRecord.decode(hexToSeqByte("10011a08047f00000106ea60"))
    check:
      res.isErr()
      res.error == ProtobufError.missingRequiredField("peer_id")

  test "a record without a mix key decodes with an empty mix key":
    let peerId = PeerId.init(generateSecp256k1Key()).get()
    let address = MultiAddress.init("/ip4/127.0.0.1/tcp/60000").get()
    let record =
      WakuPeerRecord.init(peerId, seqNo = 1, addresses = @[address], mixKey = "")
    let res = WakuPeerRecord.decode(record.encode())
    check:
      res.isOk()
      res.get().mixKey == ""

  test "a delivery advert cannot exceed the service data limit":
    var record = WakuPeerRecord.init(
      PeerId.init(generateSecp256k1Key()).get(),
      addresses = @[MultiAddress.init("/ip4/127.0.0.1/tcp/60000").get()],
      mixKey = "",
    )
    record.deliveryAdvert = newSeq[byte](MaxAdvertLen)
    check WakuPeerRecord.decode(record.encode()).isOk()
    record.deliveryAdvert.add(0)
    let decoded = WakuPeerRecord.decode(record.encode())
    require decoded.isErr()
    check decoded.error == ProtobufError.invalidLengthField("deliveryAdvert")

  test "a signed record must identify its signer":
    let
      key = generateSecp256k1Key()
      address = MultiAddress.init("/ip4/127.0.0.1/tcp/60000").get()
      record = WakuPeerRecord.init(
        PeerId.init(generateSecp256k1Key()).get(), addresses = @[address], mixKey = ""
      )
      signed = SignedPayload[WakuPeerRecord].init(key, record).get()
      decoded = SignedPayload[WakuPeerRecord].decode(signed.encode())
    require decoded.isErr()
    check:
      decoded.error.kind == EnvelopeInvalidSignature
      decoded.error.msg == "peerId does not match signer"

procSuite "Waku Rendezvous":
  asyncTest "learns a compatible Mix hop through a registrar":
    let
      clusterId = 10.uint16
      node1Caps = CapabilitiesBitfield.init(relay = true, store = true, mix = true)
      node1 = newTestWakuNode(
        generateSecp256k1Key(), clusterId = clusterId, wakuFlags = Opt.some(node1Caps)
      )
      node2 = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
      node3 = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)

    let mixKey = generateKeyPair().expect("Mix key pair")
    require (
      await node1.mountMix(clusterId, mixKey.privateKey, @[], allowAllAddresses = true)
    ).isOk()
    require (await node1.mountRelay()).isOk()
    let clientMixKey = generateKeyPair().expect("client Mix key pair")
    require (
      await node3.mountMix(
        clusterId, clientMixKey.privateKey, @[], allowAllAddresses = true
      )
    ).isOk()
    await node3.mountRendezvousClient(clusterId)

    await allFutures(
      [
        node1.mountRendezvous(clusterId),
        node2.mountRendezvous(clusterId),
        node3.mountRendezvous(clusterId),
      ]
    )
    await allFutures([node1.start(), node2.start(), node3.start()])
    defer:
      await allFutures([node1.stop(), node2.stop(), node3.stop()])

    let peerInfo1 = node1.switch.peerInfo.toRemotePeerInfo()
    let peerInfo2 = node2.switch.peerInfo.toRemotePeerInfo()
    let peerInfo3 = node3.switch.peerInfo.toRemotePeerInfo()

    node1.peerManager.addPeer(peerInfo2)
    node2.peerManager.addPeer(peerInfo1)
    node2.peerManager.addPeer(peerInfo3)
    node3.peerManager.addPeer(peerInfo2)

    let foreignCluster = clusterId + 1
    # A registrar can file a record under a namespace chosen by the advertiser.
    # The namespace does not change the signed cluster in the record.
    require (
      await node1.wakuRendezvous.advertise(
        computeMixNamespace(foreignCluster), @[peerInfo2.peerId]
      )
    ).isOk()

    let res = await node1.wakuRendezvous.advertiseAll()
    assert res.isOk(), $res.error
    # Rendezvous Request API requires dialing first
    let connOpt =
      await node3.peerManager.dialPeer(peerInfo2.peerId, WakuRendezVousCodec)
    require:
      connOpt.isSome

    var records: seq[WakuPeerRecord]
    try:
      records = await rendezvous.request[WakuPeerRecord](
        node3.wakuRendezvous,
        Opt.some(computeMixNamespace(clusterId)),
        Opt.some(1),
        Opt.some(@[peerInfo2.peerId]),
      )
    except CatchableError as e:
      assert false, "Request failed with exception: " & e.msg

    require records.len == 1
    let advertCaps = advertisedCapabilities(records[0].deliveryAdvert)
    require advertCaps.isOk()
    check:
      records[0].peerId == peerInfo1.peerId
      records[0].mixKey == node1.mixPubKeyHex().get()
      records[0].deliveryAdvert.len > 0
      uint8(advertCaps.get()) == uint8(node1Caps)

    let foreignClient =
      WakuRendezVousClient.new(node3.switch, node3.peerManager, foreignCluster).get()
    require (await foreignClient.requestAll()).isOk()
    check:
      node3.switch.peerStore[MixRecordSeqBook][peerInfo1.peerId] > 0
      peerInfo1.peerId notin node3.switch.peerStore[MixPubKeyBook]

    # The two clients share node3's store for this test. Clear the synthetic
    # foreign-cluster decision before treating node3 as a local-cluster client.
    discard node3.switch.peerStore[MixRecordSeqBook].del(peerInfo1.peerId)
    require (await node3.wakuRendezvousClient.requestAll()).isOk()
    check node3.switch.peerStore[MixPubKeyBook][peerInfo1.peerId] == mixKey.publicKey

    let
      store = node3.switch.peerStore
      appliedSeqNo = store[MixRecordSeqBook][peerInfo1.peerId]
      namespace = computeMixNamespace(clusterId)
      legacySigner = generateSecp256k1Key()
      legacy = WakuPeerRecord.init(
        PeerId.init(legacySigner).get(),
        addresses = records[0].addresses,
        mixKey = records[0].mixKey,
      )
      legacySigned = SignedPayload[WakuPeerRecord].init(legacySigner, legacy).get()
    var keyless = records[0]
    keyless.seqNo = appliedSeqNo + 1
    keyless.mixKey = ""
    let keylessSigned = SignedPayload[WakuPeerRecord]
      .init(node1.switch.peerInfo.privateKey, keyless)
      .get()
    for signed in [legacySigned, keylessSigned]:
      require node2.wakuRendezvous
        .save(
          namespace,
          signed.data.peerId,
          Register(ns: namespace, signedPeerRecord: signed.encode()),
        )
        .isOk()

    # A fresh client asks without a discovery cookie. The legacy record
    # supplies addresses, and the newer keyless advert leaves the old key alone.
    let client =
      WakuRendezVousClient.new(node3.switch, node3.peerManager, clusterId).get()
    require (await client.requestAll()).isOk()
    check:
      store[AddressBook][legacy.peerId] == legacy.addresses
      legacy.peerId notin store[MixPubKeyBook]
      store[MixPubKeyBook][peerInfo1.peerId] == mixKey.publicKey
      store[MixRecordSeqBook][peerInfo1.peerId] == appliedSeqNo

    var stale = records[0]
    stale.seqNo = appliedSeqNo - 1
    stale.addresses = @[MultiAddress.init("/ip4/127.0.0.1/tcp/1").get()]
    let staleSigned =
      SignedPayload[WakuPeerRecord].init(node1.switch.peerInfo.privateKey, stale).get()
    require node2.wakuRendezvous
      .save(
        namespace,
        stale.peerId,
        Register(ns: namespace, signedPeerRecord: staleSigned.encode()),
      )
      .isOk()
    let freshClient =
      WakuRendezVousClient.new(node3.switch, node3.peerManager, clusterId).get()
    require (await freshClient.requestAll()).isOk()
    check:
      stale.addresses[0] notin store[AddressBook][stale.peerId]
      store[MixPubKeyBook][stale.peerId] == mixKey.publicKey

    # A Rendezvous record older than ServiceRecordSeqBook must not overwrite addresses.
    let newerAddr = MultiAddress.init("/ip4/203.0.113.99/tcp/60001").get()
    store[ServiceRecordSeqBook][peerInfo1.peerId] = appliedSeqNo + 10
    store[AddressBook][peerInfo1.peerId] = @[newerAddr]
    var fromRdv = records[0]
    fromRdv.seqNo = appliedSeqNo + 2
    fromRdv.addresses = @[MultiAddress.init("/ip4/127.0.0.1/tcp/2").get()]
    let fromRdvSigned = SignedPayload[WakuPeerRecord]
      .init(node1.switch.peerInfo.privateKey, fromRdv)
      .get()
    require node2.wakuRendezvous
      .save(
        namespace,
        fromRdv.peerId,
        Register(ns: namespace, signedPeerRecord: fromRdvSigned.encode()),
      )
      .isOk()
    let rdvClient =
      WakuRendezVousClient.new(node3.switch, node3.peerManager, clusterId).get()
    require (await rdvClient.requestAll()).isOk()
    check store[AddressBook][peerInfo1.peerId] == @[newerAddr]

  asyncTest "Rendezvous advert matches ENR capabilities and stays symmetric with mixKey":
    let
      clusterId = 10.uint16
      registrar = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
      requester = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
      # Relay+Store+Mix ENR without a mounted Mix key must clear Mix in the advert.
      noKeyNode = newTestWakuNode(
        generateSecp256k1Key(),
        clusterId = clusterId,
        wakuFlags =
          Opt.some(CapabilitiesBitfield.init(relay = true, store = true, mix = true)),
      )
      # Non-relay Store node keeps Store in the advert, matching Kademlia.
      storeOnlyCaps = CapabilitiesBitfield.init(store = true)
      storeOnlyNode = newTestWakuNode(
        generateSecp256k1Key(),
        clusterId = clusterId,
        wakuFlags = Opt.some(storeOnlyCaps),
      )
      # Relay+Mix node with empty ENR must omit mixKey rather than emit a contradiction.
      emptyEnrNode = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)

    require (await noKeyNode.mountRelay()).isOk()
    let emptyEnrKey = generateKeyPair().expect("Mix key pair")
    require (
      await emptyEnrNode.mountMix(
        clusterId, emptyEnrKey.privateKey, @[], allowAllAddresses = true
      )
    ).isOk()
    require (await emptyEnrNode.mountRelay()).isOk()

    await allFutures(
      [
        registrar.mountRendezvous(clusterId),
        requester.mountRendezvous(clusterId),
        noKeyNode.mountRendezvous(clusterId),
        storeOnlyNode.mountRendezvous(clusterId),
        emptyEnrNode.mountRendezvous(clusterId),
      ]
    )
    await allFutures(
      [
        registrar.start(),
        requester.start(),
        noKeyNode.start(),
        storeOnlyNode.start(),
        emptyEnrNode.start(),
      ]
    )
    defer:
      await allFutures(
        [
          registrar.stop(),
          requester.stop(),
          noKeyNode.stop(),
          storeOnlyNode.stop(),
          emptyEnrNode.stop(),
        ]
      )

    let regInfo = registrar.switch.peerInfo.toRemotePeerInfo()
    requester.peerManager.addPeer(regInfo)
    for advertiser in [noKeyNode, storeOnlyNode, emptyEnrNode]:
      advertiser.peerManager.addPeer(regInfo)
      require (await advertiser.wakuRendezvous.advertiseAll()).isOk()

    require (await requester.peerManager.dialPeer(regInfo.peerId, WakuRendezVousCodec)).isSome()
    let records = await rendezvous.request[WakuPeerRecord](
      requester.wakuRendezvous,
      Opt.some(computeMixNamespace(clusterId)),
      Opt.some(10),
      Opt.some(@[regInfo.peerId]),
    )
    require records.len == 3

    var byPeer = initTable[PeerId, WakuPeerRecord]()
    for rec in records:
      byPeer[rec.peerId] = rec

    let
      noKeyRec = byPeer[noKeyNode.switch.peerInfo.peerId]
      storeOnlyRec = byPeer[storeOnlyNode.switch.peerInfo.peerId]
      emptyEnrRec = byPeer[emptyEnrNode.switch.peerInfo.peerId]
      noKeyCaps = advertisedCapabilities(noKeyRec.deliveryAdvert)
      storeCaps = advertisedCapabilities(storeOnlyRec.deliveryAdvert)
      emptyCaps = advertisedCapabilities(emptyEnrRec.deliveryAdvert)
    require:
      noKeyCaps.isOk()
      storeCaps.isOk()
      emptyCaps.isOk()
    check:
      noKeyRec.mixKey == ""
      uint8(noKeyCaps.get()) ==
        uint8(CapabilitiesBitfield.init(relay = true, store = true))
      storeOnlyRec.mixKey == ""
      uint8(storeCaps.get()) == uint8(storeOnlyCaps)
      emptyEnrRec.mixKey == ""
      uint8(emptyCaps.get()) == 0'u8

  asyncTest "Rendezvous advertises configured shards before relay is active":
    ## Given: A node with configured shards but no relay subscriptions yet
    let
      clusterId = 10.uint16
      configuredShards = @[RelayShard(clusterId: clusterId, shardId: 0)]

    let node = newTestWakuNode(
      generateSecp256k1Key(), clusterId = clusterId, subscribeShards = @[0'u16]
    )

    ## When: Node mounts rendezvous with configured shards (before relay)
    await node.mountRendezvous(clusterId, configuredShards)
    await node.start()

    ## Then: The rendezvous protocol should be mounted successfully
    check:
      node.wakuRendezvous != nil

    # Verify that the protocol is running without errors
    # (shards are used internally by the getShardsGetter closure)
    let namespace = computeMixNamespace(clusterId)
    check:
      namespace.len > 0

    await node.stop()

  asyncTest "Rendezvous uses configured shards when relay not mounted":
    ## Given: A light client node with no relay protocol
    let
      clusterId = 10.uint16
      configuredShards = @[
        RelayShard(clusterId: clusterId, shardId: 0),
        RelayShard(clusterId: clusterId, shardId: 1),
      ]

    let lightClient = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)

    ## When: Node mounts rendezvous with configured shards (no relay mounted)
    await lightClient.mountRendezvous(clusterId, configuredShards)
    await lightClient.start()

    ## Then: Rendezvous should be mounted successfully without relay
    check:
      lightClient.wakuRendezvous != nil
      lightClient.wakuRelay == nil # Verify relay is not mounted

    # Verify the protocol is working (doesn't fail immediately)
    # advertiseAll requires peers,so we just check the protocol is initialized
    await sleepAsync(100.milliseconds)

    check:
      lightClient.wakuRendezvous != nil

    await lightClient.stop()

  asyncTest "Stop finishes during a rendezvous dial that never answers":
    let
      clusterId = 10.uint16
      node = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
    await node.mountRendezvous(clusterId)

    let accepted = newAsyncEvent()
    var held: StreamTransport
    proc mute(server: StreamServer, client: StreamTransport) {.async: (raises: []).} =
      held = client
      accepted.fire()

    let listener = createStreamServer(initTAddress("127.0.0.1:0"), mute, {ReuseAddr})
    listener.start()
    defer:
      await held.closeWait()
      listener.stop()
      await listener.closeWait()

    await node.start()
    node.addRendezvousPeer(listener)
    check await accepted.wait().withTimeout(DefaultRegistrationInterval + 5.seconds)

    let stopping = node.stop()
    check await stopping.join().withTimeout(5.seconds)

  asyncTest "A cancelled advertisement ends cancelled while the dial has not finished":
    let
      clusterId = 10.uint16
      node = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
    await node.mountRendezvous(clusterId)

    let accepted = newAsyncEvent()
    var held: StreamTransport
    proc mute(server: StreamServer, client: StreamTransport) {.async: (raises: []).} =
      held = client
      accepted.fire()

    let listener = createStreamServer(initTAddress("127.0.0.1:0"), mute, {ReuseAddr})
    listener.start()
    await node.start()
    defer:
      await node.stop()
      if not held.isNil():
        await held.closeWait()
      listener.stop()
      await listener.closeWait()
    node.addRendezvousPeer(listener)

    let advertising = node.wakuRendezvous.advertiseAll()
    check await accepted.wait().withTimeout(5.seconds)

    advertising.cancelSoon()
    check:
      await advertising.join().withTimeout(3.seconds)
      advertising.cancelled()

  asyncTest "A cancelled advertisement ends cancelled while the peer has not answered":
    let
      clusterId = 10.uint16
      node = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
      requested = newAsyncEvent()
      release = newAsyncEvent()
      peer = newMuteRendezvousPeer(requested, release)
    await node.mountRendezvous(clusterId)
    await allFutures(peer.start(), node.start())
    defer:
      release.fire()
      await allFutures(node.stop(), peer.stop())
    node.addMuteRendezvousPeer(peer)

    let advertising = node.wakuRendezvous.advertiseAll()
    check await requested.wait().withTimeout(5.seconds)

    advertising.cancelSoon()
    check:
      await advertising.join().withTimeout(3.seconds)
      advertising.cancelled()

  asyncTest "Stop finishes during a lookup the peer has not answered":
    privateAccess(WakuRendezVousClient)
    let
      clusterId = 10.uint16
      node = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
      requested = newAsyncEvent()
      release = newAsyncEvent()
      peer = newMuteRendezvousPeer(requested, release)
    await allFutures(peer.start(), node.start())
    defer:
      release.fire()
      await allFutures(node.stop(), peer.stop())
    node.addMuteRendezvousPeer(peer)

    let client = WakuRendezVousClient
      .new(node.switch, node.peerManager, clusterId)
      .expect("rendezvous client")
    client.requestInterval = 10.milliseconds
    await client.start()
    let asked = await requested.wait().withTimeout(5.seconds)
    check asked

    let stopped = await client.stopWait().join().withTimeout(3.seconds)
    check:
      stopped
      not client.isRunning()

  asyncTest "A lookup sends the cookie of the last response":
    let clusterId = 10.uint16
    # As in libp2p `request`, a cookie of 1000 bytes or more is not saved.
    for (size, next) in [
      (999, Opt.some(newSeq[byte](999))), (1000, Opt.none(seq[byte]))
    ]:
      block:
        let
          cookie = Opt.some(newSeq[byte](size))
          response = Message(
            msgType: MessageType.DiscoverResponse,
            discoverResponse:
              Opt.some(DiscoverResponse(status: ResponseStatus.Ok, cookie: cookie)),
          )
          requests = newAsyncQueue[seq[byte]]()
          node = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
          peer = newTestSwitch()
        peer.mount(
          newScriptedProtocol(
            WakuRendezVousCodec, repeat(encode(response), 2), requests
          )
        )
        await allFutures(peer.start(), node.start())
        defer:
          await allFutures(node.stop(), peer.stop())
        node.addMuteRendezvousPeer(peer)

        let client = WakuRendezVousClient
          .new(node.switch, node.peerManager, clusterId)
          .expect("rendezvous client")
        for expected in [Opt.none(seq[byte]), next]:
          let looked = await client.requestAll()
          check looked.isOk()
          let
            request = await requests.popFirst().wait(5.seconds)
            sent = Message.decode(request).expect("request").discover.expect("lookup")
          check:
            sent.ns == Opt.some(computeMixNamespace(clusterId))
            sent.limit == Opt.some(PeersRequestedCount.uint64)
            sent.cookie == expected

  asyncTest "Stop finishes during a registration the peer has not answered":
    let
      clusterId = 10.uint16
      node = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
      requested = newAsyncEvent()
      release = newAsyncEvent()
      peer = newMuteRendezvousPeer(requested, release)
    await node.mountRendezvous(clusterId)
    await allFutures(peer.start(), node.start())
    defer:
      release.fire()
      await peer.stop()
    node.addMuteRendezvousPeer(peer)
    check await requested.wait().withTimeout(DefaultRegistrationInterval + 5.seconds)

    let stopping = node.stop()
    check await stopping.join().withTimeout(5.seconds)

  asyncTest "Periodic registration backs off on failure and resets on success or restart":
    privateAccess(WakuRendezVous)
    let
      clusterId = 10.uint16
      node = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
      registrar = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
    await allFutures(
      [node.mountRendezvous(clusterId), registrar.mountRendezvous(clusterId)]
    )
    await allFutures([node.start(), registrar.start()])
    defer:
      await allFutures([node.stop(), registrar.stop()])

    check node.wakuRendezvous.registrationInterval == DefaultRegistrationInterval

    var intervals: seq[timer.Duration]
    for _ in 0 ..< 6:
      await node.wakuRendezvous.registerOnce()
      intervals.add(node.wakuRendezvous.registrationInterval)

    check intervals ==
      @[
        DefaultRegistrationInterval * 2,
        DefaultRegistrationInterval * 4,
        DefaultRegistrationInterval * 8,
        DefaultRegistrationInterval * 16,
        MaxRegistrationInterval,
        MaxRegistrationInterval,
      ]

    await node.wakuRendezvous.stop()
    await node.wakuRendezvous.start()
    check node.wakuRendezvous.registrationInterval == DefaultRegistrationInterval

    await node.wakuRendezvous.registerOnce()
    check node.wakuRendezvous.registrationInterval == DefaultRegistrationInterval * 2

    node.peerManager.addPeer(registrar.switch.peerInfo.toRemotePeerInfo())
    await node.wakuRendezvous.registerOnce()
    check node.wakuRendezvous.registrationInterval == DefaultRegistrationInterval
