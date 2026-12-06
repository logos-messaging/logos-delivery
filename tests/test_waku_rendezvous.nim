{.used.}

import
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
from libp2p/protocols/rendezvous/protobuf import Register

import
  logos_delivery/waku/discovery/delivery_advert,
  logos_delivery/waku/waku_core/peers,
  logos_delivery/waku/waku_core/codecs,
  logos_delivery/waku/waku_core,
  logos_delivery/waku/node/waku_node,
  logos_delivery/waku/node/waku_node/relay,
  logos_delivery/waku/node/peer_manager/peer_manager,
  logos_delivery/waku/waku_rendezvous/protocol,
  logos_delivery/waku/waku_rendezvous/common,
  logos_delivery/waku/waku_rendezvous/waku_peer_record,
  logos_delivery/waku/waku_rendezvous/client,
  logos_delivery/waku/common/protobuf,
  ./testlib/[protobuf_errors, wakucore, wakunode]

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
    check SignedPayload[WakuPeerRecord].decode(signed.encode()).isErr()

procSuite "Waku Rendezvous":
  asyncTest "learns a compatible Mix hop through a registrar":
    let
      clusterId = 10.uint16
      node1 = newTestWakuNode(generateSecp256k1Key(), clusterId = clusterId)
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

    check:
      records.len == 1
      records[0].peerId == peerInfo1.peerId
      records[0].mixKey == node1.mixPubKeyHex().get()
      records[0].deliveryAdvert.len > 0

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
