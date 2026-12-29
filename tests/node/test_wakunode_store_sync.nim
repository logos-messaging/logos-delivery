{.used.}

import
  std/[net, sequtils, strutils],
  results,
  testutils/unittests,
  chronos,
  libp2p/crypto/crypto,
  libp2p/protocols/pubsub/gossipsub

import
  logos_delivery/waku/[
    waku_node,
    node/peer_manager,
    waku_core,
    waku_archive,
    waku_archive/archive_metrics,
    waku_archive/retention_policy/retention_policy_time,
    waku_store_sync,
    waku_store_sync/codec,
    rln/rln_plugin,
    rln/types as rln_types,
  ],
  ../waku_relay/utils,
  ../waku_archive/archive_utils,
  ../waku_store_sync/sync_utils,
  ../testlib/[wakucore, wakunode, testasync]

const
  listenIp = parseIpAddress("0.0.0.0")
  listenPort = Port(0)

proc newStoreSyncNode(
    driver: ArchiveDriver,
    retentionPolicies: seq[RetentionPolicy] = @[],
    storeSyncRelayJitter: uint32 = 0,
    maxMessageSize: int = int(DefaultMaxWakuMessageSize),
    quicEnabled = true,
): Future[WakuNode] {.async.} =
  ## A store node whose sync interval is long enough that only the test starts sessions.
  let node = newTestWakuNode(
    generateSecp256k1Key(), listenIp, listenPort, quicEnabled = quicEnabled
  )
  node.mountArchive(driver, retentionPolicies).isOkOr:
    raiseAssert error
  (
    await node.mountStoreSync(
      DefaultClusterId,
      @[DefaultShardId],
      storeSyncRange = 3600,
      storeSyncInterval = 300,
      storeSyncRelayJitter = storeSyncRelayJitter,
      maxMessageSize = maxMessageSize,
    )
  ).isOkOr:
    raiseAssert error
  return node

const NoVerdictProof = @[byte 9]

proc mountHistoricRln(
    node: WakuNode, validProof: seq[byte], disableValidation = false
) =
  ## Mounts an RLN backend whose historic validation accepts `validProof`, gives
  ## no verdict on `NoVerdictProof` and refuses every other proof.
  proc validate(
      message: WakuMessage
  ): Future[Result[rln_types.ValidationResult, RlnError]] {.async.} =
    if message.proof == NoVerdictProof:
      return err(RlnError.transient("no verdict"))
    if message.proof == validProof:
      return ok(rln_types.ValidationResult(verdict: ProofVerdict.Valid))
    return ok(rln_types.ValidationResult(verdict: ProofVerdict.Invalid))

  node.mountRln(
    RlnPlugin(name: "stub", validateHistoricProof: validate),
    RlnCommonConf(disableValidation: disableValidation),
  )

proc syncWith(node, peer: WakuNode): Future[Result[void, string]] {.async.} =
  return await node.wakuStoreReconciliation.storeSynchronization(
    Opt.some(peer.switch.peerInfo.toRemotePeerInfo())
  )

proc waitForTopicPeer(
    node: WakuNode, topic: PubsubTopic, peer: PeerId, timeout = 5.seconds
) {.async.} =
  ## Waits until the peer announced its subscription to the topic, so a publish reaches it.
  let deadline = Moment.now() + timeout
  while Moment.now() < deadline:
    for p in GossipSub(node.wakuRelay).gossipsub.getOrDefault(topic):
      if p.peerId == peer:
        return
    await sleepAsync(10.milliseconds)
  raiseAssert $peer & " never announced a subscription to " & topic

proc signalOn(hash: WakuMessageHash, fut: Future[void]): WakuRelayHandler =
  ## A relay handler that completes the future once it sees the message.
  return proc(topic: PubsubTopic, msg: WakuMessage) {.async, gcsafe.} =
    if computeMessageHash(topic, msg) == hash and not fut.finished():
      fut.complete()

suite "Waku Store Sync - End to End":
  var nodes {.threadvar.}: seq[WakuNode]

  asyncTeardown:
    await allFutures(nodes.mapIt(it.stop()))

  asyncTest "A node syncs what its peer's archive held before store sync was mounted":
    # Given a node whose archive already holds messages, and an empty node
    let
      msgs = @[
        fakeWakuMessage(@[byte 0]),
        fakeWakuMessage(@[byte 1]),
        fakeWakuMessage(@[byte 2]),
      ]
      hashes = msgs.mapIt(computeMessageHash(DefaultPubsubTopic, it))
      server = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, msgs)
      )
      client = await newStoreSyncNode(newSqliteArchiveDriver())
    nodes = @[server, client]
    await allFutures(nodes.mapIt(it.start()))

    # When the empty node syncs with it
    let res = await client.syncWith(server)

    # Then the empty node's archive holds the messages
    check res.isOk()
    checkUntilTimeout:
      await client.wakuArchive.holdsMessages(hashes)

  asyncTest "A message received through store sync is synced to the next peer":
    # Given a message only node A holds
    let
      msg = fakeWakuMessage()
      hash = computeMessageHash(DefaultPubsubTopic, msg)
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, @[msg])
      )
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
      nodeC = await newStoreSyncNode(newSqliteArchiveDriver())
    nodes = @[nodeA, nodeB, nodeC]
    await allFutures(nodes.mapIt(it.start()))

    # When B syncs with A, then C with B
    let resB = await nodeB.syncWith(nodeA)
    check resB.isOk()
    checkUntilTimeout:
      await nodeB.wakuArchive.holdsMessages(@[hash])

    let resC = await nodeC.syncWith(nodeB)

    # Then C's archive holds the message
    check resC.isOk()
    checkUntilTimeout:
      await nodeC.wakuArchive.holdsMessages(@[hash])

  asyncTest "A message received through store sync keeps its proof":
    # Given a message with a proof that only node A holds
    let
      proof = @[byte 1, 2, 3, 0, 255]
      msg = fakeWakuMessage(proof = proof)
      hash = computeMessageHash(DefaultPubsubTopic, msg)
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, @[msg])
      )
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
    nodes = @[nodeA, nodeB]
    await allFutures(nodes.mapIt(it.start()))

    # When B syncs with A
    let res = await nodeB.syncWith(nodeA)
    check res.isOk()
    checkUntilTimeout:
      await nodeB.wakuArchive.holdsMessages(@[hash])

    # Then the message in B's archive carries the proof
    let stored = (
      await nodeB.wakuArchive.findMessages(
        ArchiveQuery(includeData: true, hashes: @[hash], pageSize: 1)
      )
    ).expect("the archive query")
    check:
      stored.messages.len == 1
      stored.messages[0].proof == proof

  asyncTest "A node with RLN archives only the pushed message that has a valid proof":
    # Given four messages that only node A holds, of which one has a valid proof
    let
      validProof = @[byte 1, 2, 3]
      oldest = now() - 10.seconds.nanos
      invalid = fakeWakuMessage("invalid", ts = oldest, proof = @[byte 4])
      missing = fakeWakuMessage("missing", ts = oldest + 1)
      undecided = fakeWakuMessage("undecided", ts = oldest + 2, proof = NoVerdictProof)
      valid = fakeWakuMessage("valid", ts = oldest + 3, proof = validProof)
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(
          DefaultPubsubTopic, @[invalid, missing, undecided, valid]
        )
      )
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
    nodeB.mountHistoricRln(validProof)
    nodes = @[nodeA, nodeB]
    await allFutures(nodes.mapIt(it.start()))
    let refusedBefore = failureCount("refused")

    # When B syncs with A
    let res = await nodeB.syncWith(nodeA)
    check res.isOk()

    # Then B refuses three messages and archives the one with the valid proof
    checkUntilTimeout:
      failureCount("refused") == refusedBefore + 3
    checkUntilTimeout:
      await nodeB.wakuArchive.holdsMessages(
        @[computeMessageHash(DefaultPubsubTopic, valid)]
      )
    for refused in [invalid, missing, undecided]:
      check not await nodeB.wakuArchive.holdsMessages(
        @[computeMessageHash(DefaultPubsubTopic, refused)]
      )

  asyncTest "A node with RLN validation disabled archives a pushed message with an invalid proof":
    # Given a message with an invalid proof that only node A holds
    let
      msg = fakeWakuMessage(proof = @[byte 4])
      hash = computeMessageHash(DefaultPubsubTopic, msg)
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, @[msg])
      )
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
    nodeB.mountHistoricRln(@[byte 1, 2, 3], disableValidation = true)
    nodes = @[nodeA, nodeB]
    await allFutures(nodes.mapIt(it.start()))

    # When B syncs with A
    let res = await nodeB.syncWith(nodeA)
    check res.isOk()

    # Then B archives the message
    checkUntilTimeout:
      await nodeB.wakuArchive.holdsMessages(@[hash])

  asyncTest "One session gives two relay nodes each other's messages":
    # Given two relay nodes that each archived their own messages while not connected
    let
      nodeA = await newStoreSyncNode(newSqliteArchiveDriver())
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
    nodes = @[nodeA, nodeB]
    await allFutures(nodes.mapIt(it.mountRelay()))
    await allFutures(nodes.mapIt(it.start()))
    for node in nodes:
      node.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), noopRawHandler()).isOkOr:
        raiseAssert error

    let
      msgsA = @[
        fakeWakuMessage(@[byte 0]),
        fakeWakuMessage(@[byte 1]),
        fakeWakuMessage(@[byte 2]),
      ]
      msgsB = @[
        fakeWakuMessage(@[byte 3]),
        fakeWakuMessage(@[byte 4]),
        fakeWakuMessage(@[byte 5]),
      ]
      hashesA = msgsA.mapIt(computeMessageHash(DefaultPubsubTopic, it))
      hashesB = msgsB.mapIt(computeMessageHash(DefaultPubsubTopic, it))

    # With no peer the publish fails, after the node's own handler archived the message.
    for msg in msgsA:
      discard await nodeA.publish(Opt.some(DefaultPubsubTopic), msg)
    for msg in msgsB:
      discard await nodeB.publish(Opt.some(DefaultPubsubTopic), msg)
    checkUntilTimeout:
      await nodeA.wakuArchive.holdsMessages(hashesA)
      await nodeB.wakuArchive.holdsMessages(hashesB)

    let syncInsertsBefore = insertCount(syncIngress)

    # When they connect and A syncs with B
    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])
    let res = await nodeA.syncWith(nodeB)

    # Then both archives hold all six messages, each one a node lacked written by sync
    check res.isOk()
    checkUntilTimeout:
      await nodeA.wakuArchive.holdsMessages(hashesA & hashesB)
      await nodeB.wakuArchive.holdsMessages(hashesA & hashesB)
    check insertCount(syncIngress) == syncInsertsBefore + 6

  asyncTest "A relay message that the archive refused as late is repaired by sync":
    # Given node A holding a message that is 60 s old, and node B, which receives it
    # from A over relay while its archive refuses it as too old
    let
      stale = fakeWakuMessage(@[byte 0], ts = now() - 60.seconds.nanos)
      staleHash = computeMessageHash(DefaultPubsubTopic, stale)
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, @[stale])
      )
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
      received = newFuture[void]("received")
    nodes = @[nodeA, nodeB]
    await allFutures(nodes.mapIt(it.mountRelay()))
    await allFutures(nodes.mapIt(it.start()))
    nodeA.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), noopRawHandler()).isOkOr:
      raiseAssert error
    nodeB.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), signalOn(staleHash, received)
    ).isOkOr:
      raiseAssert error
    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])
    await nodeA.waitForTopicPeer(DefaultPubsubTopic, nodeB.switch.peerInfo.peerId)

    discard await nodeA.publish(Opt.some(DefaultPubsubTopic), stale)
    check await received.withTimeout(5.seconds)
    check not await nodeB.wakuArchive.holdsMessages(@[staleHash])

    # When B syncs with A
    check (await nodeB.syncWith(nodeA)).isOk()

    # Then B holds the message: the relay handler did not add it to B's sync index
    checkUntilTimeout:
      await nodeB.wakuArchive.holdsMessages(@[staleHash])

  asyncTest "A relay message that the archive stored is still offered to sync peers":
    # Given node A relaying a fresh message to node B, and node C, which has no relay
    let
      fresh = fakeWakuMessage(@[byte 1], ts = now())
      freshHash = computeMessageHash(DefaultPubsubTopic, fresh)
      nodeA = await newStoreSyncNode(newSqliteArchiveDriver())
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
      nodeC = await newStoreSyncNode(newSqliteArchiveDriver())
      received = newFuture[void]("received")
    nodes = @[nodeA, nodeB, nodeC]
    await allFutures(@[nodeA, nodeB].mapIt(it.mountRelay()))
    await allFutures(nodes.mapIt(it.start()))
    nodeA.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), noopRawHandler()).isOkOr:
      raiseAssert error
    nodeB.subscribe(
      (kind: PubsubSub, topic: DefaultPubsubTopic), signalOn(freshHash, received)
    ).isOkOr:
      raiseAssert error
    await nodeA.connectToNodes(@[nodeB.switch.peerInfo.toRemotePeerInfo()])
    await nodeA.waitForTopicPeer(DefaultPubsubTopic, nodeB.switch.peerInfo.peerId)

    discard await nodeA.publish(Opt.some(DefaultPubsubTopic), fresh)
    check await received.withTimeout(5.seconds)
    check await nodeB.wakuArchive.holdsMessages(@[freshHash])

    # When C syncs with B only
    check (await nodeC.syncWith(nodeB)).isOk()

    # Then C holds the message: B's relay handler indexed what its archive stored
    checkUntilTimeout:
      await nodeC.wakuArchive.holdsMessages(@[freshHash])

  asyncTest "A node that holds nothing gets every message of the peer that starts the session":
    # Given a node holding three messages, and an empty node
    let
      msgs = @[
        fakeWakuMessage(@[byte 0], ts = now() - 3.seconds.nanos),
        fakeWakuMessage(@[byte 1], ts = now() - 2.seconds.nanos),
        fakeWakuMessage(@[byte 2], ts = now() - 1.seconds.nanos),
      ]
      hashes = msgs.mapIt(computeMessageHash(DefaultPubsubTopic, it))
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, msgs)
      )
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
    nodes = @[nodeA, nodeB]
    await allFutures(nodes.mapIt(it.start()))

    let syncInsertsBefore = insertCount(syncIngress)

    # When the node that holds the messages starts the session
    let res = await nodeA.syncWith(nodeB)

    # Then the empty node learns what to accept in an extra round and archives all three
    check res.isOk()
    checkUntilTimeout:
      await nodeB.wakuArchive.holdsMessages(hashes)
    check insertCount(syncIngress) == syncInsertsBefore + 3

  asyncTest "A message pushed with no reconciliation round is not archived":
    # Given a store sync node, and a peer that only opens a transfer stream
    let
      node = await newStoreSyncNode(newSqliteArchiveDriver())
      peerSwitch = newTestSwitch()
      msg = fakeWakuMessage(@[byte 0], ts = now() - 1.seconds.nanos)
      hash = computeMessageHash(DefaultPubsubTopic, msg)
    nodes = @[node]
    await allFutures(node.start(), peerSwitch.start())
    let notRequestedBefore = failureCount("not_requested")

    # When the peer pushes a message that no round asked for
    let conn = await peerSwitch.dial(
      node.switch.peerInfo.peerId, node.switch.peerInfo.addrs, WakuTransferCodec
    )
    await conn.writeLp(
      WakuMessageAndTopic(pubsub: DefaultPubsubTopic, message: msg).encode()
    )

    # Then the node counts the message and does not archive it
    checkUntilTimeout:
      failureCount("not_requested") == notRequestedBefore + 1
    check not await node.wakuArchive.holdsMessages(@[hash])
    await conn.close()
    await peerSwitch.stop()

  asyncTest "The sync range is clamped to the archive's time retention":
    # Given a node whose time retention is shorter than the sync range plus jitter
    let node = newTestWakuNode(generateSecp256k1Key(), listenIp, listenPort)
    node.mountArchive(
      newSqliteArchiveDriver(), @[RetentionPolicy(TimeRetentionPolicy.new(1800))]
    ).isOkOr:
      raiseAssert error
    nodes = @[node]

    # When store sync is mounted with a 3600 s range and a 20 s relay jitter
    (
      await node.mountStoreSync(
        DefaultClusterId,
        @[DefaultShardId],
        storeSyncRange = 3600,
        storeSyncInterval = 300,
        storeSyncRelayJitter = 20,
        maxMessageSize = int(DefaultMaxWakuMessageSize),
      )
    ).isOkOr:
      raiseAssert error
    await node.start()

    # Then the effective range is the retention minus the jitter
    check node.wakuStoreReconciliation.getEffectiveSyncRange() == 1780.seconds

  asyncTest "The sync range stays as configured without a time retention":
    let node = await newStoreSyncNode(newSqliteArchiveDriver())
    nodes = @[node]
    await node.start()

    check node.wakuStoreReconciliation.getEffectiveSyncRange() == 3600.seconds

  asyncTest "A peer with a longer sync range does not push messages older than the node's window":
    # Given a node whose window is [now - 1800 s, now - 20 s], and a peer with the
    # default 3600 s range holding a message older than that window and one inside it
    let
      oldMsg = fakeWakuMessage(@[byte 0], ts = now() - 2000.seconds.nanos)
      recentMsg = fakeWakuMessage(@[byte 1], ts = now() - 100.seconds.nanos)
      oldHash = computeMessageHash(DefaultPubsubTopic, oldMsg)
      recentHash = computeMessageHash(DefaultPubsubTopic, recentMsg)
      node = await newStoreSyncNode(
        newSqliteArchiveDriver(),
        @[RetentionPolicy(TimeRetentionPolicy.new(1800))],
        storeSyncRelayJitter = 20,
      )
      peer = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, @[oldMsg, recentMsg])
      )
    nodes = @[node, peer]
    await allFutures(nodes.mapIt(it.start()))

    let syncInsertsBefore = insertCount(syncIngress)

    # When the peer starts a session with the node
    let res = await peer.syncWith(node)

    # Then the node's archive gets the recent message only
    check res.isOk()
    checkUntilTimeout:
      await node.wakuArchive.holdsMessages(@[recentHash])
    check:
      not await node.wakuArchive.holdsMessages(@[oldHash])
      insertCount(syncIngress) == syncInsertsBefore + 1

  asyncTest "Nodes with a raised max message size sync a message above the default read limit":
    # Given two nodes with a 200 KiB max message size, one holding a message that is
    # above the default read limit (150 KiB + 64 KiB) but within theirs, and three small ones
    let
      bigMsg = fakeWakuMessage(newSeq[byte](230_000), ts = now() - 4.seconds.nanos)
      smallMsgs = @[
        fakeWakuMessage(@[byte 0], ts = now() - 3.seconds.nanos),
        fakeWakuMessage(@[byte 1], ts = now() - 2.seconds.nanos),
        fakeWakuMessage(@[byte 2], ts = now() - 1.seconds.nanos),
      ]
      msgs = @[bigMsg] & smallMsgs
      hashes = msgs.mapIt(computeMessageHash(DefaultPubsubTopic, it))
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, msgs),
        maxMessageSize = 200 * 1024,
      )
      nodeB =
        await newStoreSyncNode(newSqliteArchiveDriver(), maxMessageSize = 200 * 1024)
    nodes = @[nodeA, nodeB]
    await allFutures(nodes.mapIt(it.start()))

    # When B syncs with A
    let res = await nodeB.syncWith(nodeA)

    # Then B's archive holds all four messages
    check res.isOk()
    checkUntilTimeout:
      await nodeB.wakuArchive.holdsMessages(hashes)

  asyncTest "Over TCP, a peer with the default limit refuses the large messages and a third peer still gets everything":
    # Given a 200 KiB node holding two messages above the default read limit and a small
    # one, an empty peer at the default limit and an empty 200 KiB peer, all over TCP
    let
      bigMsgs = @[
        fakeWakuMessage(newSeq[byte](230_000), ts = now() - 3.seconds.nanos),
        fakeWakuMessage(newSeq[byte](230_000), ts = now() - 2.seconds.nanos),
      ]
      smallMsg = fakeWakuMessage(@[byte 0], ts = now() - 1.seconds.nanos)
      bigHashes = bigMsgs.mapIt(computeMessageHash(DefaultPubsubTopic, it))
      smallHash = computeMessageHash(DefaultPubsubTopic, smallMsg)
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, bigMsgs & @[smallMsg]),
        maxMessageSize = 200 * 1024,
        quicEnabled = false,
      )
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver(), quicEnabled = false)
      nodeC = await newStoreSyncNode(
        newSqliteArchiveDriver(), maxMessageSize = 200 * 1024, quicEnabled = false
      )
    nodes = @[nodeA, nodeB, nodeC]
    await allFutures(nodes.mapIt(it.start()))

    # When B syncs with A, then C syncs with A
    let resB = await nodeB.syncWith(nodeA)
    let resC = await nodeC.syncWith(nodeA)

    # Then B holds the small message only and C holds all three
    check:
      resB.isOk()
      resC.isOk()
    checkUntilTimeout:
      await nodeB.wakuArchive.holdsMessages(@[smallHash])
      await nodeC.wakuArchive.holdsMessages(bigHashes & @[smallHash])
    for hash in bigHashes:
      check not await nodeB.wakuArchive.holdsMessages(@[hash])

  asyncTest "A node stopped while its store sync transfer writes to a peer over TCP completes its stop":
    # Given a node that archived three hundred 100 KB messages, and a peer connected to it over TCP
    let
      msgs = toSeq(0 ..< 300).mapIt(fakeWakuMessage(newSeq[byte](100_000)))
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, msgs)
      )
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
    nodes = @[nodeA, nodeB]
    await allFutures(nodes.mapIt(it.start()))
    check await nodeB.peerManager.connectPeer(
      RemotePeerInfo.init(
        nodeA.peerInfo.peerId, nodeA.peerInfo.addrs.filterIt("/quic-v1" notin $it)
      )
    )

    let sentBefore = transferCount(TransferDirection.Sent)

    # When the peer syncs with it, and the node is stopped once its transfer has sent a message
    let res = await nodeB.syncWith(nodeA)
    check res.isOk()
    checkUntilTimeoutCustom(10.seconds, 1.milliseconds):
      transferCount(TransferDirection.Sent) > sentBefore
    let stopping = nodeA.stop()

    # Then the stop completes before the node sent every message
    check:
      await stopping.join().withTimeout(3.seconds)
      transferCount(TransferDirection.Sent) < sentBefore + float64(msgs.len)
    nodes = @[nodeB]

  asyncTest "A node stopped while its store sync transfer writes to a peer over QUIC completes its stop":
    # Given a node that archived three hundred 100 KB messages, and a peer connected to it over QUIC
    let
      msgs = toSeq(0 ..< 300).mapIt(fakeWakuMessage(newSeq[byte](100_000)))
      nodeA = await newStoreSyncNode(
        await newArchiveDriverWithMessages(DefaultPubsubTopic, msgs)
      )
      nodeB = await newStoreSyncNode(newSqliteArchiveDriver())
    nodes = @[nodeA, nodeB]
    await allFutures(nodes.mapIt(it.start()))
    check await nodeB.peerManager.connectPeer(
      RemotePeerInfo.init(
        nodeA.peerInfo.peerId, nodeA.peerInfo.addrs.filterIt("/quic-v1" in $it)
      )
    )

    let sentBefore = transferCount(TransferDirection.Sent)

    # When the peer syncs with it, and the node is stopped once its transfer has sent a message
    let res = await nodeB.syncWith(nodeA)
    check res.isOk()
    checkUntilTimeoutCustom(10.seconds, 1.milliseconds):
      transferCount(TransferDirection.Sent) > sentBefore
    let stopping = nodeA.stop()

    # Then the stop completes before the node sent every message
    check:
      await stopping.join().withTimeout(3.seconds)
      transferCount(TransferDirection.Sent) < sentBefore + float64(msgs.len)
    nodes = @[nodeB]
