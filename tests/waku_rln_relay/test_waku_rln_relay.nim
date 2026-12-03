{.used.}

import
  results,
  std/[os, algorithm],
  stew/byteutils,
  testutils/unittests,
  chronos,
  chronicles,
  stint,
  libp2p/crypto/crypto

import brokers/[broker_context, request_broker]
import logos_delivery/waku/persistency/persistency
from logos_delivery/waku/rln/types import ProofVerdict, MembershipStatus

import
  logos_delivery/waku/[
    waku_core,
    rln,
    rln/rln_evm/bindings,
    rln/rln_evm/api_proof,
    rln/protocol_metrics,
    waku_keystore,
  ],
  ./rln/waku_rln_relay_utils,
  ./utils_onchain,
  ../testlib/wakucore

from std/times import epochTime

suite "Waku rln relay":
  var manager {.threadVar.}: RlnEvmGroupManager

  setup:
    waitFor runSharedAnvil()
    manager = waitFor setupRlnEvm(deployContracts = false)

  test "ffi_extended_key_gen raw FFI":
    # When we call the raw key-generation FFI
    var vec = ffi_extended_key_gen()

    # Then it returns exactly 4 field elements
    # (idTrapdoor, idNullifier, idSecretHash, idCommitment — each 32 bytes)
    defer:
      ffi_vec_cfr_free(vec)
    check:
      int(ffi_vec_cfr_len(addr vec)) == 4

  test "membership Key Generation":
    let idCredentialsRes = membershipKeyGen()
    require:
      idCredentialsRes.isOk()

    let idCredential = idCredentialsRes.get()
    let empty = default(array[32, byte])
    check:
      idCredential.idTrapdoor.len == 32
      idCredential.idNullifier.len == 32
      idCredential.idSecretHash.len == 32
      idCredential.idCommitment.len == 32
      idCredential.idTrapdoor != empty
      idCredential.idNullifier != empty
      idCredential.idSecretHash != empty
      idCredential.idCommitment != empty

    info "the generated identity credential: ", idCredential

  test "poseidon hash utils":
    # create an RLN instance
    let rlnInstance = createRLNInstanceWrapper()
    require:
      rlnInstance.isOk()
    let rln = rlnInstance.get()

    # prepare the input — hex-decoded then reversed to little-endian field elements
    let
      left = hexToSeqByte(
          "126f4c026cd731979365f79bd345a46d673c5a3f6f588bdc718e6356d02b6fdc"
        )
        .reversed()
      right = hexToSeqByte(
          "1f0e5db2b69d599166ab16219a97b82b662085c93220382b39f9f911d3b943b1"
        )
        .reversed()

    let hashRes = poseidon(left, right)

    check:
      hashRes.isOk()
      "180543bc9afb81d9c2282df9c9946f87b4596cf6d3fec2cc32b6637427685353" ==
        hashRes.get().inHex()

  test "RateLimitProof Protobuf encode/init test":
    var
      proof: ZKSNARK
      merkleRoot: MerkleNode
      epoch: Epoch
      shareX: MerkleNode
      shareY: MerkleNode
      nullifier: Nullifier
      rlnIdentifier: RlnIdentifier

    # populate fields with dummy values
    for x in proof.mitems:
      x = 1
    for x in merkleRoot.mitems:
      x = 2
    for x in epoch.mitems:
      x = 3
    for x in shareX.mitems:
      x = 4
    for x in shareY.mitems:
      x = 5
    for x in nullifier.mitems:
      x = 6
    for x in rlnIdentifier.mitems:
      x = 7

    let
      rateLimitProof = RateLimitProof(
        proof: proof,
        merkleRoot: merkleRoot,
        epoch: epoch,
        shareX: shareX,
        shareY: shareY,
        nullifier: nullifier,
        rlnIdentifier: rlnIdentifier,
      )
      protobuf = rateLimitProof.encode()
      decodednsp = RateLimitProof.init(protobuf)

    require:
      decodednsp.isOk()
    check:
      decodednsp.value == rateLimitProof

  test "RateLimitProof converts to the RLN-API proof and back":
    var wire = RateLimitProof(rlnIdentifier: DefaultRlnIdentifier)
    for x in wire.proof.mitems:
      x = 1
    for x in wire.merkleRoot.mitems:
      x = 2
    for x in wire.epoch.mitems:
      x = 3
    for x in wire.shareX.mitems:
      x = 4
    for x in wire.shareY.mitems:
      x = 5
    for x in wire.nullifier.mitems:
      x = 6
    wire.externalNullifier =
      generateExternalNullifier(wire.epoch, wire.rlnIdentifier).tryGet()

    let api = wire.toApiProof().valueOr:
      raiseAssert $error
    check:
      api.proof == wire.proof
      api.root == wire.merkleRoot
      api.epoch == wire.epoch
      api.externalNullifier == wire.externalNullifier
      api.shareX == wire.shareX
      api.shareY == wire.shareY
      api.nullifier == wire.nullifier
      api.toWireProof(DefaultRlnIdentifier) == wire
      api.toWireProof(DefaultRlnIdentifier).encode() == wire.encode()

    # A received proof carries no external nullifier on the wire.
    let received = RateLimitProof.init(wire.encode()).valueOr:
      raiseAssert $error
    let receivedApi = received.toApiProof().valueOr:
      raiseAssert $error
    check:
      received.externalNullifier == default(ExternalNullifier)
      receivedApi.externalNullifier == wire.externalNullifier

  test "toEpoch and fromEpoch consistency check":
    # check edge cases
    let
      epoch = uint64.high # rln epoch
      epochBytes = epoch.toEpoch()
      decodedEpoch = epochBytes.fromEpoch()
    check:
      epoch == decodedEpoch
    info "encoded and decode time",
      epoch = epoch, epochBytes = epochBytes, decodedEpoch = decodedEpoch

  test "Epoch comparison, epoch1 > epoch2":
    # check edge cases
    let
      time1 = uint64.high
      time2 = uint64.high - 1
      epoch1 = time1.toEpoch()
      epoch2 = time2.toEpoch()
    check:
      absDiff(epoch1, epoch2) == uint64(1)
      absDiff(epoch2, epoch1) == uint64(1)

  test "updateLog and checkNullifier tests":
    let
      rln = RlnEvm()
      epoch = rln.getCurrentEpoch()

    #  create some dummy nullifiers and secret shares
    var nullifier1: Nullifier
    for index, x in nullifier1.mpairs:
      nullifier1[index] = 1
    var shareX1: MerkleNode
    for index, x in shareX1.mpairs:
      shareX1[index] = 1
    let shareY1 = shareX1

    var nullifier2: Nullifier
    for index, x in nullifier2.mpairs:
      nullifier2[index] = 2
    var shareX2: MerkleNode
    for index, x in shareX2.mpairs:
      shareX2[index] = 2
    let shareY2 = shareX2

    let nullifier3 = nullifier1
    var shareX3: MerkleNode
    for index, x in shareX3.mpairs:
      shareX3[index] = 3
    let shareY3 = shareX3

    proc encodeAndGetBuf(proof: RateLimitProof): seq[byte] =
      return proof.encode()

    let
      proof1 = RateLimitProof(
        epoch: epoch, nullifier: nullifier1, shareX: shareX1, shareY: shareY1
      )
      wm1 = WakuMessage(proof: proof1.encodeAndGetBuf())
      proof2 = RateLimitProof(
        epoch: epoch, nullifier: nullifier2, shareX: shareX2, shareY: shareY2
      )
      wm2 = WakuMessage(proof: proof2.encodeAndGetBuf())
      proof3 = RateLimitProof(
        epoch: epoch, nullifier: nullifier3, shareX: shareX3, shareY: shareY3
      )
      wm3 = WakuMessage(proof: proof3.encodeAndGetBuf())

    # the log is empty, so proof1's nullifier is unseen
    let proofMetadata1 = proof1.extractMetadata().tryGet()
    let check1 = rln.checkNullifier(epoch, proofMetadata1).valueOr:
      raiseAssert $error
    check check1 == NullifierCheck.Unseen
    discard rln.updateLog(epoch, proofMetadata1)

    # proof2's nullifier differs from proof1's
    let proofMetadata2 = proof2.extractMetadata().tryGet()
    let check2 = rln.checkNullifier(epoch, proofMetadata2).valueOr:
      raiseAssert $error
    check check2 == NullifierCheck.Unseen
    discard rln.updateLog(epoch, proofMetadata2)

    # proof1 again: same nullifier, same shareX
    let check1Again = rln.checkNullifier(epoch, proofMetadata1).valueOr:
      raiseAssert $error
    check check1Again == NullifierCheck.Retransmission

    # proof3 has proof1's nullifier with another shareX
    let check3 = rln.checkNullifier(epoch, proof3.extractMetadata().tryGet()).valueOr:
      raiseAssert $error
    check check3 == NullifierCheck.DoubleSignal

  asyncTest "validateMessageAndUpdateLog: against epoch gap":
    let index = MembershipIndex(5)

    let wakuRlnConfig = getWakuRlnConfig(manager = manager, index = index)
    var rln: RlnEvm
    lockNewGlobalBrokerContext:
      rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert $error

    let manager = cast[RlnEvmGroupManager](rln.groupManager)
    manager.receiptRetryStrategy = AnvilReceiptRetryStrategy
    let idCredentials = generateCredentials()

    (await manager.register(idCredentials, UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error

    let epoch1 = rln.getCurrentEpoch()

    # Create messages from the same peer and append RLN proof to them (except wm4)
    var
      wm1 = WakuMessage(payload: "Valid message".toBytes(), timestamp: now())
      # Another message in the same epoch as wm1, expected to break the rate limit
      wm2 = WakuMessage(payload: "Spam message".toBytes(), timestamp: now())

    await sleepAsync(1.seconds)
    let epoch2 = rln.getCurrentEpoch()

    var
      # wm3 points to the next epoch due to the sleep
      wm3 = WakuMessage(payload: "Valid message".toBytes(), timestamp: now())
      wm4 = WakuMessage(payload: "Invalid message".toBytes(), timestamp: now())

    # Append RLN proofs
    wm1 = (await rln.unsafeAppendRLNProof(wm1, epoch1, MessageId(1))).valueOr:
      raiseAssert $error
    wm2 = (await rln.unsafeAppendRLNProof(wm2, epoch1, MessageId(1))).valueOr:
      raiseAssert $error
    wm3 = (await rln.unsafeAppendRLNProof(wm3, epoch2, MessageId(3))).valueOr:
      raiseAssert $error

    # Validate messages
    let
      msgValidate1 = await rln.validateMessageAndUpdateLog(wm1)
      # wm2 is within the same epoch as wm1 → should be spam
      msgValidate2 = await rln.validateMessageAndUpdateLog(wm2)
      # wm3 is in the next epoch → should be valid
      msgValidate3 = await rln.validateMessageAndUpdateLog(wm3)
      # wm4 has no RLN proof → should be invalid
      msgValidate4 = await rln.validateMessageAndUpdateLog(wm4)

    check:
      msgValidate1 == MessageValidationResult.Valid
      msgValidate2 == MessageValidationResult.Spam
      msgValidate3 == MessageValidationResult.Valid
      msgValidate4 == MessageValidationResult.Invalid

  asyncTest "the same message validated twice is Duplicate, not Spam":
    let wakuRlnConfig = getWakuRlnConfig(manager = manager, index = MembershipIndex(5))
    var rln: RlnEvm
    lockNewGlobalBrokerContext:
      rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert $error

    let manager = cast[RlnEvmGroupManager](rln.groupManager)
    manager.receiptRetryStrategy = AnvilReceiptRetryStrategy
    (await manager.register(generateCredentials(), UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error

    var wm = WakuMessage(payload: "Valid message".toBytes(), timestamp: now())
    wm = (await rln.unsafeAppendRLNProof(wm, rln.getCurrentEpoch(), MessageId(1))).valueOr:
      raiseAssert $error

    check:
      (await rln.validateMessageAndUpdateLog(wm)) == MessageValidationResult.Valid
      (await rln.validateMessageAndUpdateLog(wm)) == MessageValidationResult.Duplicate

  asyncTest "a proof for another RLN identifier gets no budget of its own":
    let wakuRlnConfig = getWakuRlnConfig(manager = manager, index = MembershipIndex(5))
    var rln: RlnEvm
    lockNewGlobalBrokerContext:
      rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert $error

    let manager = cast[RlnEvmGroupManager](rln.groupManager)
    manager.receiptRetryStrategy = AnvilReceiptRetryStrategy
    (await manager.register(generateCredentials(), UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error

    # One timestamp, so that the three proofs share an epoch.
    let timestamp = now()
    let epoch = rln.calcEpoch(timestamp.float64 / 1e9)
    var
      first = WakuMessage(payload: "first".toBytes(), timestamp: timestamp)
      second = WakuMessage(payload: "second".toBytes(), timestamp: timestamp)
      third = WakuMessage(payload: "third".toBytes(), timestamp: timestamp)

    # All three proofs spend message id 1 of that epoch.
    first = (await rln.unsafeAppendRLNProof(first, epoch, MessageId(1))).valueOr:
      raiseAssert $error
    second = (await rln.unsafeAppendRLNProof(second, epoch, MessageId(1))).valueOr:
      raiseAssert $error
    var otherIdentifier = DefaultRlnIdentifier
    otherIdentifier[0] = otherIdentifier[0] xor 1
    let thirdProof = (
      await manager.generateProof(
        third.toRLNSignal(), epoch, MessageId(1), otherIdentifier
      )
    ).valueOr:
      raiseAssert $error
    third.proof = thirdProof.encode()

    check:
      (await rln.validateMessageAndUpdateLog(first)) == MessageValidationResult.Valid
      (await rln.validateMessageAndUpdateLog(second)) == MessageValidationResult.Spam
      (await rln.validateMessageAndUpdateLog(third)) == MessageValidationResult.Invalid

  asyncTest "validateProof judges an RLN-API proof without a WakuMessage":
    let wakuRlnConfig = getWakuRlnConfig(manager = manager, index = MembershipIndex(5))
    var rln: RlnEvm
    lockNewGlobalBrokerContext:
      rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert $error

    let manager = cast[RlnEvmGroupManager](rln.groupManager)
    manager.receiptRetryStrategy = AnvilReceiptRetryStrategy
    (await manager.register(generateCredentials(), UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error

    var wm = WakuMessage(payload: "Valid message".toBytes(), timestamp: now())
    wm = (await rln.unsafeAppendRLNProof(wm, rln.getCurrentEpoch(), MessageId(1))).valueOr:
      raiseAssert $error
    let proof = RateLimitProof.init(wm.proof).get().toApiProof().valueOr:
        raiseAssert $error
    let
      signal = wm.toRLNSignal()
      timestamp = uint64(wm.timestamp div 1_000_000_000)

    proc verdict(candidate: typeof(proof)): Future[ProofVerdict] {.async.} =
      let res = (await rln.validateProof(signal, timestamp, candidate)).valueOr:
        raiseAssert $error
      return res.verdict

    # An external nullifier that the epoch and RLN identifier do not produce.
    var otherNullifier = proof
    otherNullifier.externalNullifier[0] = otherNullifier.externalNullifier[0] xor 1

    check:
      (await verdict(otherNullifier)) == ProofVerdict.Invalid
      (await verdict(proof)) == ProofVerdict.Valid
      (await verdict(proof)) == ProofVerdict.Duplicate

  test "toMembershipStatus maps the contract's membership views":
    # A commitment without a membership also reads as expired, so the set
    # membership decides first.
    for expired in [false, true]:
      for inGracePeriod in [false, true]:
        check toMembershipStatus(false, expired, inGracePeriod) ==
          MembershipStatus.Erased
    check:
      toMembershipStatus(true, true, false) == MembershipStatus.Expired
      toMembershipStatus(true, true, true) == MembershipStatus.Expired
      toMembershipStatus(true, false, true) == MembershipStatus.GracePeriod
      toMembershipStatus(true, false, false) == MembershipStatus.Active

  asyncTest "getMembershipState is Unknown without credentials, then Active":
    let wakuRlnConfig = getWakuRlnConfig(manager = manager, index = MembershipIndex(5))
    var rln: RlnEvm
    lockNewGlobalBrokerContext:
      rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert $error

    proc status(): Future[MembershipStatus] {.async.} =
      let state = (await rln.getMembershipState()).valueOr:
        raiseAssert $error
      return state.status

    check (await status()) == MembershipStatus.Unknown

    let manager = cast[RlnEvmGroupManager](rln.groupManager)
    manager.receiptRetryStrategy = AnvilReceiptRetryStrategy
    (await manager.register(generateCredentials(), UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error

    check (await status()) == MembershipStatus.Active

  asyncTest "generateProof gives an RLN-API proof that validateProof accepts once":
    let ctx = NewBrokerContext()
    # generateProof saves every message id it draws, so it needs a persistency.
    let persistency = Persistency.new(InMemoryStoragePath).get()
    discard GetPersistency.reprovideIt(ctx):
      ok(persistency)
    defer:
      persistency.close()
      GetPersistency.clearProvider(ctx)

    let wakuRlnConfig = getWakuRlnConfig(manager = manager, index = MembershipIndex(5))
    let rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(ctx))).valueOr:
      raiseAssert $error

    let manager = cast[RlnEvmGroupManager](rln.groupManager)
    manager.receiptRetryStrategy = AnvilReceiptRetryStrategy
    (await manager.register(generateCredentials(), UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error
    discard await manager.updateRoots()
    manager.merkleProofCache = (await manager.fetchMerkleProofElements()).valueOr:
      raiseAssert error

    let
      signal = "Valid message".toBytes()
      timestamp = uint64(epochTime())
    let proof = (await rln.generateProof(signal, timestamp)).valueOr:
      raiseAssert $error

    proc verdict(): Future[ProofVerdict] {.async.} =
      let res = (await rln.validateProof(signal, timestamp, proof)).valueOr:
        raiseAssert $error
      return res.verdict

    check:
      (await verdict()) == ProofVerdict.Valid
      (await verdict()) == ProofVerdict.Duplicate

  asyncTest "validateMessageAndUpdateLog: against timestamp gap":
    let index = MembershipIndex(5)

    let wakuRlnConfig = getWakuRlnConfig(manager = manager, index = index)

    var rln: RlnEvm
    lockNewGlobalBrokerContext:
      rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert $error

    let manager = cast[RlnEvmGroupManager](rln.groupManager)
    manager.receiptRetryStrategy = AnvilReceiptRetryStrategy
    let idCredentials = generateCredentials()

    (await manager.register(idCredentials, UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error

    # usually it's 20 seconds but we set it to 1 for testing purposes which make the test faster
    rln.rlnMaxTimestampGap = 1

    var epoch = rln.getCurrentEpoch()

    var
      wm1 = WakuMessage(
        payload: "timestamp message".toBytes(),
        contentTopic: DefaultPubsubTopic,
        timestamp: now(),
      )
      wm2 = WakuMessage(
        payload: "timestamp message".toBytes(),
        contentTopic: DefaultPubsubTopic,
        timestamp: now(),
      )

    wm1 = (await rln.unsafeAppendRLNProof(wm1, epoch, MessageId(1))).valueOr:
      raiseAssert $error

    wm2 = (await rln.unsafeAppendRLNProof(wm2, epoch, MessageId(2))).valueOr:
      raiseAssert $error

    # validate the first message because it's timestamp is the same as the generated timestamp
    let msgValidate1 = await rln.validateMessageAndUpdateLog(wm1)

    # wait for 2 seconds to make the timestamp different from generated timestamp
    await sleepAsync(2.seconds)

    let msgValidate2 = await rln.validateMessageAndUpdateLog(wm2)

    check:
      msgValidate1 == MessageValidationResult.Valid
      msgValidate2 == MessageValidationResult.Invalid

  asyncTest "multiple senders with same external nullifier":
    let index1 = MembershipIndex(5)
    let rlnConf1 = getWakuRlnConfig(manager = manager, index = index1)
    var wakuRlnRelay1: RlnEvm
    lockNewGlobalBrokerContext:
      wakuRlnRelay1 = (await RlnEvm.new(rlnConf1, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert "failed to create waku rln relay: " & $error

    let manager1 = cast[RlnEvmGroupManager](wakuRlnRelay1.groupManager)
    manager1.receiptRetryStrategy = AnvilReceiptRetryStrategy
    let idCredentials1 = generateCredentials()

    (await manager1.register(idCredentials1, UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error

    let index2 = MembershipIndex(6)
    let rlnConf2 = getWakuRlnConfig(manager = manager, index = index2)
    var wakuRlnRelay2: RlnEvm
    lockNewGlobalBrokerContext:
      wakuRlnRelay2 = (await RlnEvm.new(rlnConf2, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert "failed to create waku rln relay: " & $error

    let manager2 = cast[RlnEvmGroupManager](wakuRlnRelay2.groupManager)
    manager2.receiptRetryStrategy = AnvilReceiptRetryStrategy
    let idCredentials2 = generateCredentials()

    (await manager2.register(idCredentials2, UserMessageLimit(20))).isOkOr:
      assert false, "error returned when calling register: " & error

    # get the current epoch time
    let epoch = wakuRlnRelay1.getCurrentEpoch()

    #  create messages from different peers and append rln proofs to them
    var
      wm1 =
        WakuMessage(payload: "Valid message from sender 1".toBytes(), timestamp: now())
      # another message in the same epoch as wm1, it will break the messaging rate limit
      wm2 =
        WakuMessage(payload: "Valid message from sender 2".toBytes(), timestamp: now())

    wm1 = (await wakuRlnRelay1.unsafeAppendRLNProof(wm1, epoch, MessageId(1))).valueOr:
      raiseAssert $error
    wm2 = (await wakuRlnRelay2.unsafeAppendRLNProof(wm2, epoch, MessageId(1))).valueOr:
      raiseAssert $error

    let
      msgValidate1 = await wakuRlnRelay1.validateMessageAndUpdateLog(wm1)
      msgValidate2 = await wakuRlnRelay1.validateMessageAndUpdateLog(wm2)

    check:
      msgValidate1 == MessageValidationResult.Valid
      msgValidate2 == MessageValidationResult.Valid

  test "toIDCommitment and toUInt256":
    let idCredentialRes = membershipKeyGen()
    require:
      idCredentialRes.isOk()

    let idCredential = idCredentialRes.get()

    # convert the idCommitment to UInt256
    let idCUInt = idCredential.idCommitment.toUInt256()
    # convert the UInt256 back to ICommitment
    let idCommitment = toIDCommitment(idCUInt)

    # check that the conversion has not distorted the original value
    check:
      idCredential.idCommitment == idCommitment

  test "Read/Write RLN credentials":
    let idCredentialRes = membershipKeyGen()
    require:
      idCredentialRes.isOk()

    let idCredential = idCredentialRes.get()
    let empty = default(array[32, byte])
    require:
      idCredential.idTrapdoor.len == 32
      idCredential.idNullifier.len == 32
      idCredential.idSecretHash.len == 32
      idCredential.idCommitment.len == 32
      idCredential.idTrapdoor != empty
      idCredential.idNullifier != empty
      idCredential.idSecretHash != empty
      idCredential.idCommitment != empty

    info "the generated identity credential: ", idCredential

    let index = MembershipIndex(1)

    let keystoreMembership = KeystoreMembership(
      membershipContract: MembershipContract(
        chainId: "5", address: "0x0123456789012345678901234567890123456789"
      ),
      treeIndex: index,
      identityCredential: idCredential,
    )
    let password = "%m0um0ucoW%"

    let filepath = "./testRLNCredentials.txt"
    defer:
      removeFile(filepath)

    # Write RLN credentials
    require:
      addMembershipCredentials(
        path = filepath,
        membership = keystoreMembership,
        password = password,
        appInfo = RLNAppInfo,
      )
        .isOk()

    let readKeystoreRes = getMembershipCredentials(
      path = filepath,
      password = password,
      # here the query would not include
      # the identityCredential,
      # since it is not part of the query
      # but have used the same value
      # to avoid re-declaration
      query = keystoreMembership,
      appInfo = RLNAppInfo,
    )
    assert readKeystoreRes.isOk(), $readKeystoreRes.error

    # getMembershipCredentials returns the credential in the keystore which matches
    # the query, in this case the query is =
    # chainId = "5" and
    # address = "0x0123456789012345678901234567890123456789" and
    # treeIndex = 1
    let readKeystoreMembership = readKeystoreRes.get()
    check:
      readKeystoreMembership == keystoreMembership

  test "histogram static bucket generation":
    let buckets = generateBucketsForHistogram(10)

    check:
      buckets.len == 5
      buckets == [2.0, 4.0, 6.0, 8.0, 10.0]

  asyncTest "nullifierLog clearing only after epoch has passed":
    let index = MembershipIndex(0)

    proc runTestForEpochSizeSec(rlnEpochSizeSec: uint) {.async.} =
      let wakuRlnConfig = getWakuRlnConfig(
        manager = manager, index = index, epochSizeSec = rlnEpochSizeSec.uint64
      )
      var rln: RlnEvm
      lockNewGlobalBrokerContext:
        rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(globalBrokerContext()))).valueOr:
          raiseAssert $error

      let rlnMaxEpochGap = rln.rlnMaxEpochGap
      let testProofMetadata = default(ProofMetadata)
      let testProofMetadataTable =
        {testProofMetadata.nullifier: testProofMetadata}.toTable()

      for i in 0 .. rlnMaxEpochGap:
        # we add epochs to the nullifierLog
        let testEpoch = rln.calcEpoch(epochTime() + float(rlnEpochSizeSec * i))
        rln.nullifierLog[testEpoch] = testProofMetadataTable
        check:
          rln.nullifierLog.len().uint == i + 1

      check:
        rln.nullifierLog.len().uint == rlnMaxEpochGap + 1

      # clearing it now will remove 1 epoch
      rln.clearNullifierLog()

      check:
        rln.nullifierLog.len().uint == rlnMaxEpochGap

    var testEpochSizes: seq[uint] = @[1, 5, 10, 30, 60, 600]
    for i in testEpochSizes:
      await runTestForEpochSizeSec(i)
