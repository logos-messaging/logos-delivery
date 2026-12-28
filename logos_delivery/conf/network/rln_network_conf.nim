## The network's RLN rules: what every relay node of it enforces.

{.push raises: [].}

import results, stint

type RlnNetworkConf* = object
  required*: bool
    ## The network's relay nodes run RLN: an unset `enabled` is then on for
    ## a relay node.
  enabled*: Opt[bool] ## Unset: on only when the host registers an RLN plugin.
  validation*: bool = true ## Check the proofs of received messages.
  ethContractAddress*: string
  chainId*: UInt256
  dynamic*: bool = true ## On-chain membership.
  epochSizeSec*: uint64 = 1
  userMessageLimit*: uint64 = 1

func forNode*(preset: RlnNetworkConf, relay: bool): RlnNetworkConf =
  ## The preset's RLN applies to a relay node only.
  if not (relay and preset.required):
    return RlnNetworkConf(required: preset.required, validation: preset.validation)
  var rln = preset
  rln.enabled = Opt.some(true)
  return rln

func checkAgainstPreset*(
    self, preset: RlnNetworkConf, relay: bool
): Result[void, string] =
  ## A relay node keeps the RLN of a preset that mandates it.
  if not (relay and preset.required):
    return ok()
  if self.enabled == Opt.some(false):
    # Without a contract, the network runs RLN on a host's plugin.
    if preset.ethContractAddress == "":
      return ok()
    return
      err("network preset mandates RLN relay: cannot relay with rln-relay disabled")
  if self.ethContractAddress != preset.ethContractAddress:
    return err(
      "network preset mandates its RLN contract: cannot relay with a different rln-relay-eth-contract-address"
    )
  if self.chainId != preset.chainId:
    return err(
      "network preset mandates its RLN chain id: cannot relay with a different rln-relay-chain-id"
    )
  if self.epochSizeSec != preset.epochSizeSec:
    return err(
      "network preset mandates its RLN epoch size: cannot relay with a different rln-relay-epoch-sec"
    )
  return ok()

{.pop.}
