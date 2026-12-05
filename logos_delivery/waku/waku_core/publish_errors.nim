{.push raises: [].}

type PublishLocalErrorCode* {.pure.} = enum
  ## Publish outcome classified by this node. The code is internal to the node.
  None ## The reply carries a protocol status with no local classification.
  RelayUnavailable
  LightpushUnavailable
  MixUnavailable
  MixUnsupportedForSelf
  NoServicePeer
  NoMixServicePeer
  MissingPubsubTopic
  EmptyPubsubTopic
  InvalidContentTopic
  ShardResolutionFailed
  InvalidMessage
  DuplicateMessage ## Local Relay has already seen the message.
  DuplicateMessageByService
    ## The Lightpush service reports that its relay already has the message.
  RelayMessageTooLarge
  MixRequestTooLarge
  RelayValidationFailed
  MessageIdGenerationFailed
  NoRelayPeer ## No Relay peer. Local subscribers can still get the message.
  RlnProofSizeUnavailable
  RlnProofAttachmentRejected ## Proof attachment failed permanently.
  RlnProofNotReady
  RlnProofBudgetExhausted
  RlnProofAttachmentFailed ## The backend reports a transient failure.
  RlnRejectedLocally
  RlnRejectedByService ## The Lightpush service reports an RLN rejection.
  RlnRefreshScheduled
  MixConnectionFailed
  DialFailure
  RequestWriteFailed ## The service may have received part or all of the request.
  ResponseReadFailed
  ResponseDecodeFailed
  ResponseRequestIdMismatch
  MixPublishTimedOut
  SelfHostedRequestFailed
  OtherError

func notSent*(code: PublishLocalErrorCode): bool =
  ## True when this attempt stopped before the message could leave this node.
  ## List only codes that guarantee no send. New codes default to possibly sent
  ## until their behavior is verified.
  return
    code in {
      PublishLocalErrorCode.RelayUnavailable,
      PublishLocalErrorCode.LightpushUnavailable, PublishLocalErrorCode.MixUnavailable,
      PublishLocalErrorCode.MixUnsupportedForSelf, PublishLocalErrorCode.NoServicePeer,
      PublishLocalErrorCode.NoMixServicePeer, PublishLocalErrorCode.MissingPubsubTopic,
      PublishLocalErrorCode.EmptyPubsubTopic, PublishLocalErrorCode.InvalidContentTopic,
      PublishLocalErrorCode.ShardResolutionFailed, PublishLocalErrorCode.InvalidMessage,
      PublishLocalErrorCode.DuplicateMessage,
      PublishLocalErrorCode.RelayMessageTooLarge,
      PublishLocalErrorCode.MixRequestTooLarge,
      PublishLocalErrorCode.RelayValidationFailed,
      PublishLocalErrorCode.MessageIdGenerationFailed,
      PublishLocalErrorCode.RlnProofSizeUnavailable,
      PublishLocalErrorCode.RlnProofAttachmentRejected,
      PublishLocalErrorCode.RlnProofNotReady,
      PublishLocalErrorCode.RlnProofBudgetExhausted,
      PublishLocalErrorCode.RlnProofAttachmentFailed,
      PublishLocalErrorCode.RlnRejectedLocally,
      PublishLocalErrorCode.MixConnectionFailed, PublishLocalErrorCode.DialFailure,
    }

func isRlnRejection*(code: PublishLocalErrorCode): bool =
  return
    code in {
      PublishLocalErrorCode.RlnRejectedLocally,
      PublishLocalErrorCode.RlnRejectedByService,
      PublishLocalErrorCode.RlnRefreshScheduled,
    }

func isDuplicate*(code: PublishLocalErrorCode): bool =
  ## True when a relay refused the message as one that it already has.
  return
    code in {
      PublishLocalErrorCode.DuplicateMessage,
      PublishLocalErrorCode.DuplicateMessageByService,
    }
