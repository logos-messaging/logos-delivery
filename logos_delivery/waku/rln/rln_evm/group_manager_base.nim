import ../../common/error_handling, ./protocol_types, ../protocol_metrics, ./constants

import chronos, results, std/[deques]

export chronos, results, protocol_types, protocol_metrics, deques

# This module contains the RlnEvmGroupManagerBase interface
# The RlnEvmGroupManagerBase is responsible for managing the group state
# It should be used to register new members, and withdraw existing members
# It should also be used to sync the group state with the rest of the group members

type Membership* = object
  index*: MembershipIndex
  rateCommitment*: RawRateCommitment

type OnRegisterCallback* =
  proc(registrations: seq[Membership]): Future[void] {.gcsafe, raises: [].}

type OnWithdrawCallback* =
  proc(withdrawals: seq[Membership]): Future[void] {.gcsafe, raises: [].}

type RlnEvmGroupManagerBase* = ref object of RootObj
  idCredentials*: Opt[IdentityCredential]
  membershipIndex*: Opt[MembershipIndex]
  registerCb*: Opt[OnRegisterCallback]
  withdrawCb*: Opt[OnWithdrawCallback]
  rlnInstance*: ptr RlnRaw
  initialized*: bool
  latestIndex*: MembershipIndex
  validRoots*: Deque[MerkleNode]
  onFatalErrorAction*: OnFatalErrorHandler
  userMessageLimit*: Opt[UserMessageLimit]
  rlnRelayMaxMessageLimit*: uint64

# This proc is used to initialize the group manager
# Any initialization logic should be implemented here
method init*(g: RlnEvmGroupManagerBase): Future[Result[void, string]] {.base, async.} =
  return err("init proc for " & $g.type & " is not implemented yet")

# This proc is used to start the group sync process
# It should be used to sync the group state with the rest of the group members
method startGroupSync*(
    g: RlnEvmGroupManagerBase
): Future[Result[void, string]] {.base, async.} =
  return err("startGroupSync proc for " & $g.type & " is not implemented yet")

# This proc is used to register a new identity commitment into the merkle tree
# The user may or may not have the identity secret to this commitment
# It should be used when detecting new members in the group, and syncing the group state
method register*(
    g: RlnEvmGroupManagerBase, rateCommitment: RateCommitment
): Future[Result[void, string]] {.base, async: (raises: [CancelledError]).} =
  return err("register proc for " & $g.type & " is not implemented yet")

# This proc is used to register a new identity commitment into the merkle tree
# The user should have the identity secret to this commitment
# It should be used when the user wants to join the group
method register*(
    g: RlnEvmGroupManagerBase,
    credentials: IdentityCredential,
    userMessageLimit: UserMessageLimit,
): Future[Result[void, string]] {.base, async: (raises: [CancelledError]).} =
  return err("register proc for " & $g.type & " is not implemented yet")

# This proc is used to register a batch of new identity commitments into the merkle tree
# The user may or may not have the identity secret to these commitments
# It should be used when detecting a batch of new members in the group, and syncing the group state
method registerBatch*(
    g: RlnEvmGroupManagerBase, rateCommitments: seq[RawRateCommitment]
): Future[Result[void, string]] {.base, async: (raises: [CancelledError]).} =
  return err("registerBatch proc for " & $g.type & " is not implemented yet")

# This proc is used to set a callback that will be called when a new identity commitment is registered
# The callback may be called multiple times, and should be used to for any post processing
method onRegister*(g: RlnEvmGroupManagerBase, cb: OnRegisterCallback) {.base, gcsafe.} =
  g.registerCb = Opt.some(cb)

# This proc is used to withdraw/remove an identity commitment from the merkle tree
# The user should have the identity secret hash to this commitment, by either deriving it, or owning it
method withdraw*(
    g: RlnEvmGroupManagerBase, identitySecretHash: IdentitySecretHash
): Future[Result[void, string]] {.base, async: (raises: [CancelledError]).} =
  return err("withdraw proc for " & $g.type & " is not implemented yet")

# This proc is used to withdraw/remove a batch of identity commitments from the merkle tree
# The user should have the identity secret hash to these commitments, by either deriving them, or owning them
method withdrawBatch*(
    g: RlnEvmGroupManagerBase, identitySecretHashes: seq[IdentitySecretHash]
): Future[Result[void, string]] {.base, async: (raises: [CancelledError]).} =
  return err("withdrawBatch proc for " & $g.type & " is not implemented yet")

# This proc is used to insert and remove a set of commitments from the merkle tree
method atomicBatch*(
    g: RlnEvmGroupManagerBase,
    rateCommitments: seq[RateCommitment],
    toRemoveIndices: seq[MembershipIndex],
): Future[Result[void, string]] {.base, async: (raises: [CancelledError]).} =
  return err("atomicBatch proc for " & $g.type & " is not implemented yet")

method pause*(
    g: RlnEvmGroupManagerBase
): Future[void] {.base, async: (raises: [CancelledError]).} =
  ## Stops background tasks and RPC connections while retaining local state.
  discard

method resume*(g: RlnEvmGroupManagerBase) {.base, gcsafe, raises: [].} =
  ## Reconnects RPC and restarts background tasks after `pause`.
  discard

method stop*(
    g: RlnEvmGroupManagerBase
): Future[void] {.base, async: (raises: [CancelledError]).} =
  ## No-op base; implementations release their own resources.
  discard

# This proc is used to set a callback that will be called when an identity commitment is withdrawn
# The callback may be called multiple times, and should be used to for any post processing
method onWithdraw*(g: RlnEvmGroupManagerBase, cb: OnWithdrawCallback) {.base, gcsafe.} =
  g.withdrawCb = Opt.some(cb)

method indexOfRoot*(
    g: RlnEvmGroupManagerBase, root: MerkleNode
): int {.base, gcsafe, raises: [].} =
  ## returns the index of the root in the merkle tree and returns -1 if the root is not found
  return g.validRoots.find(root)

method validateRoot*(
    g: RlnEvmGroupManagerBase, root: MerkleNode
): Future[bool] {.base, async.} =
  ## validates the root against the valid roots queue
  return g.indexOfRoot(root) >= 0

method verifyProof*(
    g: RlnEvmGroupManagerBase, input: seq[byte], proof: RateLimitProof
): Result[bool, string] {.base, gcsafe, raises: [].} =
  ## Dummy implementation for verifyProof
  return err("verifyProof is not implemented")

method generateProof*(
    g: RlnEvmGroupManagerBase,
    data: seq[byte],
    epoch: Epoch,
    messageId: MessageId,
    rlnIdentifier = DefaultRlnIdentifier,
): Future[Result[RateLimitProof, string]] {.base, async.} =
  ## Dummy implementation for generateProof
  return err("generateProof is not implemented")

method invalidateMerkleProofCache*(
    g: RlnEvmGroupManagerBase
) {.base, gcsafe, raises: [].} =
  ## Drops the cached merkle proof path so the next proof-gen refetches from
  ## chain. Called after a publish is rejected on a stale cache. No-op base.
  discard

method scheduleMerkleProofRefresh*(
    g: RlnEvmGroupManagerBase
) {.base, gcsafe, raises: [].} =
  ## Like `invalidateMerkleProofCache`, but starts the refetch in the
  ## background so the caller need not wait for it. No-op base.
  discard

method isReady*(g: RlnEvmGroupManagerBase): Future[bool] {.base, async.} =
  return true
