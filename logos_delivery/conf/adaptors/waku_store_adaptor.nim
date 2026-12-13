## The store service of the `WakuConf`: archive, retention and store sync.

{.push raises: [].}

import
  std/[sequtils, strutils],
  results,
  chronos,
  stint,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p/multiaddress,
  libp2p/peerinfo,
  libp2p/protocols/kademlia/types,
  libp2p/protocols/service_discovery/types as sd_types
import logos_delivery/waku/factory/waku_conf, ../kernel_conf

const
  DefaultRetentionPolicy = "time:" & $2.days.seconds
  ValidRetentionPolicyTypes = ["time", "size"]

func retentionPolicies(policy: string): seq[string] =
  return policy
    .multiReplace((" ", ""), ("\t", ""))
    .split(";")
    .mapIt(it.strip())
    .filterIt(it.len > 0)

proc validateRetentionPolicies(policies: seq[string]): Result[void, string] =
  var seen: seq[string]
  for policy in policies:
    let parts = policy.split(":", 1)
    if parts.len != 2 or parts[1] == "":
      return err(
        "invalid retention policy format: '" & policy & "', expected '<type>:<value>'"
      )
    let policyType = parts[0].toLowerAscii()
    if policyType notin ValidRetentionPolicyTypes:
      return err(
        "unknown retention policy type: '" & policyType &
          "', valid types are: time, size"
      )
    if policyType in seen:
      return err("duplicated retention policy type: '" & policyType & "'")
    seen.add(policyType)
  return ok()

func storeSyncConf*(store: StoreConf): Opt[waku_conf.StoreSyncConf] =
  if not store.sync.enabled:
    return Opt.none(waku_conf.StoreSyncConf)
  return Opt.some(
    waku_conf.StoreSyncConf(
      rangeSec: store.sync.rangeSec,
      intervalSec: store.sync.intervalSec,
      relayJitterSec: store.sync.relayJitterSec,
    )
  )

proc storeServiceConf*(k: KernelConf): Result[Opt[StoreServiceConf], string] =
  let (store, archive) = (k.protocolsConf.store, k.nodeConf.archive)
  if not store.enabled:
    return ok(Opt.none(StoreServiceConf))
  if archive.messageDbUrl == "":
    return err("store.dbUrl is not specified")
  var policies = retentionPolicies(archive.messageRetentionPolicy)
  if policies.len == 0:
    policies = @[DefaultRetentionPolicy]
  else:
    validateRetentionPolicies(policies).isOkOr:
      return err("invalid retention policies: " & error)
  return ok(
    Opt.some(
      StoreServiceConf(
        dbMigration: archive.messageDbMigration,
        dbURl: archive.messageDbUrl,
        dbVacuum: archive.messageDbVacuum,
        maxNumDbConnections: archive.maxNumDbConnections,
        retentionPolicies: policies,
        resume: store.resume,
        storeSyncConf: store.storeSyncConf(),
      )
    )
  )

{.pop.}
