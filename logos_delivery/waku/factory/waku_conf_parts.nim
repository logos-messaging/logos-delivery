## Parts of a `WakuConf` built from plain values, with their checks. Every
## producer of a `WakuConf` uses them, so each value is checked the same way.

{.push raises: [].}

import
  std/[sequtils, strutils],
  chronicles,
  chronos,
  results,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p/multiaddress,
  libp2p/peerinfo,
  libp2p_mix/curve25519 as mix_curve25519,
  nimcrypto/utils as ncrutils,
  mix_rln_spam_protection/[constants, module_api]
import
  ./waku_conf,
  ./networks_config,
  ../waku_core/topics/sharding,
  ../waku_core/message/default_values,
  ../waku_enr/capabilities

logScope:
  topics = "waku conf"

const
  DefaultStoreRetentionPolicy* = "time:" & $2.days.seconds
  ValidRetentionPolicyTypes = ["time", "size"]

proc parseRetentionPolicies*(policy: string): Result[seq[string], string] =
  ## `policy` holds `;`-separated `<type>:<value>` entries. Empty: the default.
  let policies = policy
    .multiReplace((" ", ""), ("\t", ""))
    .split(";")
    .mapIt(it.strip())
    .filterIt(it.len > 0)
  if policies.len == 0:
    return ok(@[DefaultStoreRetentionPolicy])
  var seen: seq[string]
  for p in policies:
    let parts = p.split(":", 1)
    if parts.len != 2 or parts[1] == "":
      return err("invalid retention policy format, expected '<type>:<value>': " & p)
    let policyType = parts[0].toLowerAscii()
    if policyType notin ValidRetentionPolicyTypes:
      return err(
        "unknown retention policy type, valid types are time and size: " & policyType
      )
    if policyType in seen:
      return err("duplicated retention policy type: " & policyType)
    seen.add(policyType)
  return ok(policies)

func webSocketConf*(
    enabled, secure: bool, port: Port, keyPath, certPath: string
): Result[Opt[WebSocketConf], string] =
  if not enabled:
    return ok(Opt.none(WebSocketConf))
  if not secure:
    return
      ok(Opt.some(WebSocketConf(port: port, secureConf: Opt.none(WebSocketSecureConf))))
  if keyPath == "":
    return err("WebSocketSecure enabled but key path is not specified")
  if certPath == "":
    return err("WebSocketSecure enabled but cert path is not specified")
  let secureConf = WebSocketSecureConf(keyPath: keyPath, certPath: certPath)
  return ok(Opt.some(WebSocketConf(port: port, secureConf: Opt.some(secureConf))))

func restServerConf*(
    address: IpAddress,
    port: Port,
    admin: bool,
    relayCacheCapacity, messagingCacheCapacity: uint32,
    allowOrigin: seq[string],
): Result[RestServerConf, string] =
  # A capacity of 0 drops every message, and relay cache eviction crashes on it.
  if relayCacheCapacity == 0:
    return err("restServer.relayCacheCapacity must be at least 1")
  if messagingCacheCapacity == 0:
    return err("restServer.messagingCacheCapacity must be at least 1")
  return ok(
    RestServerConf(
      allowOrigin: allowOrigin,
      listenAddress: address,
      port: port,
      admin: admin,
      relayCacheCapacity: relayCacheCapacity,
      messagingCacheCapacity: messagingCacheCapacity,
    )
  )

func rlnCreds*(path, password: string): Result[Opt[RlnCreds], string] =
  ## Empty: not given.
  if path != "" and password != "":
    return ok(Opt.some(RlnCreds(path: path, password: password)))
  if path != "":
    return err("RLN Relay Credential Password is not specified but path is")
  if password != "":
    return err("RLN Relay Credential Path is not specified but password is")
  return ok(Opt.none(RlnCreds))

proc mixKey*(hex: Opt[string], keyRotation: bool): Result[Curve25519Key, string] =
  ## Unset: a new key.
  if hex.isNone():
    let keys = mix_curve25519.generateKeyPair().valueOr:
      return err("could not generate a mix key pair: " & $error)
    return ok(keys.privateKey)
  let raw = hex.get().strip()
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

proc parseKadBootstrapNodes*(
    nodes: seq[string]
): Result[seq[(PeerId, seq[MultiAddress])], string] =
  var parsed: seq[(PeerId, seq[MultiAddress])]
  for node in nodes:
    let (peerId, ma) = parseFullAddress(node).valueOr:
      return err("Failed to parse kademlia bootstrap node: " & $error)
    parsed.add((peerId, @[ma]))
  return ok(parsed)

proc pluginBootstrapNodes*(
    supplied: seq[string], logIgnored = true
): Result[seq[string], string] =
  ## One malformed node does not sink the rest. Losing all of them would make
  ## the host read this node as a seed, so that is an error.
  var nodes: seq[string]
  var ignored: seq[string]
  for node in supplied:
    discard parseFullAddress(node).valueOr:
      if logIgnored:
        notice "Ignoring unparseable plugin discovery bootstrap node",
          node = node, error = $error
      ignored.add(node & " (" & $error & ")")
      continue
    if node notin nodes:
      nodes.add(node)
  if supplied.len > 0 and nodes.len == 0:
    return err(
      "No usable plugin discovery bootstrap node among the configured: " &
        ignored.join("; ")
    )
  return ok(nodes)

proc nodeKey*(
    key: Opt[crypto.PrivateKey], rng: crypto.Rng
): Result[crypto.PrivateKey, string] =
  ## Unset: a new identity.
  if key.isSome():
    return ok(key.get())
  notice "No node key provided, generated a new one; identity will not persist across restarts"
  let generated = crypto.PrivateKey.random(Secp256k1, rng).valueOr:
    return err("could not generate a node key: " & $error)
  return ok(generated)

proc resolveSubscribeShards*(
    shardingConf: ShardingConf,
    clusterId: uint16,
    confShards: seq[uint16],
    contentTopics: seq[string],
): Result[seq[uint16], string] =
  ## With autosharding, add the shards derived from the content topics so that
  ## relay, metadata and the ENR all advertise the same shard set. Static
  ## sharding can't map content topics to shards, so they are ignored there.
  if shardingConf.kind != AutoSharding or shardingConf.shards.len == 0:
    return ok(confShards)
  let autoSharding = Sharding.init(clusterId, shardingConf.shards)
  var shards = confShards
  for contentTopic in contentTopics:
    let shard = autoSharding.getShard(contentTopic).valueOr:
      return err(
        "could not get the autoshard of content topic: " & contentTopic & ": " & error
      )
    if shard.shardId notin shards:
      shards.add(shard.shardId)
  return ok(shards)

func checkMaxMessageSize*(bytes: uint64): Result[void, string] =
  ## Protocols read up to this size plus `DefaultSafetyBufferProtocolOverhead`
  ## as an int.
  if bytes > uint64(int.high - DefaultSafetyBufferProtocolOverhead):
    return err("max message size out of range: " & $bytes)
  return ok()

func wakuCapabilities*(
    relay, lightPush, filter: bool,
    store: Opt[StoreServiceConf],
    mix: Opt[waku_conf.MixConf],
): CapabilitiesBitfield =
  return CapabilitiesBitfield.init(
    lightpush = lightPush and relay,
    filter = filter,
    store = store.isSome(),
    relay = relay,
    sync = store.isSome() and store.get().storeSyncConf.isSome(),
    # Advertise Mix only when `mix` mounts it, and only with relay: a node
    # without relay (Edge) mounts mix to send through it and is no hop.
    mix = mix.isSome() and relay,
  )

{.pop.}
