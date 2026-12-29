{.push raises: [].}

import results, stint

import logos_delivery/waku/common/error_handling

type RlnCreds* {.requiresInit.} = object
  path*: string
  password*: string

type RlnEvmConf* = object of RootObj
  ## On-chain (zerokit/EVM) RLN configuration. Backend-agnostic node-local
  ## settings live in `rln/rln_plugin` (`RlnCommonConf`).
  # TODO: severals parameters are only needed when it's dynamic
  # change the config to either nest or use enum/type variant so it's obvious
  # and then it can be set to `requiresInit`
  dynamic*: bool
  credIndex*: Opt[uint]
  ethContractAddress*: string
  ethClientUrls*: seq[string]
  chainId*: UInt256
  creds*: Opt[RlnCreds]
  epochSizeSec*: uint64
  userMessageLimit*: uint64
  ethPrivateKey*: Opt[string]

type WakuRlnConfig* = object of RlnEvmConf
  onFatalErrorAction*: OnFatalErrorHandler
  historicRangeSec*: uint64
    ## How far back from now a message may be stamped for the backend to still
    ## validate its proof as a historic one. 0: the backend validates no
    ## historic proofs.
    ## The range does not widen the window of Merkle roots: a proof against a
    ## root that the backend does not hold gets an error, not a verdict.
