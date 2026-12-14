## The store service of the `WakuConf`: archive, retention and store sync.

{.push raises: [].}

import results
import logos_delivery/waku/factory/[waku_conf, waku_conf_parts], ../kernel_conf

proc storeServiceConf*(k: KernelConf): Result[Opt[StoreServiceConf], string] =
  let (store, archive) = (k.protocolsConf.store, k.nodeConf.archive)
  if not store.enabled:
    return ok(Opt.none(StoreServiceConf))
  if archive.messageDbUrl == "":
    return err("store.dbUrl is not specified")
  let policies = parseRetentionPolicies(archive.messageRetentionPolicy).valueOr:
    return err("invalid retention policies: " & error)
  return ok(
    Opt.some(
      StoreServiceConf(
        dbMigration: archive.messageDbMigration,
        dbURl: archive.messageDbUrl,
        dbVacuum: archive.messageDbVacuum,
        maxNumDbConnections: archive.maxNumDbConnections,
        retentionPolicies: policies,
        storeSyncConf: store.sync,
      )
    )
  )

{.pop.}
