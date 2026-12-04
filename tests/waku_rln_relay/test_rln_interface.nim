{.used.}

import testutils/unittests, chronos

import logos_delivery/waku/rln/rln_api
import logos_delivery/waku/rln/rln_plugin, logos_delivery/waku/waku_core/message/message

type StubRlnModule = ref object
  quota: EpochQuota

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
  return ok(RateLimitProof())

proc validateProof(
    m: StubRlnModule, signal: seq[byte], timestamp: uint64, proof: RateLimitProof
): Future[Result[ValidationResult, RlnError]] {.async: (raises: [CancelledError]).} =
  return ok(ValidationResult(verdict: ProofVerdict.Valid))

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
