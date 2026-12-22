{.push raises: [].}

## Client-facing data types of the RLN Module API. Flat and serializable on
## purpose: no chain dependencies, no FFI types, so the module can be consumed
## over any topology (direct Nim import or a C-ABI module boundary).

import std/options
import results

export options, results

const
  RlnIdentifierSize* = 32
  RlnFieldElementSize* = 32
  RlnProofSize* = 289
    ## Canonical zerokit proof serialization: 128-byte compressed Groth16
    ## proof, one mode tag byte (0x00), then 160 bytes of LE public values.

type
  RegistryId* = string
    ## CAIP-10 account identifier selecting the registry deployment,
    ## e.g. "eip155:59144:0xb9cd..." or "logos:<network>:<64-hex>".

  RlnIdentifier* = array[RlnIdentifierSize, byte]
    ## Per-application identifier; MUST be unique per application sharing
    ## a registry (a collision lets one application spend another's budget).

  MembershipScope* = object
    ## Names the (registry, application) pair on every module call.
    ## The Module holds no defaults.
    registryId*: RegistryId
    rlnIdentifier*: RlnIdentifier

  RegistryOption* = object
    ## Registry-specific key-value registration option; "rate_limit"
    ## (decimal string) is the common key.
    key*: string
    value*: string

  RegistryOptions* = seq[RegistryOption]

  MembershipStatus* {.pure.} = enum
    Unknown
    Pending
    Failed
    Active
    GracePeriod
    Expired
    ErasedAwaitsWithdrawal
    Erased
    Slashed ## removed by slashing; the identity secret is publicly revealed

  Membership* = object
    membershipHash*: array[RlnFieldElementSize, byte]
    rateLimit*: uint64
    leafIndex*: uint64

  MembershipState* = object
    ## Merged registry + local view of the membership for a scope.
    ## `membership` is present once the Module knows the membership data.
    status*: MembershipStatus
    membership*: Option[Membership]

  EpochQuota* = object
    ## One consistent snapshot of the current epoch budget.
    ## `rateLimit == 0` means no usable membership for the scope, not a
    ## spent budget
    epochIndex*: uint64
    rateLimit*: uint64
    remaining*: uint64
    resetsAt*: Option[uint64]
      ## Unix seconds of the start of the next epoch, when the backend states it.

  RateLimitState* {.pure.} = enum
    ## Whether the backend can serve sends.
    Pending = "pending" ## not yet, and it needs nothing from the user
    Ready = "ready"
    ActionRequired = "action_required" ## not until the user does something
    Failed = "failed" ## the backend does not work, proof validation included

  RateLimitStatus* = object
    state*: RateLimitState
    detail*: string
      ## The backend's own words, for logs and developer tools. Can be empty.

  RateLimitProof* = object
    ## `proof` is the authoritative canonical serialization; the remaining
    ## fields are the decoded public-value view, which the Module recomputes
    ## from `proof` on verification.
    proof*: array[RlnProofSize, byte]
    root*: array[RlnFieldElementSize, byte]
    epoch*: array[RlnFieldElementSize, byte]
    externalNullifier*: array[RlnFieldElementSize, byte]
    shareX*: array[RlnFieldElementSize, byte]
    shareY*: array[RlnFieldElementSize, byte]
    nullifier*: array[RlnFieldElementSize, byte]

  ProofVerdict* {.pure.} = enum
    Valid
    Invalid
    Duplicate
    RateLimitViolation

  ValidationResult* = object
    ## An invalid proof is a verdict, not an error. `recoveredSecret` is the
    ## violator's identity secret, set only on `RateLimitViolation`.
    verdict*: ProofVerdict
    recoveredSecret*: Option[array[RlnFieldElementSize, byte]]

  RlnErrorKind* {.pure.} = enum
    NotReady ## the Module cannot serve the call yet; retry later
    Transient ## registry/RPC failure; retry permitted
    BudgetExhausted ## epoch rate limit spent; retry next epoch
    Permanent ## invalid input or unsupported extension; retrying cannot succeed

  RlnError* = object
    kind*: RlnErrorKind
    message*: string

func init*(
    T: type MembershipScope, registryId: RegistryId, rlnIdentifier: RlnIdentifier
): T =
  MembershipScope(registryId: registryId, rlnIdentifier: rlnIdentifier)

func init*(T: type RlnError, kind: RlnErrorKind, message = ""): T =
  RlnError(kind: kind, message: message)

func notReady*(T: type RlnError, message = ""): T =
  RlnError(kind: RlnErrorKind.NotReady, message: message)

func transient*(T: type RlnError, message = ""): T =
  RlnError(kind: RlnErrorKind.Transient, message: message)

func budgetExhausted*(T: type RlnError, message = ""): T =
  RlnError(kind: RlnErrorKind.BudgetExhausted, message: message)

func permanent*(T: type RlnError, message = ""): T =
  RlnError(kind: RlnErrorKind.Permanent, message: message)

func isUsable*(status: MembershipStatus): bool =
  ## A membership the node can currently generate proofs against.
  status in {MembershipStatus.Active, MembershipStatus.GracePeriod}

func init*(T: type RateLimitStatus, state: RateLimitState, detail = ""): T =
  RateLimitStatus(state: state, detail: detail)

func `$`*(e: RlnError): string =
  $e.kind & ": " & e.message

{.pop.}
