{.used.}

import
  std/[base64, sequtils, strutils, tables],
  results,
  chronos,
  testutils/unittests,
  libp2p/crypto/crypto as libp2p_keys,
  libp2p/crypto/curve25519,
  libp2p/[peerid, multiaddress, switch, extended_peer_record],
  libp2p/extended_peer_record,
  libp2p/protocols/service_discovery/types as sd_types,
  libp2p_mix/mix_protocol
from std/times import getTime, toUnix

import
  logos_delivery/waku/discovery/waku_kademlia,
  logos_delivery/waku/discovery/delivery_advert,
  logos_delivery/waku/discovery/peer_discovery_interface,
  logos_delivery/waku/waku_enr/capabilities,
  logos_delivery/waku/discovery/signed_service_record,
  logos_delivery/waku/waku_core/peers,
  logos_delivery/waku/waku_core/codecs,
  logos_delivery/waku/node/peer_manager/waku_peer_store
import ../testlib/[wakucore, futures]
import ./utils as kad_utils

procSuite "Waku Kademlia service discovery":
  asyncTest "seed node starts with no bootstrap nodes":
    let
      switch = newTestSwitch()
      wk = kad_utils.newTestKademlia(
        switch,
        servicesToAdvertise =
          @[ServiceInfo(id: "/seed/svc/1.0.0", data: Opt.some(newSeq[byte]()))],
      )
    await switch.start()
    await wk.start()

    await sleepAsync(FUTURE_TIMEOUT)

    check:
      not wk.protocol.isNil()

    await wk.stop()
    await switch.stop()

  proc deliveryPayload(caps: CapabilitiesBitfield): seq[byte] =
    ## A `/logos/delivery` payload of cluster 0 with no shards.
    cast[seq[byte]](base64.encode(@[AdvertFormatVersion, 0'u8, 0'u8, byte(caps)]))

  const MixNodeCaps = CapabilitiesBitfield.init(relay = true, mix = true)

  proc evaluateKey(services: openArray[DiscoveredService]): Opt[Curve25519Key] =
    let eligibility = evaluateMixHopEligibility(services, 0)
    if eligibility.kind == MixHopEligibilityKind.Admit:
      return Opt.some(eligibility.key)
    return Opt.none(Curve25519Key)

  proc revokesKey(services: openArray[DiscoveredService]): bool =
    return evaluateMixHopEligibility(services, 0).kind == MixHopEligibilityKind.Remove

  suite "evaluateMixHopEligibility key":
    proc validKeyBytes(): seq[byte] =
      var b = newSeq[byte](Curve25519KeySize)
      for i in 0 ..< Curve25519KeySize:
        b[i] = byte(i)
      b

    proc services(
        caps: CapabilitiesBitfield, mixId: string, key: seq[byte]
    ): seq[DiscoveredService] =
      @[
        DiscoveredService(id: LogosDeliveryServiceId, data: deliveryPayload(caps)),
        DiscoveredService(id: mixId, data: key),
      ]

    test "a delivery record claiming relay and mix gives its key":
      let bytes = validKeyBytes()
      let res = evaluateKey(services(MixNodeCaps, MixProtocolID, bytes))
      require:
        res.isSome()
      check:
        res.get().getBytes() == intoCurve25519Key(bytes).getBytes()

    test "a mix key with no delivery service gives none":
      check evaluateKey(@[DiscoveredService(id: MixProtocolID, data: validKeyBytes())])
        .isNone()

    test "a delivery record that does not claim mix gives none":
      let caps = CapabilitiesBitfield.init(relay = true)
      check evaluateKey(services(caps, MixProtocolID, validKeyBytes())).isNone()

    test "a delivery record that claims mix without relay gives none":
      let caps = CapabilitiesBitfield.init(filter = true, mix = true)
      check evaluateKey(services(caps, MixProtocolID, validKeyBytes())).isNone()

    test "a delivery payload of another format version gives none":
      let payload = cast[seq[byte]](base64.encode(
        @[AdvertFormatVersion + 1, 0'u8, 0'u8, byte(MixNodeCaps)]
      ))
      check evaluateKey(
        @[
          DiscoveredService(id: LogosDeliveryServiceId, data: payload),
          DiscoveredService(id: MixProtocolID, data: validKeyBytes()),
        ]
      )
        .isNone()

    test "a delivery payload that is not base64 gives none":
      check evaluateKey(
        @[
          DiscoveredService(id: LogosDeliveryServiceId, data: @[0xff'u8, 0x00, 0x01]),
          DiscoveredService(id: MixProtocolID, data: validKeyBytes()),
        ]
      )
        .isNone()

    test "a key of the wrong length gives none":
      check evaluateKey(services(MixNodeCaps, MixProtocolID, @[0u8, 1u8, 2u8])).isNone()

    test "a key under another service id gives none":
      check evaluateKey(services(MixNodeCaps, "/foo/1.0.0", validKeyBytes())).isNone()

  suite "evaluateMixHopEligibility revocation":
    proc delivery(caps: CapabilitiesBitfield): DiscoveredService =
      DiscoveredService(id: LogosDeliveryServiceId, data: deliveryPayload(caps))

    proc mixKey(): DiscoveredService =
      DiscoveredService(id: MixProtocolID, data: newSeq[byte](Curve25519KeySize))

    test "a delivery record that claims no mix disclaims":
      check revokesKey(@[delivery(CapabilitiesBitfield.init(relay = true))])

    test "a delivery record that claims mix without relay disclaims":
      check revokesKey(
        @[delivery(CapabilitiesBitfield.init(filter = true, mix = true))]
      )

    test "a delivery record claiming relay and mix with its key does not":
      check not revokesKey(@[delivery(MixNodeCaps), mixKey()])

    test "a delivery record claiming relay and mix without a key does not":
      ## libp2p's own record of a mix node, as a random lookup returns it.
      check not revokesKey(@[delivery(MixNodeCaps)])

    test "a record with no delivery service does not":
      check:
        not revokesKey(@[])
        not revokesKey(@[DiscoveredService(id: "/other/1.0.0", data: @[1'u8])])

    test "a delivery payload it cannot read does not":
      check:
        not revokesKey(
          @[DiscoveredService(id: LogosDeliveryServiceId, data: @[0xff'u8, 0x00])]
        )
        not revokesKey(
          @[
            DiscoveredService(
              id: LogosDeliveryServiceId,
              data: cast[seq[byte]](base64.encode(
                @[AdvertFormatVersion + 1, 0'u8, 0'u8, 0'u8]
              )),
            )
          ]
        )

  suite "remotePeerInfoFrom":
    proc randomPeerId(): PeerId =
      PeerId.init(generateSecp256k1Key()).tryGet()

    proc testAddr(port: uint16): MultiAddress =
      MultiAddress.init("/ip4/127.0.0.1/tcp/" & $port).tryGet()

    proc mixService(data: seq[byte]): ServiceInfo =
      ServiceInfo(id: MixProtocolID, data: Opt.some(data))

    proc deliveryService(): ServiceInfo =
      ## What makes a record's mix key count: the delivery payload of a mix node.
      ServiceInfo(
        id: LogosDeliveryServiceId, data: Opt.some(deliveryPayload(MixNodeCaps))
      )

    proc validMixService(): ServiceInfo =
      var b = newSeq[byte](Curve25519KeySize)
      for i in 0 ..< Curve25519KeySize:
        b[i] = byte(i)
      mixService(b)

    test "empty addresses returns none":
      let record = buildExtendedPeerRecord(randomPeerId(), @[])
      check:
        remotePeerInfoFrom(record, 0).isNone()

    test "origin set to PeerOrigin.Kademlia":
      let
        pid = randomPeerId()
        record = buildExtendedPeerRecord(pid, @[testAddr(61600)])
        res = remotePeerInfoFrom(record, 0)
      require:
        res.isSome()
      let peerInfo = res.get()
      check:
        peerInfo.origin == PeerOrigin.Kademlia
        peerInfo.peerId == pid

    test "conversion leaves Mix key admission to processRecords":
      let
        record = buildExtendedPeerRecord(
          randomPeerId(), @[testAddr(61600)], @[deliveryService(), validMixService()]
        )
        res = remotePeerInfoFrom(record, 0)
      require res.isSome()
      check res.get().mixPubKey.isNone()

    test "addresses mapped correctly":
      let
        pid = randomPeerId()
        addrs = @[testAddr(61600), testAddr(61601), testAddr(61602)]
        record = buildExtendedPeerRecord(pid, addrs)
        res = remotePeerInfoFrom(record, 0)
      require:
        res.isSome()
      let peerInfo = res.get()
      check:
        peerInfo.addrs.len == 3
        peerInfo.addrs == addrs

    test "processRecords admits the first of multiple Mix service keys":
      let
        pid = randomPeerId()
        firstBytes = block:
          var b = newSeq[byte](Curve25519KeySize)
          for i in 0 ..< Curve25519KeySize:
            b[i] = byte(i)
          b
        secondBytes = block:
          var b = newSeq[byte](Curve25519KeySize)
          for i in 0 ..< Curve25519KeySize:
            b[i] = byte(i + 100)
          b
        record = buildExtendedPeerRecord(
          pid,
          @[testAddr(61600)],
          @[deliveryService(), mixService(firstBytes), mixService(secondBytes)],
        )
        wk = kad_utils.newTestKademlia(newTestSwitch())
        discovered = wk.processRecords(@[record], "test")
      require discovered.len == 1
      check discovered[0].mixPubKey.get().getBytes() == firstBytes

    proc storedMixKey(peerStore: PeerStore, pid: PeerId): Opt[Curve25519Key] =
      if pid in peerStore[MixPubKeyBook]:
        Opt.some(peerStore[MixPubKeyBook][pid])
      else:
        Opt.none(Curve25519Key)

    test "processRecords adds a peer with a Mix service and no delivery service without a key":
      let
        pid = randomPeerId()
        record = buildExtendedPeerRecord(pid, @[testAddr(61600)], @[validMixService()])
        wk = kad_utils.newTestKademlia(newTestSwitch())
        peerStore = wk.protocol.switch.peerStore
        discovered = wk.processRecords(@[record], "test")
      require discovered.len == 1
      check:
        discovered[0].peerId == pid
        discovered[0].mixPubKey.isNone()
        peerStore.peerExists(pid)
        peerStore.storedMixKey(pid).isNone()

    test "processRecords adds a peer with a wrong-length Mix key without storing a key":
      let
        pid = randomPeerId()
        badSvc = mixService(@[0'u8, 1'u8, 2'u8])
        record =
          buildExtendedPeerRecord(pid, @[testAddr(61600)], @[deliveryService(), badSvc])
        wk = kad_utils.newTestKademlia(newTestSwitch())
        peerStore = wk.protocol.switch.peerStore
        discovered = wk.processRecords(@[record], "test")
      require discovered.len == 1
      check:
        discovered[0].peerId == pid
        discovered[0].mixPubKey.isNone()
        peerStore.peerExists(pid)
        peerStore.storedMixKey(pid).isNone()

    proc mixNodeRecord(pid: PeerId): ExtendedPeerRecord =
      buildExtendedPeerRecord(
        pid, @[testAddr(61600)], @[deliveryService(), validMixService()]
      )

    proc kademliaWithMixPeer(pid: PeerId): WakuKademlia =
      ## A backend whose peer store holds `pid` as a mix node, learned from
      ## its delivery record.
      let wk = kad_utils.newTestKademlia(newTestSwitch())
      discard wk.processRecords(@[mixNodeRecord(pid)], "test")
      doAssert wk.protocol.switch.peerStore.storedMixKey(pid).isSome()
      wk

    test "a delivery record of another cluster returns none":
      let record = mixNodeRecord(randomPeerId())
      check:
        remotePeerInfoFrom(record, 0).isSome()
        remotePeerInfoFrom(record, 1).isNone()

    test "a delivery record of another cluster is refused":
      let
        pid = randomPeerId()
        wk = kad_utils.newTestKademlia(newTestSwitch(), ownClusterId = 1)
        peerStore = wk.protocol.switch.peerStore
      check:
        wk.processRecords(@[mixNodeRecord(pid)], "test").len == 0
        not peerStore.peerExists(pid)
        peerStore.storedMixKey(pid).isNone()

    test "a delivery record that claims no mix removes the stored key":
      ## The peer lost its Mix RLN membership and advertises as a delivery node.
      let
        pid = randomPeerId()
        wk = kademliaWithMixPeer(pid)
        plain = ServiceInfo(
          id: LogosDeliveryServiceId,
          data: Opt.some(deliveryPayload(CapabilitiesBitfield.init(relay = true))),
        )
      discard wk.processRecords(
        @[buildExtendedPeerRecord(pid, @[testAddr(61600)], @[plain])], "test"
      )
      check wk.protocol.switch.peerStore.storedMixKey(pid).isNone()

    test "a delivery record that claims mix without a key keeps the stored key":
      ## libp2p's own record of a mix node, which a random lookup returns: it
      ## lists the delivery service but not the `/mix/1.0.0` entry.
      let
        pid = randomPeerId()
        wk = kademliaWithMixPeer(pid)
      discard wk.processRecords(
        @[buildExtendedPeerRecord(pid, @[testAddr(61600)], @[deliveryService()])],
        "test",
      )
      check wk.protocol.switch.peerStore.storedMixKey(pid).isSome()

    test "a record with no delivery service keeps the stored key":
      let
        pid = randomPeerId()
        wk = kademliaWithMixPeer(pid)
      discard
        wk.processRecords(@[buildExtendedPeerRecord(pid, @[testAddr(61600)])], "test")
      check wk.protocol.switch.peerStore.storedMixKey(pid).isSome()

    test "an all-zero mix key leaves the stored key and sequence alone":
      let
        pid = randomPeerId()
        wk = kad_utils.newTestKademlia(newTestSwitch())
        peerStore = wk.protocol.switch.peerStore
      var record = mixNodeRecord(pid)
      record.seqNo = 10
      discard wk.processRecords(@[record], "test")
      let storedKey = peerStore.storedMixKey(pid)
      require storedKey.isSome()

      var zeroKey = buildExtendedPeerRecord(
        pid,
        @[testAddr(61600)],
        @[
          deliveryService(),
          ServiceInfo(
            id: MixProtocolID, data: Opt.some(newSeq[byte](Curve25519KeySize))
          ),
        ],
      )
      zeroKey.seqNo = 11
      discard wk.processRecords(@[zeroKey], "test")
      check:
        peerStore.storedMixKey(pid) == storedKey
        peerStore[MixRecordSeqBook][pid] == 10

    test "a foreign-cluster advert revokes older and equal-sequence mix eligibility":
      let
        pid = randomPeerId()
        wk = kad_utils.newTestKademlia(newTestSwitch())
        peerStore = wk.protocol.switch.peerStore
        foreign = ServiceInfo(
          id: LogosDeliveryServiceId,
          data: Opt.some(
            cast[seq[byte]](base64.encode(
              @[AdvertFormatVersion, 0'u8, 1'u8, byte(MixNodeCaps)]
            ))
          ),
        )
      var localRecord = mixNodeRecord(pid)
      localRecord.seqNo = 10
      var foreignRecord = buildExtendedPeerRecord(pid, @[testAddr(61600)], @[foreign])
      foreignRecord.seqNo = 9

      discard wk.processRecords(@[localRecord], "test")
      check wk.processRecords(@[foreignRecord], "test").len == 0
      check peerStore.storedMixKey(pid).isSome()

      foreignRecord.seqNo = 10
      check wk.processRecords(@[foreignRecord], "test").len == 0
      check peerStore.storedMixKey(pid).isNone()
      discard wk.processRecords(@[localRecord], "test")
      check peerStore.storedMixKey(pid).isNone()
      check peerStore.peerExists(pid)

      localRecord.seqNo = 11
      discard wk.processRecords(@[localRecord], "test")
      check peerStore.storedMixKey(pid).isSome()

    proc deliveryRecord(
        pid: PeerId, seqNo: uint64, address: MultiAddress, shard = 0'u16
    ): ExtendedPeerRecord =
      ## The record of a store node without Mix.
      let service = ServiceInfo(
        id: LogosDeliveryServiceId,
        data: Opt.some(
          encodeDeliveryAdvert(
            0, CapabilitiesBitfield.init(relay = true, store = true), [shard]
          )
        ),
      )
      var record = buildExtendedPeerRecord(pid, @[address], @[service])
      record.seqNo = seqNo
      return record

    test "an old record does not replace the addresses and shards of a newer one":
      let
        pid = randomPeerId()
        route = MultiAddress
          .init("/ip4/127.0.0.1/tcp/61601/p2p/" & $randomPeerId() & "/p2p-circuit")
          .tryGet()
        older = pid.deliveryRecord(10, testAddr(61600), shard = 0)
        newer = pid.deliveryRecord(11, route, shard = 1)
      for records in [@[older, newer], @[newer, older]]:
        let wk = kad_utils.newTestKademlia(newTestSwitch())
        let peerStore = wk.protocol.switch.peerStore
        let discovered = wk.processRecords(records, "test")
        check:
          discovered.len == 2
          discovered[^1].addrs == @[route]
          peerStore[AddressBook][pid] == @[route]
          peerStore[AdvertisedShardBook][pid] == @[1'u16]

    test "an old record still tells what the peer serves":
      let
        pid = randomPeerId()
        wk = kad_utils.newTestKademlia(newTestSwitch())
        peerStore = wk.protocol.switch.peerStore
        relayOnly = ServiceInfo(
          id: LogosDeliveryServiceId,
          data: Opt.some(deliveryPayload(CapabilitiesBitfield.init(relay = true))),
        )
      var newer = buildExtendedPeerRecord(pid, @[testAddr(61601)], @[relayOnly])
      newer.seqNo = 11
      discard wk.processRecords(@[newer], "test")
      check WakuStoreCodec notin peerStore[ProtoBook][pid]

      let discovered =
        wk.processRecords(@[pid.deliveryRecord(10, testAddr(61600))], "test")
      check:
        discovered.len == 1
        WakuStoreCodec in peerStore[ProtoBook][pid]
        peerStore[AddressBook][pid] == @[testAddr(61601)]

    test "a newer Rendezvous record hides no codec and no shard of a service record":
      ## A node signs its Rendezvous record again at each registration.
      ## Thus its number is higher than the one of a correct service record.
      let
        pid = randomPeerId()
        wk = kad_utils.newTestKademlia(newTestSwitch())
        peerStore = wk.protocol.switch.peerStore
      # What the Rendezvous client does with a record of this peer.
      check peerStore.admitMixRecord(pid, 20)
      peerStore.addPeer(RemotePeerInfo.init(pid, @[testAddr(61601)]))

      let record = pid.deliveryRecord(10, testAddr(61600), shard = 1)
      let discovered = wk.processRecords(@[record], "test")
      check:
        discovered.len == 1
        WakuStoreCodec in peerStore[ProtoBook][pid]
        peerStore[AdvertisedShardBook][pid] == @[1'u16]
        peerStore[AddressBook][pid] == @[testAddr(61601)]

    test "a service record gives the first addresses of a peer":
      ## A Rendezvous record can change the Mix key of a peer without addresses.
      let
        pid = randomPeerId()
        wk = kad_utils.newTestKademlia(newTestSwitch())
        peerStore = wk.protocol.switch.peerStore
      check peerStore.admitMixRecord(pid, 20)

      discard wk.processRecords(@[pid.deliveryRecord(10, testAddr(61600))], "test")
      check peerStore[AddressBook][pid] == @[testAddr(61600)]

    test "ordinary peer updates cannot write the mix key":
      let
        pid = randomPeerId()
        wk = kad_utils.newTestKademlia(newTestSwitch())
        peerStore = wk.protocol.switch.peerStore
        record = mixNodeRecord(pid)
      let peer = remotePeerInfoFrom(record, 0).get()
      peer.mixPubKey = Opt.some(intoCurve25519Key(validMixService().data.get()))
      peerStore.addPeer(peer)
      check peerStore.storedMixKey(pid).isNone()

      discard wk.processRecords(@[record], "test")
      peerStore.addPeer(
        RemotePeerInfo.init(
          pid, @[testAddr(61600)], protocols = @[LogosDeliveryServiceId]
        ),
        origin = PeerOrigin.Discv5,
      )
      check peerStore.storedMixKey(pid).isSome()

  suite "lookupServicePeers":
    asyncTest "returns err when protocol is nil":
      let
        switch = newTestSwitch()
        wk = kad_utils.newTestKademlia(switch)
      wk.protocol = nil
      let res = await wk.lookupServicePeers("/some/service/1.0.0")
      check:
        res.isErr()
        res.error.contains("service discovery not mounted")

    asyncTest "returns ok with empty seq when no advertisements":
      let
        switch = newTestSwitch()
        wk = kad_utils.newTestKademlia(switch)
      await switch.start()
      await wk.start()

      let res = await wk.lookupServicePeers("/nonexistent/service/1.0.0")
      check:
        res.isOk()
        res.value.len == 0

      await wk.stop()
      await switch.stop()

suite "Waku Kademlia advertises records this node signs":
  asyncTest "a record with the same content is not registered again":
    let switch = newTestSwitch()
    let wk = kad_utils.newTestKademlia(switch)
    await switch.start()
    await wk.start()
    defer:
      await wk.stop()
      await switch.stop()

    let service = ServiceInfo(id: "/test/service/1.0.0", data: Opt.some(@[1'u8]))
    proc signed(
        seqNo: uint64,
        key = switch.peerInfo.privateKey,
        port = 61600,
        extraServices: seq[ServiceInfo] = @[],
    ): seq[byte] =
      let address = MultiAddress.init("/ip4/127.0.0.1/tcp/" & $port).get()
      let record = ExtendedPeerRecord.init(
        PeerId.init(key).get(), @[address], seqNo, @[service] & extraServices
      )
      return SignedExtendedPeerRecord.init(key, record).get().encode()

    proc registeredAfter(advert: seq[byte]): seq[byte] =
      ## The record that libp2p registers after the node advertises `advert`.
      wk.addServiceToAdvertise(service, advert).expect("libp2p takes the record")
      return wk.protocol.advertiser.providedAdverts.getOrDefault(
        service.id.hashServiceId()
      ).bytes

    let mixKey = ServiceInfo(id: MixProtocolID, data: Opt.some(@[2'u8]))
    let first = signed(10)
    let changed = [
      signed(12, port = 61601),
      signed(13, port = 61601, extraServices = @[mixKey]),
      signed(14, key = generateSecp256k1Key(), port = 61601, extraServices = @[mixKey]),
    ]
    check:
      registeredAfter(first) == first
      registeredAfter(signed(11)) == first
      changed.allIt(registeredAfter(it) == it)

  asyncTest "a mix node is found under the delivery service, with its mix key":
    ## The in-process host does not leave the record to libp2p: it signs it,
    ## the same as the plugin host. A mix node registers the delivery service
    ## alone and lists its mix key in that record, so a lookup for the delivery
    ## service returns this node's identity and its key.
    ##
    ## Three nodes: a registrar R, the advertiser A and a looker B. A's advert
    ## has to reach R and B has to ask R. Registrations are scheduled when a
    ## service is added, towards the peers already in that service's table, so
    ## A adds its service only once it knows R.
    let disco = ServiceDiscoveryConfig.new()
    let switchR = newTestSwitch()
    let wkR = kad_utils.newTestKademlia(switchR, discoConfig = disco)
    await switchR.start()
    await wkR.start()
    let bootstrap = @[(switchR.peerInfo.peerId, switchR.peerInfo.addrs)]

    let switchA = newTestSwitch()
    let wkA = kad_utils.newTestKademlia(
      switchA, bootstrapNodes = bootstrap, discoConfig = disco
    )
    await switchA.start()
    await wkA.start()
    let switchB = newTestSwitch()
    let wkB = kad_utils.newTestKademlia(
      switchB, bootstrapNodes = bootstrap, discoConfig = disco
    )
    await switchB.start()
    await wkB.start()
    await sleepAsync(1.seconds) # A's service tables must hold R first

    let infoA = switchA.peerInfo
    var mixKey = newSeq[byte](Curve25519KeySize)
    for i in 0 ..< mixKey.len:
      mixKey[i] = byte(i)
    let payload = cast[seq[byte]](base64.encode(
      @[
        AdvertFormatVersion,
        0'u8,
        0'u8,
        byte(CapabilitiesBitfield.init(relay = true, mix = true)),
      ]
    ))
    wkA
      .addServiceToAdvertise(
        ServiceInfo(id: LogosDeliveryServiceId, data: Opt.some(payload)),
        signedServiceRecord(
          infoA,
          infoA.privateKey,
          infoA.addrs,
          LogosDeliveryServiceId,
          payload,
          @[DiscoveredService(id: MixProtocolID, data: mixKey)],
        )
          .expect("signs"),
      )
      .expect("libp2p takes the record")

    var delivery: seq[RemotePeerInfo]
    for _ in 0 ..< 30:
      await sleepAsync(500.milliseconds)
      let res = await wkB.lookupServicePeers(LogosDeliveryServiceId)
      if res.isOk() and res.get().len > 0:
        delivery = res.get()
        break
    require delivery.len == 1
    check:
      delivery[0].peerId == infoA.peerId
      delivery[0].protocols == @[LogosDeliveryServiceId, MixProtocolID, WakuRelayCodec]
      delivery[0].mixPubKey == Opt.some(intoCurve25519Key(mixKey))

    ## Mix is not a service of its own: nothing is filed under it.
    check (await wkB.lookupServicePeers(MixProtocolID)).expect("lookup").len == 0

    await wkB.stop()
    await wkA.stop()
    await wkR.stop()
    await switchB.stop()
    await switchA.stop()
    await switchR.stop()

  asyncTest "a record advertised again takes the place of the old one":
    ## A node that becomes ready to mix after it advertised itself advertises
    ## again, now with its mix key. Same three nodes as above.
    ##
    ## A registrar does not know that a registration replaces the same peer's
    ## ad: it makes it wait as it would a second node at that address. The
    ## address term is off here, so the test checks the replacement and does not
    ## sit out that wait.
    var disco = ServiceDiscoveryConfig.new()
    disco.ipSimCoefficient = 0
    let switchR = newTestSwitch()
    let wkR = kad_utils.newTestKademlia(switchR, discoConfig = disco)
    await switchR.start()
    await wkR.start()
    let bootstrap = @[(switchR.peerInfo.peerId, switchR.peerInfo.addrs)]

    let switchA = newTestSwitch()
    let wkA = kad_utils.newTestKademlia(
      switchA, bootstrapNodes = bootstrap, discoConfig = disco
    )
    await switchA.start()
    await wkA.start()
    let switchB = newTestSwitch()
    let wkB = kad_utils.newTestKademlia(
      switchB, bootstrapNodes = bootstrap, discoConfig = disco
    )
    await switchB.start()
    await wkB.start()
    await sleepAsync(1.seconds) # A's service tables must hold R first

    let infoA = switchA.peerInfo
    var mixKey = newSeq[byte](Curve25519KeySize)
    for i in 0 ..< mixKey.len:
      mixKey[i] = byte(i)

    proc advertise(mix: bool, key = mixKey) {.async.} =
      let payload = cast[seq[byte]](base64.encode(
        @[
          AdvertFormatVersion,
          0'u8,
          0'u8,
          byte(CapabilitiesBitfield.init(relay = true, mix = mix)),
        ]
      ))
      let extraServices =
        if mix:
          @[DiscoveredService(id: MixProtocolID, data: key)]
        else:
          @[]
      wkA
        .addServiceToAdvertise(
          ServiceInfo(id: LogosDeliveryServiceId, data: Opt.some(payload)),
          signedServiceRecord(
            infoA, infoA.privateKey, infoA.addrs, LogosDeliveryServiceId, payload,
            extraServices,
          )
            .expect("signs"),
        )
        .expect("libp2p takes the record")

    proc foundMixKey(): Future[Opt[Opt[Curve25519Key]]] {.async.} =
      ## The mix key B finds for A; the outer `none` when B does not find A.
      let res = await wkB.lookupServicePeers(LogosDeliveryServiceId)
      if res.isOk() and res.get().len > 0:
        return Opt.some(res.get()[0].mixPubKey)
      return Opt.none(Opt[Curve25519Key])

    await advertise(mix = false)
    var found = Opt.none(Opt[Curve25519Key])
    for _ in 0 ..< 30:
      await sleepAsync(500.milliseconds)
      found = await foundMixKey()
      if found.isSome():
        break
    require found.isSome()
    check found.get().isNone()

    # `observeMixRecord` lets revocation win equal-sequence ties.
    # Wait for the next Unix second so re-advertisement carries a newer `seqNo`.
    let revokedSeqNo = wkB.protocol.switch.peerStore[MixRecordSeqBook][infoA.peerId]
    for _ in 0 ..< 20:
      if getTime().toUnix().uint64 > revokedSeqNo:
        break
      await sleepAsync(100.milliseconds)
    require getTime().toUnix().uint64 > revokedSeqNo

    await advertise(mix = true)
    for _ in 0 ..< 60:
      await sleepAsync(500.milliseconds)
      found = await foundMixKey()
      if found.isSome() and found.get().isSome():
        break
    check found == Opt.some(Opt.some(intoCurve25519Key(mixKey)))

    ## A rotated mix key changes the record and leaves the delivery payload as
    ## it is, so the service that libp2p holds is the same one.
    var rotatedKey = mixKey
    rotatedKey[0] = 0xff'u8
    await advertise(mix = true, key = rotatedKey)
    for _ in 0 ..< 60:
      await sleepAsync(500.milliseconds)
      found = await foundMixKey()
      if found == Opt.some(Opt.some(intoCurve25519Key(rotatedKey))):
        break
    check found == Opt.some(Opt.some(intoCurve25519Key(rotatedKey)))

    ## A record libp2p refuses is reported, and the advertised one stays.
    let tooLarge = newSeq[byte](MaxServiceDataSize + 1)
    check wkA
      .addServiceToAdvertise(
        ServiceInfo(id: LogosDeliveryServiceId, data: Opt.some(tooLarge)), @[]
      )
      .isErr()
    await sleepAsync(2.seconds)
    check (await foundMixKey()) == Opt.some(Opt.some(intoCurve25519Key(rotatedKey)))

    await wkB.stop()
    await wkA.stop()
    await wkR.stop()
    await switchB.stop()
    await switchA.stop()
    await switchR.stop()
