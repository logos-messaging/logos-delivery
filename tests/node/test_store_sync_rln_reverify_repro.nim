{.used.}

## Reproducers for Store Sync RLN re-verification and refused-push amplification
## without any node restart (against `origin/master` after PR #4994).
##
## Both scenarios use real `WakuNode` instances, real SQLite archives, real
## libp2p `SyncReconciliation` + `SyncTransfer` streams, and real zerokit
## Groth16 proofs (`librln`), with zero restarts.

import
  std/[deques, net, sequtils],
  results,
  testutils/unittests,
  chronos,
  libp2p/crypto/crypto,
  brokers/broker_context
from std/times import epochTime

import
  logos_delivery/waku/[
    waku_node,
    waku_core,
    waku_archive,
    waku_store_sync,
    waku_store_sync/codec,
    rln/rln_plugin,
    rln/signal,
    rln/rln_evm/bindings,
    rln/rln_evm/rln_evm,
    rln/rln_evm/group_manager_base,
    rln/rln_evm/nonce_manager,
    rln/rln_evm/protocol_types,
    rln/rln_evm/wrappers,
    rln/rln_evm/constants,
    rln/rln_evm/conversion_utils,
  ],
  ../waku_archive/archive_utils,
  ../waku_store_sync/sync_utils,
  ../testlib/[wakucore, wakunode, testasync]

const
  listenIp = parseIpAddress("127.0.0.1")
  listenPort = Port(0)

type CountingGroth16GroupManager = ref object of RlnEvmGroupManagerBase
  verifyCalls: int
  verifyElapsedMs: float64

method verifyProof(
    g: CountingGroth16GroupManager,
    input: seq[byte],
    proof: protocol_types.RateLimitProof,
): Result[bool, string] {.gcsafe, raises: [].} =
  inc g.verifyCalls
  let t0 = epochTime()
  let res = verifyRlnProof(g.rlnInstance, proof, input, g.validRoots.items().toSeq())
  g.verifyElapsedMs += (epochTime() - t0) * 1000.0
  return res

method generateProof(
    g: CountingGroth16GroupManager,
    data: seq[byte],
    epoch: Epoch,
    messageId: MessageId,
    rlnIdentifier = DefaultRlnIdentifier,
): Future[Result[protocol_types.RateLimitProof, string]] {.async.} =
  let xCfr = ?hashToFieldLe(data)
  defer:
    ffi_cfr_free(xCfr)
  let x = ?cfrToBytesLe(xCfr)
  let extNullifier = ?generateExternalNullifier(epoch, rlnIdentifier)
  let witness = RLNWitnessInput(
    identity_secret: seqToField(g.idCredentials.get().idSecretHash),
    user_message_limit: uint64ToField(g.userMessageLimit.get()),
    message_id: uint64ToField(messageId),
    path_elements: newSeq[byte](20 * 32),
    identity_path_index: newSeq[byte](20),
    x: x,
    external_nullifier: extNullifier,
  )
  let proof = ?generateRlnProofWithWitness(g.rlnInstance, witness, epoch, rlnIdentifier)
  if proof.merkleRoot notin g.validRoots:
    g.validRoots.addLast(proof.merkleRoot)
  return ok(proof)

proc newRlnEvmWithManager(
    gm: CountingGroth16GroupManager, epochSizeSec: uint64 = 600
): RlnEvm =
  RlnEvm(
    groupManager: gm,
    nonceManager: NonceManager.init(nonceLimit = 100),
    reserveLock: newAsyncLock(),
    rlnEpochSizeSec: epochSizeSec,
    rlnMaxEpochGap: 2,
    rlnMaxTimestampGap: 20,
    rlnHistoricRangeSec: 3600,
    brokerCtx: Opt.some(NewBrokerContext()),
  )

proc newSyncNode(
    driver: ArchiveDriver,
    storeSyncRange: uint32 = 3600,
    storeSyncRelayJitter: uint32 = 20,
): Future[WakuNode] {.async.} =
  let node =
    newTestWakuNode(generateSecp256k1Key(), listenIp, listenPort, quicEnabled = false)
  node.mountArchive(driver, @[]).isOkOr:
    raiseAssert error
  (
    await node.mountStoreSync(
      DefaultClusterId,
      @[DefaultShardId],
      storeSyncRange = storeSyncRange,
      storeSyncInterval = 300,
      storeSyncRelayJitter = storeSyncRelayJitter,
      maxMessageSize = int(DefaultMaxWakuMessageSize),
    )
  ).isOkOr:
    raiseAssert error
  return node

proc syncWith(node, peer: WakuNode): Future[Result[void, string]] {.async.} =
  return await node.wakuStoreReconciliation.storeSynchronization(
    Opt.some(peer.switch.peerInfo.toRemotePeerInfo())
  )

proc makeRealProofMsg(
    gm: CountingGroth16GroupManager,
    rlnEvm: RlnEvm,
    payload: string,
    tsNs: Timestamp,
    messageId: MessageId,
): Future[WakuMessage] {.async.} =
  var msg = WakuMessage(
    payload: cast[seq[byte]](payload),
    contentTopic: DefaultContentTopic,
    timestamp: tsNs,
  )
  let epoch = rlnEvm.calcEpoch(float64(tsNs) / 1e9)
  let proof = (await gm.generateProof(msg.toRLNSignal(), epoch, messageId)).valueOr:
    raiseAssert "generateProof failed: " & error
  msg.proof = proof.encode()
  return msg

proc ingestIntoStore(
    node: WakuNode, msg: WakuMessage
): Future[WakuMessageHash] {.async.} =
  let hash = computeMessageHash(DefaultPubsubTopic, msg)
  (await node.wakuArchive.syncMessageIngress(hash, DefaultPubsubTopic, msg)).isOkOr:
    raiseAssert "syncMessageIngress failed: " & $error
  let id = SyncID(time: msg.timestamp, hash: hash)
  node.wakuStoreReconciliation.messageIngress(id, DefaultPubsubTopic)
  return hash

suite "Store Sync RLN - Re-Verification Without Restart Repro":
  var nodes {.threadvar.}: seq[WakuNode]

  asyncTeardown:
    await allFutures(nodes.mapIt(it.stop()))
    nodes = @[]

  asyncTest "Honest peers re-transfer and re-verify colliding nullifiers on every sync round (no restart)":
    ## Threat model: even when every synced message is RLN-protected and BOTH
    ## Store nodes are completely honest RLN-enforcing peers (no restarts, default
    ## 20s relay jitter, no raw sockets):
    ## 1. A spammer burns 1 membership (here 10 slots; up to 600/epoch on WakuRlnV2)
    ##    and splits colliding pairs (M_i, M'_i) across honest Store A and Store B.
    ## 2. In Round 1, Store A and Store B reconcile bidirectionally: each downloads
    ##    the other's 10 colliding messages, runs full Groth16 verification on all 10
    ##    (rln_evm.nim verifies the Groth16 proof before checkNullifier), detects
    ##    RateLimitViolation, and refuses them.
    ## 3. When 1 ordinary valid message syncs in each direction, Promises.releaseStale
    ##    marks Round 1 released and removes its pending placeholders immediately
    ##    (in production periodicSync, syncInterval == pendingTimeout == 5m also
    ##    releases Round 1 via Promises.isStale on the next tick with zero traffic).
    ## 4. Because Promises.promise (promises.nim:67-68) skips re-adding placeholders
    ##    while an earlier round from the same peer is released (for the entire
    ##    acceptWindow == effectiveRange), EVERY subsequent sync round immediately
    ##    re-requests, re-transfers, and re-runs full Groth16 verification on all
    ##    10 colliding messages on BOTH Store nodes with zero restarts.
    const
      CollidingSlots = 10
      PostReleaseRounds = 4

    let rlnInst = createRLNInstance().expect("createRLNInstance")
    let spammerCreds = membershipKeyGen().expect("spammer credentials")
    let honestCreds = membershipKeyGen().expect("honest credentials")

    let spammerGm = CountingGroth16GroupManager(
      idCredentials: Opt.some(spammerCreds),
      membershipIndex: Opt.some(MembershipIndex(0)),
      rlnInstance: rlnInst,
      userMessageLimit: Opt.some(UserMessageLimit(CollidingSlots)),
    )
    let honestGm = CountingGroth16GroupManager(
      idCredentials: Opt.some(honestCreds),
      membershipIndex: Opt.some(MembershipIndex(1)),
      rlnInstance: rlnInst,
      userMessageLimit: Opt.some(UserMessageLimit(CollidingSlots)),
    )
    let proofHelper = newRlnEvmWithManager(spammerGm)

    let tsBase = now() - 120.seconds.nanos
    var
      msgsA: seq[WakuMessage] = @[]
      msgsB: seq[WakuMessage] = @[]
      hashesA: seq[WakuMessageHash] = @[]
      hashesB: seq[WakuMessageHash] = @[]

    for slot in 0 ..< CollidingSlots:
      let ts = tsBase + int64(slot) * 1_000_000 # all in the same epoch
      let mA = await makeRealProofMsg(
        spammerGm, proofHelper, "slot-" & $slot & "-branch-A", ts, MessageId(slot)
      )
      let mB = await makeRealProofMsg(
        spammerGm, proofHelper, "slot-" & $slot & "-branch-B", ts, MessageId(slot)
      )
      let pA = protocol_types.RateLimitProof.init(mA.proof).get()
      let pB = protocol_types.RateLimitProof.init(mB.proof).get()
      check:
        pA.nullifier == pB.nullifier
        pA.epoch == pB.epoch
        pA.shareX != pB.shareX
      msgsA.add(mA)
      msgsB.add(mB)
      hashesA.add(computeMessageHash(DefaultPubsubTopic, mA))
      hashesB.add(computeMessageHash(DefaultPubsubTopic, mB))

    # Build verifiers for BOTH honest RLN-enforcing Store nodes
    let storeAGm = CountingGroth16GroupManager(
      idCredentials: Opt.some(honestCreds),
      membershipIndex: Opt.some(MembershipIndex(1)),
      rlnInstance: rlnInst,
      userMessageLimit: Opt.some(UserMessageLimit(CollidingSlots)),
      validRoots: spammerGm.validRoots,
    )
    let storeARln = newRlnEvmWithManager(storeAGm)

    let storeBGm = CountingGroth16GroupManager(
      idCredentials: Opt.some(honestCreds),
      membershipIndex: Opt.some(MembershipIndex(1)),
      rlnInstance: rlnInst,
      userMessageLimit: Opt.some(UserMessageLimit(CollidingSlots)),
      validRoots: spammerGm.validRoots,
    )
    let storeBRln = newRlnEvmWithManager(storeBGm)

    # Pre-seed Store A with M_0..M_9 and Store B with M'_0..M'_9 (as received on Relay)
    let storeA =
      await newSyncNode(await newArchiveDriverWithMessages(DefaultPubsubTopic, msgsA))
    for m in msgsA:
      let res = await storeARln.validateMessageAndUpdateLog(m, ValidationMode.Historic)
      check res == MessageValidationResult.Valid
    storeA.mountRln(storeARln.toRlnPlugin(), RlnCommonConf(disableValidation: false))

    let storeB =
      await newSyncNode(await newArchiveDriverWithMessages(DefaultPubsubTopic, msgsB))
    for m in msgsB:
      let res = await storeBRln.validateMessageAndUpdateLog(m, ValidationMode.Historic)
      check res == MessageValidationResult.Valid
    storeB.mountRln(storeBRln.toRlnPlugin(), RlnCommonConf(disableValidation: false))

    nodes = @[storeA, storeB]
    await allFutures(nodes.mapIt(it.start()))

    # Reset counters after initial Relay seeding so we measure Store Sync only
    storeAGm.verifyCalls = 0
    storeAGm.verifyElapsedMs = 0.0
    storeBGm.verifyCalls = 0
    storeBGm.verifyElapsedMs = 0.0
    let refusedStart = failureCount("refused")
    let transferRecvStart = transferCount(TransferDirection.Received)

    # Round 1: bidirectional sync — both Store A and Store B verify & refuse 10 colliding msgs
    check (await storeA.syncWith(storeB)).isOk()
    checkUntilTimeoutCustom(15.seconds, 10.milliseconds):
      failureCount("refused") >= refusedStart + float64(2 * CollidingSlots)

    # Normal bidirectional traffic: 1 ordinary valid message arrives on each Store node
    # (outside the 20s relay jitter window) and syncs to the peer, advancing newestDelivered
    # on both sides so Promises.releaseStale releases Round 1 immediately.
    let normalMsgA = await makeRealProofMsg(
      honestGm, proofHelper, "normal-traffic-A", now() - 35.seconds.nanos, MessageId(0)
    )
    let normalMsgB = await makeRealProofMsg(
      honestGm, proofHelper, "normal-traffic-B", now() - 30.seconds.nanos, MessageId(1)
    )
    for root in honestGm.validRoots:
      if root notin storeAGm.validRoots:
        storeAGm.validRoots.addLast(root)
      if root notin storeBGm.validRoots:
        storeBGm.validRoots.addLast(root)

    # Seed each node's nullifierLog for its locally received normal message without
    # counting local Relay validation in Store Sync verify counters.
    check (
      await storeARln.validateMessageAndUpdateLog(normalMsgA, ValidationMode.Historic)
    ) == MessageValidationResult.Valid
    dec storeAGm.verifyCalls
    check (
      await storeBRln.validateMessageAndUpdateLog(normalMsgB, ValidationMode.Historic)
    ) == MessageValidationResult.Valid
    dec storeBGm.verifyCalls

    let normalHashA = await storeA.ingestIntoStore(normalMsgA)
    let normalHashB = await storeB.ingestIntoStore(normalMsgB)
    check (await storeA.syncWith(storeB)).isOk()
    checkUntilTimeout:
      (await storeA.wakuArchive.holdsMessages(@[normalHashB])) and
        (await storeB.wakuArchive.holdsMessages(@[normalHashA]))

    # Subsequent bare sync rounds (no more normal traffic, no timeout wait, no restart):
    # every single round immediately re-transfers and re-verifies all 10 colliding msgs
    # on BOTH Store A and Store B.
    for extraRound in 1 .. PostReleaseRounds:
      let expectedRefused =
        refusedStart + float64((1 + extraRound) * 2 * CollidingSlots)
      check (await storeA.syncWith(storeB)).isOk()
      checkUntilTimeoutCustom(15.seconds, 10.milliseconds):
        failureCount("refused") >= expectedRefused

    let totalCollidingRounds = 1 + PostReleaseRounds
    let expectedPerNodeColliding = totalCollidingRounds * CollidingSlots
    let totalRefused = int(failureCount("refused") - refusedStart)
    let totalReceived =
      int(transferCount(TransferDirection.Received) - transferRecvStart)

    echo ">>> [Honest-Node Bidirectional Loop] ",
      CollidingSlots,
      " colliding msgs x ",
      totalCollidingRounds,
      " sync rounds (1 normal msg/side, 20s jitter, NO restart) -> StoreA=",
      storeAGm.verifyCalls,
      " (",
      int(storeAGm.verifyElapsedMs),
      " ms), StoreB=",
      storeBGm.verifyCalls,
      " (",
      int(storeBGm.verifyElapsedMs),
      " ms) full Groth16 verifies, refused=",
      totalRefused,
      ", transfer_received=",
      totalReceived

    check:
      totalRefused == 2 * expectedPerNodeColliding
      storeAGm.verifyCalls == expectedPerNodeColliding + 1
      storeBGm.verifyCalls == expectedPerNodeColliding + 1
      totalReceived >= 2 * (expectedPerNodeColliding + 1)
      not await storeA.wakuArchive.holdsMessages(hashesB)
      not await storeB.wakuArchive.holdsMessages(hashesA)

  asyncTest "Unsolicited single-stream refused-push replay triggers unbounded Groth16 verifications (no restart)":
    ## Even with ONE unsolicited inbound reconciliation request and ONE open
    ## WakuTransferCodec stream (no restart, bypassing --store-node / peer selection):
    ## 1. Any peer matching (cluster, shards) can dial victim on WakuReconciliationCodec
    ##    (peer.syncWith(victim)) to plant badHash into victim.promises.wanted for
    ##    the full acceptWindow (effectiveRange = 1h).
    ## 2. SyncTransfer.handler leaves a refused hash in promises.wanted and does not
    ##    close/reset the stream or rate-limit refusals, so replaying the same invalid
    ##    message N times executes N synchronous Groth16 verifications on the victim's
    ##    main Chronos thread.
    ## 3. No RLN membership is required in practice: zerokit's verify_with_roots runs
    ##    verify_zk_proof (full BN254 pairing) before checking x == proof_values.x(),
    ##    so any valid compressed BN254 proof bytes (e.g. from any Relay message)
    ##    paired with a public on-chain merkleRoot and current epoch triggers full
    ##    Groth16 verification.
    const ReplayCount = 50

    let rlnInst = createRLNInstance().expect("createRLNInstance")
    let creds = membershipKeyGen().expect("credentials")
    let gm = CountingGroth16GroupManager(
      idCredentials: Opt.some(creds),
      membershipIndex: Opt.some(MembershipIndex(0)),
      rlnInstance: rlnInst,
      userMessageLimit: Opt.some(UserMessageLimit(10)),
    )
    let rlnEvm = newRlnEvmWithManager(gm)

    let ts = now() - 60.seconds.nanos
    var badMsg =
      await makeRealProofMsg(gm, rlnEvm, "invalid-proof-replay", ts, MessageId(0))
    # Mutate payload (not proof bytes) so the BN254 proof always deserializes cleanly
    # and executes the full Groth16 pairing check before returning Invalid.
    badMsg.payload[0] = badMsg.payload[0] xor 0x01'u8
    let badHash = computeMessageHash(DefaultPubsubTopic, badMsg)

    let peer = await newSyncNode(
      await newArchiveDriverWithMessages(DefaultPubsubTopic, @[badMsg])
    )
    let victim = await newSyncNode(newSqliteArchiveDriver())
    victim.mountRln(rlnEvm.toRlnPlugin(), RlnCommonConf(disableValidation: false))
    nodes = @[peer, victim]
    await allFutures(nodes.mapIt(it.start()))

    let refusedStart = failureCount("refused")

    # 1) Unsolicited attacker-initiated reconciliation plants badHash into
    #    victim.promises.wanted without victim ever selecting or dialing peer.
    check (await peer.syncWith(victim)).isOk()
    checkUntilTimeout:
      failureCount("refused") >= refusedStart + 1

    # 2) Replay the exact same refused message 50 times on 1 open transfer stream
    let wireFrame =
      WakuMessageAndTopic(pubsub: DefaultPubsubTopic, message: badMsg).encode()
    let conn = await peer.switch.dial(
      victim.switch.peerInfo.peerId, victim.switch.peerInfo.addrs, WakuTransferCodec
    )
    for _ in 0 ..< ReplayCount:
      await conn.writeLp(wireFrame)
    await conn.close()

    checkUntilTimeoutCustom(30.seconds, 20.milliseconds):
      gm.verifyCalls >= ReplayCount + 1

    echo ">>> [Unsolicited Single-Stream Replay] 1 unsolicited hash + ",
      ReplayCount,
      " replays on 1 stream (NO restart) -> ",
      gm.verifyCalls,
      " full Groth16 verifications (",
      int(gm.verifyElapsedMs),
      " ms pure Groth16 CPU), refused=",
      int(failureCount("refused") - refusedStart)

    check:
      gm.verifyCalls >= ReplayCount + 1
      failureCount("refused") >= refusedStart + float64(ReplayCount + 1)
      not await victim.wakuArchive.holdsMessages(@[badHash])
