## RLN and Mix of the `WakuConf`.

{.push raises: [].}

import
  results,
  chronicles,
  chronos,
  stint,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p/multiaddress,
  libp2p/peerinfo,
  libp2p/protocols/kademlia/types,
  libp2p/protocols/service_discovery/types as sd_types
import mix_rln_spam_protection/module_api
import logos_delivery/waku/factory/[waku_conf, waku_conf_parts], ../kernel_conf

logScope:
  topics = "conf waku conf"

func rlnEnabled*(k: KernelConf): Opt[bool] =
  ## A network that requires RLN turns it on for its relay nodes only.
  let rln = k.networkConf.rln
  if rln.enabled.isNone() and rln.required and k.protocolsConf.relay:
    return Opt.some(true)
  return rln.enabled

func rlnEvmConf*(k: KernelConf): Result[Opt[waku_conf.RlnConf], string] =
  ## Without a contract address and credentials the on-chain backend is not
  ## chosen: RLN is left to a plugin the host registers over FFI.
  let (net, node) = (k.networkConf.rln, k.nodeConf.rln)
  if not k.rlnEnabled().get(false):
    return ok(Opt.none(waku_conf.RlnConf))
  if net.ethContractAddress == "" and node.credPath == "":
    return ok(Opt.none(waku_conf.RlnConf))
  let creds = ?rlnCreds(node.credPath, node.credPassword)
  if net.chainId == 0.u256:
    return err("RLN Relay Chain Id is not specified")
  if node.ethClientUrls.len == 0:
    return err("rlnRelay.ethClientUrls is not specified")
  if net.ethContractAddress == "":
    return err("rlnRelay.ethContractAddress is not specified")
  return ok(
    Opt.some(
      waku_conf.RlnConf(
        chainId: net.chainId,
        credIndex: node.credIndex,
        creds: creds,
        dynamic: net.dynamic,
        ethClientUrls: node.ethClientUrls,
        ethContractAddress: net.ethContractAddress,
        epochSizeSec: net.epochSizeSec,
        userMessageLimit: node.userMessageLimit.get(net.userMessageLimit),
      )
    )
  )

proc mixConf*(k: KernelConf): Result[Opt[waku_conf.MixConf], string] =
  let (mix, net) = (k.protocolsConf.mix, k.networkConf.mix)
  let rlnConfig =
    if mix.rlnRegistryId.len > 0:
      Opt.some(
        ?mixRlnConfig(mix.rlnRegistryId, net.rlnIdentifierHex, net.rlnMetadataTopic)
      )
    else:
      Opt.none(ModuleRlnConfig)
  if not mix.enabled:
    if rlnConfig.isSome():
      return err("Mix-RLN requires Mix to be enabled")
    return ok(Opt.none(waku_conf.MixConf))
  return ok(
    Opt.some(
      waku_conf.MixConf(
        mixKey: ?mixKey(mix.mixKey, net.keyRotation),
        # A rotating node takes mix keys from discovery only.
        mixnodes:
          if net.keyRotation:
            @[]
          else:
            net.nodes,
        allowAllAddresses: mix.allowAllAddresses,
        keyRotation: net.keyRotation,
        mixRlnConfig: rlnConfig,
      )
    )
  )

{.pop.}
