import
  std/sequtils,
  chronicles,
  chronos,
  results,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p_mix/curve25519
import mix_rln_spam_protection/module_api
import ../waku_conf, logos_delivery/waku/waku_mix

logScope:
  topics = "waku conf builder mix"

const DefaultMixEnabled: bool = false

##################################
## Mix Config Builder ##
##################################
type MixConfBuilder* = object
  enabled: Opt[bool]
  mixKey: Opt[string]
  mixNodes: seq[MixNodePubInfo]
  allowAllAddresses: bool
  keyRotation: Opt[bool]
  mixRlnConfig: Opt[ModuleRlnConfig]
  coverTraffic: Opt[bool]
  coverRateFraction: Opt[float]

proc init*(T: type MixConfBuilder): MixConfBuilder =
  MixConfBuilder()

proc withEnabled*(b: var MixConfBuilder, enabled: bool) =
  b.enabled = Opt.some(enabled)

proc withMixKey*(b: var MixConfBuilder, mixKey: string) =
  b.mixKey = Opt.some(mixKey)

proc withMixNodes*(b: var MixConfBuilder, mixNodes: seq[MixNodePubInfo]) =
  ## Appends, so a preset's mix nodes and the ones given on the command line
  ## both end up in the pool.
  b.mixNodes = concat(b.mixNodes, mixNodes)

proc withAllowAllAddresses*(b: var MixConfBuilder, allowAllAddresses: bool) =
  b.allowAllAddresses = allowAllAddresses

proc withKeyRotation*(b: var MixConfBuilder, keyRotation: bool) =
  b.keyRotation = Opt.some(keyRotation)

func keyRotation*(b: MixConfBuilder): bool =
  b.keyRotation.get(false)

func keyRotationSet*(b: MixConfBuilder): bool =
  ## Whether the node set key rotation, which a network preset then leaves alone.
  b.keyRotation.isSome()

proc withMixRln*(b: var MixConfBuilder, config: ModuleRlnConfig) =
  b.mixRlnConfig = Opt.some(config)

proc withCoverTraffic*(b: var MixConfBuilder, enabled: bool) =
  b.coverTraffic = Opt.some(enabled)

proc withCoverRateFraction*(b: var MixConfBuilder, fraction: float) =
  b.coverRateFraction = Opt.some(fraction)

proc build*(b: MixConfBuilder): Result[Opt[MixConf], string] =
  if not b.enabled.get(DefaultMixEnabled):
    if b.mixRlnConfig.isSome():
      return err("Mix-RLN requires Mix to be enabled")
    return ok(Opt.none(MixConf))
  else:
    let coverRateFraction = b.coverRateFraction.get(DefaultCoverRateFraction)
    if coverRateFraction <= 0.0 or coverRateFraction > 1.0:
      return err("mix cover rate fraction must be in (0, 1]")
    let mixPrivKey =
      if b.mixKey.isSome():
        if b.keyRotation():
          warn "Ignoring the configured mix key: with mix key rotation, the node generates each mix key"
        intoCurve25519Key(ncrutils.fromHex(b.mixKey.get()))
      else:
        let keys = generateKeyPair().valueOr:
          return err("Generate key pair error: " & $error)
        keys.privateKey
    return ok(
      Opt.some(
        MixConf(
          mixKey: mixPrivKey,
          mixNodes: b.mixNodes,
          allowAllAddresses: b.allowAllAddresses,
          keyRotation: b.keyRotation(),
          mixRlnConfig: b.mixRlnConfig,
          coverTraffic: b.coverTraffic,
          coverRateFraction: coverRateFraction,
        )
      )
    )

proc coverConf*(mixConf: MixConf, relay: bool): Opt[CoverConf] =
  ## The cover traffic a node with `mixConf` emits, if any. Unless the config
  ## says otherwise, a Core node (one that mounts relay) emits cover and an Edge
  ## node does not. The slots are the Mix RLN membership's, so the default also
  ## needs Mix RLN.
  if not mixConf.coverTraffic.get(relay and mixConf.mixRlnConfig.isSome()):
    return Opt.none(CoverConf)
  return Opt.some(CoverConf(rateFraction: mixConf.coverRateFraction))
