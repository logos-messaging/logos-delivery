{.used.}

import testutils/unittests, chronos

import logos_delivery/waku/rln/rln_api
import logos_delivery/waku/rln/rln_plugin, logos_delivery/waku/waku_core/message/message
import logos_delivery/waku/rln/signal

type StubRlnModule = ref object
  quota: EpochQuota
  verdict: ProofVerdict
  generated: RateLimitProof
  validateCalls, generateCalls: int
  seenSignal: seq[byte]
  seenTimestamp: uint64
  seenProof: RateLimitProof

proc getMembershipState(
    m: StubRlnModule
): Future[Result[MembershipState, RlnError]] {.async: (raises: [CancelledError]).} =
  return ok(
    MembershipState(
      status: MembershipStatus.Active,
      membership: some(Membership(rateLimit: 100, leafIndex: 1)),
    )
  )

proc getEpochQuota(
    m: StubRlnModule, timestamp: uint64
): Future[Result[EpochQuota, RlnError]] {.async: (raises: [CancelledError]).} =
  return ok(m.quota)

proc generateProof(
    m: StubRlnModule, signal: seq[byte], timestamp: uint64
): Future[Result[RateLimitProof, RlnError]] {.async: (raises: [CancelledError]).} =
  m.generateCalls.inc()
  m.seenSignal = signal
  m.seenTimestamp = timestamp
  return ok(m.generated)

proc validateProof(
    m: StubRlnModule, signal: seq[byte], timestamp: uint64, proof: RateLimitProof
): Future[Result[ValidationResult, RlnError]] {.async: (raises: [CancelledError]).} =
  m.validateCalls.inc()
  m.seenSignal = signal
  m.seenTimestamp = timestamp
  m.seenProof = proof
  return ok(ValidationResult(verdict: m.verdict))

suite "RLN interface - types":
  test "constructs each client-surface type":
    var rlnId: RlnIdentifier
    rlnId[0] = 1'u8
    let scope = MembershipScope.init("eip155:1:0xabc", rlnId)
    let options = @[RegistryOption(key: "rate_limit", value: "100")]

    check:
      scope.registryId == "eip155:1:0xabc"
      scope.rlnIdentifier[0] == 1'u8
      options.len == 1

  test "error kinds round-trip":
    for kind in RlnErrorKind:
      let e = RlnError.init(kind, "msg")
      check:
        e.kind == kind
        ($e).len > 0

    check:
      RlnError.notReady().kind == RlnErrorKind.NotReady
      RlnError.transient().kind == RlnErrorKind.Transient
      RlnError.budgetExhausted().kind == RlnErrorKind.BudgetExhausted
      RlnError.permanent().kind == RlnErrorKind.Permanent

  test "verdicts and membership statuses cover the spec":
    check:
      ord(high(ProofVerdict)) == 3
      ord(high(MembershipStatus)) == 8

  test "stub backend satisfies the interface and dispatches":
    static:
      doAssert StubRlnModule is RlnInterface

    let m =
      StubRlnModule(quota: EpochQuota(epochIndex: 42, rateLimit: 100, remaining: 99))
    let timestamp = 1_700_000_000'u64

    let quota = (waitFor m.getEpochQuota(timestamp)).valueOr:
      raiseAssert $error
    let validation = (
      waitFor m.validateProof(@[1'u8, 2, 3], timestamp, RateLimitProof())
    ).valueOr:
      raiseAssert $error
    let state = (waitFor m.getMembershipState()).valueOr:
      raiseAssert $error

    check:
      quota.remaining == 99
      validation.verdict == ProofVerdict.Valid
      state.membership.isSome()

suite "RLN plugin - validateProof entry point":
  proc pluginWithVerdict(verdict: ProofVerdict): RlnPlugin =
    proc validate(
        message: WakuMessage
    ): Future[Result[ValidationResult, RlnError]] {.async.} =
      return ok(ValidationResult(verdict: verdict))

    return RlnPlugin(name: "stub", validateProof: validate)

  test "returns the backend's verdict":
    let res = waitFor validateProof(
      Opt.some(pluginWithVerdict(ProofVerdict.Duplicate)), WakuMessage()
    )
    check:
      res.isOk()
      res.get().isSome()
      res.get().get().verdict == ProofVerdict.Duplicate

  test "returns none without a backend":
    let res = waitFor validateProof(Opt.none(RlnPlugin), WakuMessage())
    check:
      res.isOk()
      res.get().isNone()

  test "returns none when the backend validates no proofs":
    let res = waitFor validateProof(Opt.some(RlnPlugin(name: "stub")), WakuMessage())
    check:
      res.isOk()
      res.get().isNone()

  test "passes the backend's error through":
    proc failing(
        message: WakuMessage
    ): Future[Result[ValidationResult, RlnError]] {.async.} =
      return err(RlnError.transient("no answer"))

    let res = waitFor validateProof(
      Opt.some(RlnPlugin(name: "stub", validateProof: failing)), WakuMessage()
    )
    check:
      res.isErr()
      res.error.kind == RlnErrorKind.Transient

suite "RLN plugin - adapter over an RlnInterface backend":
  const
    MessageTimeNs = 1_700_000_000_500_000_000'i64
    MessageTimeSec = 1_700_000_000'u64

  proc testCodec(): ProofCodec =
    ## Carries only the Groth16 proof bytes, so a test can tell a decoded
    ## proof from an unreadable one.
    proc encode(proof: RateLimitProof): seq[byte] {.gcsafe, raises: [].} =
      return @(proof.proof)

    proc decode(
        bytes: seq[byte]
    ): Result[RateLimitProof, RlnError] {.gcsafe, raises: [].} =
      if bytes.len != RlnZkProofSize:
        return err(RlnError.permanent("unreadable proof"))
      var proof: RateLimitProof
      for i in 0 ..< RlnZkProofSize:
        proof.proof[i] = bytes[i]
      return ok(proof)

    return ProofCodec(encode: encode, decode: decode)

  proc testMessage(proof: seq[byte] = @[]): WakuMessage =
    WakuMessage(
      payload: @[1'u8, 2, 3],
      contentTopic: "/test/1/adapter/proto",
      timestamp: MessageTimeNs,
      proof: proof,
    )

  test "validates the decoded proof for the message's signal and second":
    let m = StubRlnModule(verdict: ProofVerdict.Duplicate)
    let plugin = toRlnPlugin(m, testCodec(), RlnPlugin(name: "stub"))
    var wireProof = newSeq[byte](RlnZkProofSize)
    wireProof[0] = 7
    let msg = testMessage(wireProof)

    let res = waitFor plugin.validateProof(msg)
    check:
      res.isOk()
      res.get().verdict == ProofVerdict.Duplicate
      m.validateCalls == 1
      m.seenSignal == msg.toRLNSignal()
      m.seenTimestamp == MessageTimeSec
      m.seenProof.proof[0] == 7

  test "judges an unreadable proof or a negative timestamp Invalid without the backend":
    let m = StubRlnModule(verdict: ProofVerdict.Valid)
    let plugin = toRlnPlugin(m, testCodec(), RlnPlugin(name: "stub"))
    var beforeEpoch = testMessage(newSeq[byte](RlnZkProofSize))
    beforeEpoch.timestamp = -1

    for msg in [testMessage(@[1'u8, 2]), beforeEpoch]:
      let res = waitFor plugin.validateProof(msg)
      check:
        res.isOk()
        res.get().verdict == ProofVerdict.Invalid
    check m.validateCalls == 0

  test "generates the encoded proof for the message's signal and second":
    let m = StubRlnModule()
    m.generated.proof[0] = 9
    let codec = testCodec()
    let plugin = toRlnPlugin(m, codec, RlnPlugin(name: "stub"))
    let msg = testMessage()

    let res = waitFor plugin.generateProof(msg)
    check:
      res.isOk()
      res.get() == codec.encode(m.generated)
      m.generateCalls == 1
      m.seenSignal == msg.toRLNSignal()
      m.seenTimestamp == MessageTimeSec

  test "refuses to generate a proof for a message without a timestamp":
    let m = StubRlnModule()
    let plugin = toRlnPlugin(m, testCodec(), RlnPlugin(name: "stub"))
    var msg = testMessage()
    msg.timestamp = 0

    let res = waitFor plugin.generateProof(msg)
    check:
      res.isErr()
      res.error.kind == RlnErrorKind.Permanent
      m.generateCalls == 0

  test "reads the quota from the backend and keeps the backend's own fields":
    let m =
      StubRlnModule(quota: EpochQuota(epochIndex: 42, rateLimit: 100, remaining: 99))
    var refreshes = 0
    proc refresh() {.gcsafe, raises: [].} =
      refreshes.inc()

    let plugin = toRlnPlugin(
      m,
      testCodec(),
      RlnPlugin(
        name: "stub",
        proofSize: Opt.some(RlnZkProofSize),
        epochSizeSec: Opt.some(600'u64),
        onProofRejected: refresh,
      ),
    )

    let quota = (waitFor plugin.getEpochQuota(MessageTimeSec)).valueOr:
      raiseAssert $error
    check:
      quota.remaining == 99
      plugin.name == "stub"
      plugin.proofSize == Opt.some(RlnZkProofSize)
      plugin.epochSizeSec == Opt.some(600'u64)
      Opt.some(plugin).notifyProofRejected()
      refreshes == 1
