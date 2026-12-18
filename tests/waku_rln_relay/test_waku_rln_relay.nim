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

import brokers/broker_context

import
  logos_delivery/waku/[waku_core, rln, rln/rln_evm/bindings, waku_keystore],
  ./rln/waku_rln_relay_utils,
  ./utils_onchain,
  ../testlib/wakucore

from std/times import epochTime
from logos_delivery/waku/rln/types import ProofVerdict

suite "Waku rln relay":
  var manager {.threadVar.}: RlnEvmGroupManager

  setup:
    waitFor runSharedAnvil()
    manager = waitFor setupRlnEvm(deployContracts = false)

  proc newRln(historicRangeSec: uint64 = 0): Future[RlnEvm] {.async.} =
    ## An `RlnEvm` at membership index 5 that uses the contract of `manager`.
    var wakuRlnConfig = getWakuRlnConfig(manager = manager, index = MembershipIndex(5))
    wakuRlnConfig.historicRangeSec = historicRangeSec
    var rln: RlnEvm
    lockNewGlobalBrokerContext:
      rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert $error
    return rln

  proc newRegisteredRln(historicRangeSec: uint64 = 0): Future[RlnEvm] {.async.} =
    ## A `newRln` whose group manager has registered a new credential with a
    ## limit of 20 messages per epoch.
    let rln = await newRln(historicRangeSec)
    let rlnManager = cast[RlnEvmGroupManager](rln.groupManager)
    rlnManager.receiptRetryStrategy = AnvilReceiptRetryStrategy
    (await rlnManager.register(generateCredentials(), UserMessageLimit(20))).isOkOr:
      raiseAssert "error returned when calling register: " & error
    return rln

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

    let
      digest = WakuMessage(payload: "message".toBytes()).messageDigest()
      metaVariantDigest =
        WakuMessage(payload: "message".toBytes(), meta: @[byte 1]).messageDigest()

    # the log is empty, so the nullifier of proof1 is unseen
    let proofMetadata1 = proof1.extractMetadata().tryGet()
    check rln.checkNullifier(epoch, proofMetadata1, digest) == NullifierCheck.Unseen
    #  add it to the log
    discard rln.updateLog(epoch, proofMetadata1, digest)

    # the nullifier of proof2 differs from the nullifier of proof1
    let proofMetadata2 = proof2.extractMetadata().tryGet()
    check rln.checkNullifier(epoch, proofMetadata2, digest) == NullifierCheck.Unseen
    #  add it to the log
    discard rln.updateLog(epoch, proofMetadata2, digest)

    # proof1 again on its message: the same nullifier, share and digest
    check rln.checkNullifier(epoch, proofMetadata1, digest) ==
      NullifierCheck.DuplicateMessage

    # proof1 on a `meta` variant of its message: the same share, another digest
    check rln.checkNullifier(epoch, proofMetadata1, metaVariantDigest) ==
      NullifierCheck.DuplicateSignal

    # the variant has not replaced the record of the first message
    discard rln.updateLog(epoch, proofMetadata1, metaVariantDigest)
    check rln.checkNullifier(epoch, proofMetadata1, digest) ==
      NullifierCheck.DuplicateMessage

    # proof3 has the nullifier of proof1 with another share
    check rln.checkNullifier(epoch, proof3.extractMetadata().tryGet(), digest) ==
      NullifierCheck.RateLimitViolation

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

  asyncTest "a proof validated twice is a duplicate and not spam":
    let rln = await newRegisteredRln()

    var wm = WakuMessage(payload: "Valid message".toBytes(), timestamp: now())
    let epoch = rln.calcEpoch(float64(wm.timestamp) / 1e9)
    wm = (await rln.unsafeAppendRLNProof(wm, epoch, MessageId(1))).valueOr:
      raiseAssert $error

    let
      first = await rln.validateMessageAndUpdateLog(wm)
      second = await rln.validateMessageAndUpdateLog(wm)
      fromPlugin = (await rln.toRlnPlugin().validateProof(wm)).valueOr:
        raiseAssert $error

    check:
      first == MessageValidationResult.Valid
      second == MessageValidationResult.Duplicate
      fromPlugin.verdict == ProofVerdict.Duplicate

  asyncTest "Historic accepts a message that Live refuses as too old":
    let rln = await newRegisteredRln(historicRangeSec = 3600)

    proc messageStampedAt(offsetSec: int64): Future[WakuMessage] {.async.} =
      ## A message whose proof is for the epoch of its own timestamp.
      let wm = WakuMessage(
        payload: "historic message".toBytes(),
        timestamp: now() + offsetSec * 1_000_000_000,
      )
      let epoch = rln.calcEpoch(float64(wm.timestamp) / 1e9)
      let withProof = (await rln.unsafeAppendRLNProof(wm, epoch, MessageId(1))).valueOr:
        raiseAssert $error
      return withProof

    let
      old = await messageStampedAt(-600)
      olderThanRange = await messageStampedAt(-(3600 + 120))
      ahead = await messageStampedAt(120)

    let
      oldLive = await rln.validateMessageAndUpdateLog(old)
      oldHistoric = await rln.validateMessageAndUpdateLog(old, ValidationMode.Historic)
      olderThanRangeHistoric =
        await rln.validateMessageAndUpdateLog(olderThanRange, ValidationMode.Historic)
      aheadHistoric =
        await rln.validateMessageAndUpdateLog(ahead, ValidationMode.Historic)

    check:
      oldLive == MessageValidationResult.Invalid
      oldHistoric == MessageValidationResult.Valid
      olderThanRangeHistoric == MessageValidationResult.Invalid
      aheadHistoric == MessageValidationResult.Invalid

  asyncTest "the on-chain plugin validates a historic proof only with a historic range":
    let
      liveOnly = await newRln()
      rln = await newRegisteredRln(historicRangeSec = 3600)

    var old = WakuMessage(
      payload: "historic message".toBytes(), timestamp: now() - 600 * 1_000_000_000
    )
    let epoch = rln.calcEpoch(float64(old.timestamp) / 1e9)
    old = (await rln.unsafeAppendRLNProof(old, epoch, MessageId(1))).valueOr:
      raiseAssert $error

    let plugin = rln.toRlnPlugin()
    require not plugin.validateHistoricProof.isNil()

    let
      live = (await plugin.validateProof(old)).valueOr:
        raiseAssert $error
      historic = (await plugin.validateHistoricProof(old)).valueOr:
        raiseAssert $error

    check:
      liveOnly.toRlnPlugin().validateHistoricProof.isNil()
      live.verdict == ProofVerdict.Invalid
      historic.verdict == ProofVerdict.Valid

  asyncTest "Historic accepts again the message that a proof is logged for, and no other":
    let rln = await newRegisteredRln(historicRangeSec = 3600)

    proc messageWithId(messageId: MessageId): Future[WakuMessage] {.async.} =
      let wm = WakuMessage(payload: "Valid message".toBytes(), timestamp: now())
      let epoch = rln.calcEpoch(float64(wm.timestamp) / 1e9)
      let withProof = (await rln.unsafeAppendRLNProof(wm, epoch, messageId)).valueOr:
        raiseAssert $error
      return withProof

    let
      liveFirst = await messageWithId(MessageId(1))
      historicFirst = await messageWithId(MessageId(2))

    # The RLN signal leaves `meta` out, so each proof is valid for the variant too.
    var liveFirstVariant = liveFirst
    liveFirstVariant.meta = @[byte 1]
    var historicFirstVariant = historicFirst
    historicFirstVariant.meta = @[byte 1]

    let plugin = rln.toRlnPlugin()
    require not plugin.validateHistoricProof.isNil()

    let
      live = (await plugin.validateProof(liveFirst)).valueOr:
        raiseAssert $error
      historicAfterLive = (await plugin.validateHistoricProof(liveFirst)).valueOr:
        raiseAssert $error
      variantAfterLive = (await plugin.validateHistoricProof(liveFirstVariant)).valueOr:
        raiseAssert $error
      historicAfterVariant = (await plugin.validateHistoricProof(liveFirst)).valueOr:
        raiseAssert $error
      historic = (await plugin.validateHistoricProof(historicFirst)).valueOr:
        raiseAssert $error
      historicAgain = (await plugin.validateHistoricProof(historicFirst)).valueOr:
        raiseAssert $error
      variantAfterHistoric = (await plugin.validateHistoricProof(historicFirstVariant)).valueOr:
        raiseAssert $error
      liveAfterHistoric = (await plugin.validateProof(historicFirst)).valueOr:
        raiseAssert $error

    check:
      live.verdict == ProofVerdict.Valid
      historicAfterLive.verdict == ProofVerdict.Valid
      variantAfterLive.verdict == ProofVerdict.Duplicate
      historicAfterVariant.verdict == ProofVerdict.Valid
      historic.verdict == ProofVerdict.Valid
      historicAgain.verdict == ProofVerdict.Valid
      variantAfterHistoric.verdict == ProofVerdict.Duplicate
      liveAfterHistoric.verdict == ProofVerdict.Duplicate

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
      let testRecord = default(NullifierRecord)
      let testRecordTable = {testRecord.metadata.nullifier: testRecord}.toTable()

      for i in 0 .. rlnMaxEpochGap:
        # we add epochs to the nullifierLog
        let testEpoch = rln.calcEpoch(epochTime() + float(rlnEpochSizeSec * i))
        rln.nullifierLog[testEpoch] = testRecordTable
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

  asyncTest "the nullifier log keeps the epochs of the historic range":
    var wakuRlnConfig = getWakuRlnConfig(manager = manager, epochSizeSec = 600)
    wakuRlnConfig.historicRangeSec = 3600
    var rln: RlnEvm
    lockNewGlobalBrokerContext:
      rln = (await RlnEvm.new(wakuRlnConfig, Opt.some(globalBrokerContext()))).valueOr:
        raiseAssert $error

    let testRecord = default(NullifierRecord)
    let testRecordTable = {testRecord.metadata.nullifier: testRecord}.toTable()

    # (3600 s range + 20 s timestamp gap) div 600 s epoch + 2
    const keptPastEpochs = 8'u64
    let currentEpoch = fromEpoch(rln.getCurrentEpoch())
    for back in 0'u64 .. keptPastEpochs + 1:
      rln.nullifierLog[toEpoch(currentEpoch - back)] = testRecordTable

    rln.clearNullifierLog()

    check:
      rln.nullifierLog.len().uint64 == keptPastEpochs
      rln.nullifierLog.hasKey(toEpoch(currentEpoch - (keptPastEpochs - 1)))
      not rln.nullifierLog.hasKey(toEpoch(currentEpoch - keptPastEpochs))
