{.push raises: [].}

import std/strutils, results, chronicles, chronos
import
  ../../../common/databases/common,
  ../../../../../migrations/message_store_postgres/pg_migration_manager,
  ../../driver,
  ../postgres_driver

logScope:
  topics = "waku archive migration"

const SchemaVersion* = 9 # increase this when there is an update in the database schema

proc breakIntoStatements*(script: string): seq[string] =
  ## Given a full migration script, that can potentially contain a list
  ## of SQL statements, this proc splits it into the contained isolated statements
  ## that should be executed one after the other.
  var statements = newSeq[string]()

  let lines = script.split('\n')

  var simpleStmt: string
  var plSqlStatement: string
  var insidePlSqlScript = false
  for line in lines:
    if line.strip().len == 0:
      continue

    if insidePlSqlScript:
      if line.contains("END $$"):
        ## End of the Pl/SQL script
        plSqlStatement &= line
        statements.add(plSqlStatement)
        plSqlStatement = ""
        insidePlSqlScript = false
        continue
      else:
        plSqlStatement &= line & "\n"

    if line.contains("DO $$"):
      ## Beginning of the Pl/SQL script
      insidePlSqlScript = true
      plSqlStatement &= line & "\n"

    if not insidePlSqlScript:
      if line.contains(';'):
        ## End of simple statement
        simpleStmt &= line
        statements.add(simpleStmt)
        simpleStmt = ""
      else:
        simpleStmt &= line & "\n"

  return statements

proc runMigrationScripts(
    driver: PostgresDriver, scripts: seq[string]
): Future[DatabaseResult[void]] {.async.} =
  for script in scripts:
    for statement in script.breakIntoStatements():
      debug "Executing migration statement", statement = statement

      (await driver.performWriteQuery(statement)).isOkOr:
        return
          err("failed to execute migration statement: '" & statement & "': " & error)

      debug "Migration statement executed successfully", statement = statement

  return ok()

proc migrate*(
    driver: PostgresDriver, targetVersion = SchemaVersion
): Future[DatabaseResult[void]] {.async.} =
  info "Starting message store's postgres database migration"

  let currentVersion = (await driver.getCurrentVersion()).valueOr:
    return err("migrate error could not retrieve current version: " & $error)

  if currentVersion == targetVersion:
    debug "Database schema is up to date",
      currentVersion = currentVersion, targetVersion = targetVersion
    return ok()

  info "Database schema is outdated",
    currentVersion = currentVersion, targetVersion = targetVersion

  # Load migration scripts
  let scripts = pg_migration_manager.getMigrationScripts(currentVersion, targetVersion)

  # Lock the db
  (await driver.acquireDatabaseLock()).isOkOr:
    return err("failed to lock the db: " & error)

  # Run the migration scripts. The lock is released without a `return` in the `finally`
  # branch, because that `return` would replace the error of a failed statement.
  var migrated: DatabaseResult[void]
  var unlocked: ArchiveDriverResult[void]
  try:
    migrated = await driver.runMigrationScripts(scripts)
  finally:
    unlocked = await driver.releaseDatabaseLock()

  unlocked.isOkOr:
    let unlockError = "failed to unlock the db: " & error
    migrated.isOkOr:
      return err(error & "; " & unlockError)
    return err(unlockError)

  migrated.isOkOr:
    return err(error)

  info "Finished message store's postgres database migration"

  return ok()
