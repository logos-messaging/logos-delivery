{.used.}

## The RLN relay validator counts what it sees at the plugin boundary, so the
## counts do not depend on the mounted backend.

import chronos, testutils/unittests, results
import
  logos_delivery/waku/[
    waku_core,
    waku_node,
    waku_relay,
    rln/protocol_metrics,
    rln/rln_plugin,
    rln/types as rln_types,
  ]
import ../testlib/[wakucore, wakunode]

type ValidateReply = Result[rln_types.ValidationResult, RlnError]

proc verdict(value: ProofVerdict): ValidateReply =
  return ok(rln_types.ValidationResult(verdict: value))

proc newRelayNode(): Future[WakuNode] {.async.} =
  let node = newTestWakuNode(generateSecp256k1Key())
  (await node.mountRelay()).isOkOr:
    raiseAssert "mountRelay failed: " & error
  node.setLabelDefaultShard()
  return node

proc newValidatingNode(
    reply: ValidateReply, commonConf = RlnCommonConf()
): Future[WakuNode] {.async.} =
  ## Returns a relay node whose RLN backend answers each `validateProof` with
  ## `reply`.
  let node = await newRelayNode()

  proc validate(message: WakuMessage): Future[ValidateReply] {.async.} =
    return reply

  node.mountRln(RlnPlugin(name: "scripted", validateProof: validate), commonConf)
  return node

proc runValidators(node: WakuNode): Future[Result[void, string]] {.async.} =
  ## Runs the relay validators of `node`, as a received or lightpushed message does.
  return await node.wakuRelay.validateMessage(DefaultPubsubTopic, fakeWakuMessage())

proc rlnInvalidMessages(kind: string): float64 =
  ## The count of `logos_delivery_rln_invalid_messages_total` for `kind`, 0
  ## before its first increment.
  try:
    logos_delivery_rln_invalid_messages_total.value([kind])
  except KeyError:
    0.0

proc rlnValidMessages(shard: string): float64 =
  ## The count of `logos_delivery_rln_valid_messages_total` for `shard`, 0
  ## before its first increment.
  try:
    logos_delivery_rln_valid_messages_total.value([shard])
  except KeyError:
    0.0

proc rlnVerifications(): float64 =
  ## The number of observations of the proof verification duration.
  try:
    logos_delivery_rln_proof_verification_duration_seconds.valueByName(
      "logos_delivery_rln_proof_verification_duration_seconds_count"
    )
  except ValueError:
    0.0

proc rlnErrors(kind: string): float64 =
  ## The count of `logos_delivery_rln_errors_total` for `kind`, 0 before its
  ## first increment.
  try:
    logos_delivery_rln_errors_total.value([kind])
  except KeyError:
    0.0

suite "RLN relay validator metrics":
  asyncTest "the RLN validator counts each message":
    let node = await newValidatingNode(verdict(ProofVerdict.Valid))
    let before = logos_delivery_rln_messages_total.value()

    check (await node.runValidators()).isOk()
    check logos_delivery_rln_messages_total.value() == before + 1

  asyncTest "the RLN validator counts each message with validation off":
    # An Invalid verdict would reject the message if the backend were asked.
    let node = await newValidatingNode(
      verdict(ProofVerdict.Invalid), RlnCommonConf(disableValidation: true)
    )
    let messagesBefore = logos_delivery_rln_messages_total.value()
    let verificationsBefore = rlnVerifications()

    check (await node.runValidators()).isOk()
    check:
      logos_delivery_rln_messages_total.value() == messagesBefore + 1
      rlnVerifications() == verificationsBefore

  asyncTest "the RLN validator counts each message of a backend without validation":
    let node = await newRelayNode()
    node.mountRln(RlnPlugin(name: "no validation"), RlnCommonConf())
    let before = logos_delivery_rln_messages_total.value()

    check (await node.runValidators()).isOk()
    check logos_delivery_rln_messages_total.value() == before + 1

  asyncTest "the RLN validator observes the verification duration":
    let node = await newValidatingNode(verdict(ProofVerdict.Valid))
    let before = rlnVerifications()

    check (await node.runValidators()).isOk()
    check rlnVerifications() == before + 1

  asyncTest "the RLN validator counts a valid message under its shard id":
    let node = await newValidatingNode(verdict(ProofVerdict.Valid))
    let shard = $DefaultShardId
    let before = rlnValidMessages(shard)
    let pubsubTopicBefore = rlnValidMessages(DefaultPubsubTopic)

    check (await node.runValidators()).isOk()
    check:
      rlnValidMessages(shard) == before + 1
      rlnValidMessages(DefaultPubsubTopic) == pubsubTopicBefore

  asyncTest "the RLN validator counts an invalid verdict":
    let invalidNode = await newValidatingNode(verdict(ProofVerdict.Invalid))
    let duplicateNode = await newValidatingNode(verdict(ProofVerdict.Duplicate))
    let invalidBefore = rlnInvalidMessages("invalid_proof")
    let duplicateBefore = rlnInvalidMessages("duplicate")

    check (await invalidNode.runValidators()).isErr()
    check:
      rlnInvalidMessages("invalid_proof") == invalidBefore + 1
      rlnInvalidMessages("duplicate") == duplicateBefore

    check (await duplicateNode.runValidators()).isErr()
    check:
      rlnInvalidMessages("invalid_proof") == invalidBefore + 1
      rlnInvalidMessages("duplicate") == duplicateBefore + 1

  asyncTest "the RLN validator counts a rate limit violation":
    let violatingNode =
      await newValidatingNode(verdict(ProofVerdict.RateLimitViolation))
    let validNode = await newValidatingNode(verdict(ProofVerdict.Valid))
    let before = logos_delivery_rln_spam_messages_total.value()

    check (await violatingNode.runValidators()).isErr()
    check logos_delivery_rln_spam_messages_total.value() == before + 1

    check (await validNode.runValidators()).isOk()
    check logos_delivery_rln_spam_messages_total.value() == before + 1

  asyncTest "the RLN validator counts a missing verdict":
    let node = await newValidatingNode(
      ValidateReply.err(RlnError.transient("the backend cannot decide"))
    )
    let before = rlnErrors("no_verdict")

    check (await node.runValidators()).isErr()
    check rlnErrors("no_verdict") == before + 1
