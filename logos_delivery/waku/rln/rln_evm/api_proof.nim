{.push raises: [].}

## Converts between the proof that this backend sends on the wire (the
## `protocol_types.RateLimitProof` protobuf) and the RLN-API `RateLimitProof`.

import results

import ./protocol_types, ./wrappers
import logos_delivery/waku/rln/types as rln_api_types

proc toApiProof*(
    proof: protocol_types.RateLimitProof
): Result[rln_api_types.RateLimitProof, string] =
  ## Returns `proof` as the RLN-API proof. The wire carries no external
  ## nullifier, so it is computed from the epoch and the RLN identifier.
  let externalNullifier = generateExternalNullifier(proof.epoch, proof.rlnIdentifier).valueOr:
    return err("could not compute the external nullifier: " & error)
  return ok(
    rln_api_types.RateLimitProof(
      proof: proof.proof,
      root: proof.merkleRoot,
      epoch: proof.epoch,
      externalNullifier: externalNullifier,
      shareX: proof.shareX,
      shareY: proof.shareY,
      nullifier: proof.nullifier,
    )
  )

func toWireProof*(
    proof: rln_api_types.RateLimitProof, rlnIdentifier: protocol_types.RlnIdentifier
): protocol_types.RateLimitProof =
  ## Returns `proof` as the wire protobuf. The wire carries the RLN identifier
  ## instead of the external nullifier, which the receiver recomputes.
  protocol_types.RateLimitProof(
    proof: proof.proof,
    merkleRoot: proof.root,
    epoch: proof.epoch,
    shareX: proof.shareX,
    shareY: proof.shareY,
    nullifier: proof.nullifier,
    rlnIdentifier: rlnIdentifier,
    externalNullifier: proof.externalNullifier,
  )

{.pop.}
