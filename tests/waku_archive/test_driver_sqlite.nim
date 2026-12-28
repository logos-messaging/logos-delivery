{.used.}

import std/[sequtils, strutils], testutils/unittests, chronos, sqlite3_abi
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

proc messageColumns(database: SqliteDatabase): seq[string] =
  var columns: seq[string]
  proc onRow(s: ptr sqlite3_stmt) =
    columns.add($cstring(sqlite3_column_text(s, 0)))

  discard database.query("SELECT name FROM pragma_table_info('Message')", onRow).expect(
      "the column list"
    )
  return columns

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

  test "a version 10 database gets the proof column":
    ## Given
    let database = newSqliteDatabase()
    migrate(database, targetVersion = 10).expect("the migration to version 10")
    check "proof" notin database.messageColumns()

    ## When
    migrate(database).expect("the migration to the current version")

    ## Then
    check:
      "proof" in database.messageColumns()
      database.getUserVersion().expect("the user version") == SchemaVersion

    ## Cleanup
    database.close()

  test "a version 10 table without a user_version gets the proof column":
    ## Given a version 10 table whose database has no user_version
    let database = newSqliteDatabase()
    discard database
      .query(
        "CREATE TABLE Message (messageHash BLOB NOT NULL PRIMARY KEY," &
          " pubsubTopic BLOB NOT NULL, contentTopic BLOB NOT NULL, payload BLOB," &
          " version INTEGER NOT NULL, timestamp INTEGER NOT NULL, meta BLOB)" &
          " WITHOUT ROWID;",
        NoopRowHandler,
      )
      .expect("the version 10 table")
    discard database
      .query(
        "INSERT INTO Message (messageHash, pubsubTopic, contentTopic, payload," &
          " version, timestamp, meta) VALUES (x'" & "ab".repeat(32) &
          "', 'pubsub-topic', 'content-topic', x'0102', 0, 1, NULL);",
        NoopRowHandler,
      )
      .expect("the stored message")
    require database.getUserVersion().expect("the user version") == 0

    ## When
    migrate(database).expect("the migration to the current version")

    ## Then
    check:
      "proof" in database.messageColumns()
      database.getUserVersion().expect("the user version") == SchemaVersion

    let driver = SqliteDriver.new(database).expect("the driver")
    let allMessages = (waitFor driver.getAllMessages()).tryGet()
    check:
      allMessages.len == 1
      allMessages[0][2].payload == @[byte 1, 2]
      allMessages[0][2].proof.len == 0

    ## Cleanup
    (waitFor driver.close()).expect("driver to close")

  test "a database created without migrations has the proof column":
    ## Given
    let database = newSqliteDatabase()

    ## When
    let driver = SqliteDriver.new(database).expect("the driver")

    ## Then
    check "proof" in database.messageColumns()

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

  test "a stored message keeps its proof":
    ## Given
    let driver = newSqliteArchiveDriver()

    let
      proof = @[byte 1, 2, 3, 0, 255]
      msgWithProof = fakeWakuMessage(payload = "with a proof", proof = proof)
      msgWithoutProof = fakeWakuMessage(payload = "without a proof")
      hashWithProof = computeMessageHash(DefaultPubsubTopic, msgWithProof)
      hashWithoutProof = computeMessageHash(DefaultPubsubTopic, msgWithoutProof)

    ## When
    require:
      (waitFor driver.put(hashWithProof, DefaultPubsubTopic, msgWithProof)).isOk()
      (waitFor driver.put(hashWithoutProof, DefaultPubsubTopic, msgWithoutProof)).isOk()

    ## Then
    let allMessages = (waitFor driver.getAllMessages()).tryGet()
    check allMessages.len == 2
    for (hash, _, storedMsg) in allMessages:
      if hash == hashWithProof:
        check storedMsg.proof == proof
      else:
        check storedMsg.proof.len == 0

    let queried = (
      waitFor driver.getMessages(includeData = true, hashes = @[hashWithProof])
    ).tryGet()
    check:
      queried.len == 1
      queried[0][2].proof == proof

    ## Cleanup
    (waitFor driver.close()).expect("driver to close")

  test "closing sqlite driver twice is idempotent":
    let driver = newSqliteArchiveDriver()
    let msg = fakeWakuMessage()
    let msgHash = computeMessageHash(DefaultPubsubTopic, msg)
    let inserted =
      (waitFor driver.put(msgHash, DefaultPubsubTopic, msg)).expect("driver to put")
    require inserted

    (waitFor driver.close()).expect("first driver close")
    (waitFor driver.close()).expect("second driver close")
    let putAfterClose = waitFor driver.put(msgHash, DefaultPubsubTopic, msg)
    let countAfterClose = waitFor driver.getMessagesCount()
    check:
      putAfterClose.isErr()
      countAfterClose.isErr()
