{.push raises: [].}

import chronicles, metrics, metrics/chronos_httpserver, ../utils/collector

export metrics

logScope:
  topics = "waku rln"

declarePublicCounter(
  logos_delivery_rln_messages_total, "number of messages seen by the rln relay"
)

declarePublicCounter(
  logos_delivery_rln_spam_messages_total, "number of spam messages detected"
)
declarePublicCounter(
  logos_delivery_rln_invalid_messages_total,
  "number of invalid messages detected",
  ["type"],
)
declarePublicCounter(
  logos_delivery_rln_valid_messages_total,
  "number of messages with a valid proof, per shard id",
  ["shard"],
)
declarePublicCounter(
  logos_delivery_rln_errors_total,
  "number of errors detected while operating the rln relay",
  ["type"],
)
# this is a gauge so that we can set it based on the events we receive
declarePublicGauge(
  logos_delivery_rln_number_registered_memberships,
  "number of registered and active rln memberships (EVM backend only)",
)

# Timing metrics
# The `_count` series of the verification histogram is the number of proofs verified.
declarePublicHistogram(
  logos_delivery_rln_proof_verification_duration_seconds,
  "time taken to verify a proof",
  buckets =
    [0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, Inf],
)
declarePublicHistogram(
  logos_delivery_rln_proof_generation_duration_seconds, "time taken to generate a proof"
)
declarePublicGauge(
  logos_delivery_rln_instance_creation_duration_seconds,
  "time taken to create an rln instance (EVM backend only)",
)
declarePublicGauge(
  logos_delivery_rln_membership_credentials_import_duration_seconds,
  "time taken to import membership credentials (EVM backend only)",
)

declarePublicGauge(
  logos_delivery_rln_remaining_proofs_per_epoch,
  "number of proofs remaining to be generated for the current epoch (EVM backend only)",
)

declarePublicGauge(
  logos_delivery_rln_total_generated_proofs,
  "total number of proofs generated since the node started",
)

type RLNMetricsLogger = proc() {.gcsafe, raises: [Defect].}

proc getRlnMetricsLogger*(): RLNMetricsLogger =
  var logMetrics: RLNMetricsLogger

  var cumulativeErrors = 0.float64
  var cumulativeMessages = 0.float64
  var cumulativeSpamMessages = 0.float64
  var cumulativeInvalidMessages = 0.float64
  var cumulativeValidMessages = 0.float64
  var cumulativeProofsGenerated = 0.float64
  var cumulativeProofsRemaining = 100.float64
  var cumulativeRegisteredMember = 0.float64

  when defined(metrics):
    logMetrics = proc() =
      {.gcsafe.}:
        let freshErrorCount =
          parseAndAccumulate(logos_delivery_rln_errors_total, cumulativeErrors)
        let freshMsgCount =
          parseAndAccumulate(logos_delivery_rln_messages_total, cumulativeMessages)
        let freshSpamCount = parseAndAccumulate(
          logos_delivery_rln_spam_messages_total, cumulativeSpamMessages
        )
        let freshInvalidMsgCount = parseAndAccumulate(
          logos_delivery_rln_invalid_messages_total, cumulativeInvalidMessages
        )
        let freshValidMsgCount = parseAndAccumulate(
          logos_delivery_rln_valid_messages_total, cumulativeValidMessages
        )
        let freshProofsGeneratedCount = parseAndAccumulate(
          logos_delivery_rln_total_generated_proofs, cumulativeProofsGenerated
        )
        let freshProofsRemainingCount = parseAndAccumulate(
          logos_delivery_rln_remaining_proofs_per_epoch, cumulativeProofsRemaining
        )
        let freshRegisteredMemberCount = parseAndAccumulate(
          logos_delivery_rln_number_registered_memberships, cumulativeRegisteredMember
        )

        info "RLN relay metrics",
          messages = freshMsgCount,
          spamMessages = freshSpamCount,
          invalidMessages = freshInvalidMsgCount,
          validMessages = freshValidMsgCount,
          errors = freshErrorCount,
          proofsGenerated = freshProofsGeneratedCount,
          proofsRemaining = freshProofsRemainingCount,
          registeredMembers = freshRegisteredMemberCount

  return logMetrics
