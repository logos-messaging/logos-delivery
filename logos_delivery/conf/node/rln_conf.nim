## This node's RLN membership: credentials and the chain it reads.

{.push raises: [].}

import results
import logos_delivery/waku/rln/rln_evm/config

type RlnConf* = object
  userMessageLimit*: Opt[uint64] ## Unset: the network's.
  credPath*: string
  credPassword*: string
  credIndex*: Opt[uint]
  ethClientUrls*: seq[string]

func creds*(self: RlnConf): Result[Opt[RlnCreds], string] =
  ## Empty: not given.
  let (path, password) = (self.credPath, self.credPassword)
  if path != "" and password != "":
    return ok(Opt.some(RlnCreds(path: path, password: password)))
  if path != "":
    return err("RLN Relay Credential Password is not specified but path is")
  if password != "":
    return err("RLN Relay Credential Path is not specified but password is")
  return ok(Opt.none(RlnCreds))

{.pop.}
