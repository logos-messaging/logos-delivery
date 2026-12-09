{.used.}

import std/sequtils, testutils/unittests, chronos
import
  logos_delivery/waku/[
    waku_archive,
    waku_archive/driver/sqlite_driver,
    waku_archive/driver/sqlite_driver/migrations,
    common/databases/db_sqlite,
    waku_core,
  ],
  ../waku_archive/archive_utils,
  ../testlib/wakucore

suite "SQLite driver":
  test "init driver and database":
    ## Given
    let database = newSqliteDatabase()

    ## When
    let driverRes = SqliteDriver.new(database)

    ## Then
    check:
      driverRes.isOk()

    let driver: ArchiveDriver = driverRes.tryGet()
    check:
      not driver.isNil()

    ## Cleanup
    (waitFor driver.close()).expect("driver to close")

  test "a new database is migrated to the current schema version":
    ## Given
    let database = newSqliteDatabase()

    ## When
    migrate(database).expect("the migration to the current version")

    ## Then
    check database.getUserVersion().expect("the user version") == SchemaVersion

    ## Cleanup
    database.close()

  test "a database that the driver created is migrated without a script":
    ## Given
    let database = newSqliteDatabase()
    let driver = SqliteDriver.new(database).expect("the driver")

    let msg = fakeWakuMessage()
    let msgHash = computeMessageHash(DefaultPubsubTopic, msg)
    require:
      (waitFor driver.put(msgHash, DefaultPubsubTopic, msg)).isOk()
      database.getUserVersion().expect("the user version") == 0

    ## When
    let migrated = migrate(database)

    ## Then
    check:
      migrated.isOk()
      database.getUserVersion().expect("the user version") == SchemaVersion
      (waitFor driver.getAllMessages()).tryGet().len == 1

    ## Cleanup
    (waitFor driver.close()).expect("driver to close")

  test "insert a message":
    ## Given
    const contentTopic = "test-content-topic"
    const meta = "test meta"

    let driver = newSqliteArchiveDriver()

    let msg = fakeWakuMessage(contentTopic = contentTopic, meta = meta)
    let msgHash = computeMessageHash(DefaultPubsubTopic, msg)

    ## When
    let putRes = waitFor driver.put(msgHash, DefaultPubsubTopic, msg)

    ## Then
    check:
      putRes.isOk()

    let storedMsg = (waitFor driver.getAllMessages()).tryGet()
    check:
      storedMsg.len == 1
      storedMsg.all do(item: auto) -> bool:
        let (hash, pubsubTopic, actualMsg) = item
        actualMsg.contentTopic == contentTopic and pubsubTopic == DefaultPubsubTopic and
          hash == msgHash and msg.meta == actualMsg.meta

    ## Cleanup
    (waitFor driver.close()).expect("driver to close")
