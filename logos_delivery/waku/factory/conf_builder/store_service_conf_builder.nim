import chronicles, results
import ../waku_conf, ../waku_conf_parts, ./store_sync_conf_builder

logScope:
  topics = "waku conf builder store service"

const
  DefaultStoreEnabled: bool = false
  DefaultStoreDbMigration: bool = true
  DefaultStoreDbVacuum: bool = false
  DefaultStoreMaxNumDbConnections: int = 50

##################################
## Store Service Config Builder ##
##################################
type StoreServiceConfBuilder* = object
  enabled*: Opt[bool]

  dbMigration*: Opt[bool]
  dbURl*: Opt[string]
  dbVacuum*: Opt[bool]
  maxNumDbConnections*: Opt[int]
  retentionPolicies*: string
  storeSyncConf*: StoreSyncConfBuilder

proc init*(T: type StoreServiceConfBuilder): StoreServiceConfBuilder =
  StoreServiceConfBuilder(storeSyncConf: StoreSyncConfBuilder.init())

proc withEnabled*(b: var StoreServiceConfBuilder, enabled: bool) =
  b.enabled = Opt.some(enabled)

proc withDbMigration*(b: var StoreServiceConfBuilder, dbMigration: bool) =
  b.dbMigration = Opt.some(dbMigration)

proc withDbUrl*(b: var StoreServiceConfBuilder, dbUrl: string) =
  b.dbURl = Opt.some(dbUrl)

proc withDbVacuum*(b: var StoreServiceConfBuilder, dbVacuum: bool) =
  b.dbVacuum = Opt.some(dbVacuum)

proc withMaxNumDbConnections*(
    b: var StoreServiceConfBuilder, maxNumDbConnections: int
) =
  b.maxNumDbConnections = Opt.some(maxNumDbConnections)

proc withRetentionPolicies*(b: var StoreServiceConfBuilder, retentionPolicies: string) =
  b.retentionPolicies = retentionPolicies

proc build*(b: StoreServiceConfBuilder): Result[Opt[StoreServiceConf], string] =
  if not b.enabled.get(DefaultStoreEnabled):
    return ok(Opt.none(StoreServiceConf))

  if b.dbUrl.get("") == "":
    return err "store.dbUrl is not specified"

  let storeSyncConf = b.storeSyncConf.build().valueOr:
    return err("Store Sync Conf failed to build")

  let retentionPolicies = parseRetentionPolicies(b.retentionPolicies).valueOr:
    return err("invalid retention policies: " & error)

  return ok(
    Opt.some(
      StoreServiceConf(
        dbMigration: b.dbMigration.get(DefaultStoreDbMigration),
        dbURl: b.dbUrl.get(),
        dbVacuum: b.dbVacuum.get(DefaultStoreDbVacuum),
        maxNumDbConnections: b.maxNumDbConnections.get(DefaultStoreMaxNumDbConnections),
        retentionPolicies: retentionPolicies,
        storeSyncConf: storeSyncConf,
      )
    )
  )
