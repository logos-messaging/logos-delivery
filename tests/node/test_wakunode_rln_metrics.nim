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

proc newValidatingNode(reply: ValidateReply): Future[WakuNode] {.async.} =
  ## Returns a relay node whose RLN backend answers each `validateProof` with
  ## `reply`.
  let node = newTestWakuNode(generateSecp256k1Key())
  (await node.mountRelay()).isOkOr:
    raiseAssert "mountRelay failed: " & error

  proc validate(message: WakuMessage): Future[ValidateReply] {.async.} =
    return reply

  node.mountRln(RlnPlugin(name: "scripted", validateProof: validate), RlnCommonConf())
  return node

proc runValidators(node: WakuNode): Future[Result[void, string]] {.async.} =
  ## Runs the relay validators of `node`, as a received or lightpushed message does.
  return await node.wakuRelay.validateMessage(DefaultPubsubTopic, fakeWakuMessage())

suite "RLN relay validator metrics":
  asyncTest "the RLN validator counts each message":
    let node = await newValidatingNode(verdict(ProofVerdict.Valid))
    let before = logos_delivery_rln_messages_total.value()

    check (await node.runValidators()).isOk()
    check logos_delivery_rln_messages_total.value() == before + 1

  asyncTest "the RLN validator counts a verification":
    let node = await newValidatingNode(verdict(ProofVerdict.Valid))
    let before = logos_delivery_rln_proof_verification_total.value()
    logos_delivery_rln_proof_verification_duration_seconds.set(-1.0)

    check (await node.runValidators()).isOk()
    check:
      logos_delivery_rln_proof_verification_total.value() == before + 1
      logos_delivery_rln_proof_verification_duration_seconds.value() >= 0.0
