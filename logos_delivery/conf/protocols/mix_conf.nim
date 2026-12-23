## Mix: whether this node runs it, and with which key.

{.push raises: [].}

import
  std/strutils,
  chronicles,
  results,
  libp2p/crypto/curve25519,
  libp2p_mix/curve25519 as mix_curve25519,
  nimcrypto/utils as ncrutils

logScope:
  topics = "waku conf"

type MixConf* = object
  enabled*: bool
  mixKey*: Opt[string]
    ## Hex mix private key. Unset: a new one. Unused when the network rotates
    ## mix keys (`MixNetworkConf.keyRotation`).
  allowAllAddresses*: bool
    ## Lets mix paths use a mix node at a private, a loopback or a circuit relay address.
  rlnRegistryId*: string ## Mix RLN off when empty.

proc resolveMixKey*(self: MixConf, keyRotation: bool): Result[Curve25519Key, string] =
  ## The key of `mixKey`, or a new one on each call when unset.
  if self.mixKey.isNone():
    let keys = mix_curve25519.generateKeyPair().valueOr:
      return err("could not generate a mix key pair: " & $error)
    return ok(keys.privateKey)
  let raw = self.mixKey.get().strip()
  let trimmed =
    if raw.startsWith("0x") or raw.startsWith("0X"):
      raw[2 .. ^1]
    else:
      raw
  if trimmed.len != Curve25519KeySize * 2:
    return
      err("mixkey must be 64 hex characters, got a string of length: " & $trimmed.len)
  if not trimmed.allCharsInSet(HexDigits):
    return err("mixkey must be 64 hex characters, got a character that is not hex")
  if keyRotation:
    warn "Ignoring the configured mix key: with mix key rotation, the node generates each mix key"
  return ok(intoCurve25519Key(ncrutils.fromHex(trimmed)))

{.pop.}
