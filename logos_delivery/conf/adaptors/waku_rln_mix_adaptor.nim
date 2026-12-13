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
  libp2p/protocols/service_discovery/types as sd_types,
  libp2p_mix/curve25519 as mix_curve25519
import mix_rln_spam_protection/[constants, module_api]
import logos_delivery/waku/factory/waku_conf, ../kernel_conf

logScope:
  topics = "conf waku conf"

func mixRlnConfig*(
    registryId, rlnIdentifierHex, metadataTopic: string
): Result[ModuleRlnConfig, string] =
  if metadataTopic.len == 0:
    return err("Mix RLN coordination topic is required")
  return ok(
    ModuleRlnConfig(
      registryId: registryId,
      rlnIdentifierHex: rlnIdentifierHex,
      epochSeconds: uint64(EpochDurationSeconds),
      maxEpochGap: uint64(MaxEpochGap),
      metadataTopic: metadataTopic,
    )
  )

func rlnCreds(rln: kernel_conf.RlnConf): Result[Opt[RlnCreds], string] =
  if rln.credPath != "" and rln.credPassword != "":
    return ok(Opt.some(RlnCreds(path: rln.credPath, password: rln.credPassword)))
  if rln.credPath != "":
    return err("RLN Relay Credential Password is not specified but path is")
  if rln.credPassword != "":
    return err("RLN Relay Credential Path is not specified but password is")
  return ok(Opt.none(RlnCreds))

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
  let creds = ?rlnCreds(node)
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

proc mixKey(
    mix: kernel_conf.MixConf, keyRotation: bool
): Result[Curve25519Key, string] =
  if mix.mixKey.isNone():
    let keys = mix_curve25519.generateKeyPair().valueOr:
      return err("could not generate a mix key pair: " & $error)
    return ok(keys.privateKey)
  if keyRotation:
    warn "Ignoring the configured mix key: with mix key rotation, the node generates each mix key"
  return ok(intoCurve25519Key(ncrutils.fromHex(mix.mixKey.get())))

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
        mixKey: ?mix.mixKey(net.keyRotation),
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
