{.used.}

import std/[strutils, os, sequtils], results, testutils/unittests, sqlite3_abi
import
  logos_delivery/waku/common/databases/db_sqlite {.all.}, ../waku_archive/archive_utils

template sourceDir(): string =
  currentSourcePath.rsplit(DirSep, 1)[0]

# The build host reads this path at compile time. In a cross build `DirSep` and `/` of
# `std/os` follow the target OS, so the path is built with '/' only. The repository root
# is three path components above this file.
const MessageStoreMigrationPath =
  currentSourcePath.replace('\\', '/').rsplit('/', 3)[0] & "/migrations/message_store"

suite "SQLite - migrations":
  test "set and get user version":
    ## Given
    let database = newSqliteDatabase()

    ## When
    let setRes = database.setUserVersion(5)
    let getRes = database.getUserVersion()

    ## Then
    check:
      setRes.isOk()
      getRes.isOk()

    let version = getRes.tryGet()
    check:
      version == 5

    ## Cleanup
    database.close()

  test "filter and order migration script file paths":
    ## Given
    let paths = @[
      sourceDir / "00001_valid.up.sql",
      sourceDir / "00002_alsoValidWithUpperCaseExtension.UP.SQL",
      sourceDir / "00007_unorderedValid.up.sql",
      sourceDir / "00003_validRepeated.up.sql",
      sourceDir / "00003_validRepeated.up.sql",
      sourceDir / "00666_noMigrationScript.bmp",
      sourceDir / "00X00_invalidVersion.down.sql",
      sourceDir / "00008_notWithinVersionRange.up.sql",
    ]

    let
      lowerVersion = 0
      highVersion = 7

    ## When
    var migrationSciptPaths: seq[string]
    migrationSciptPaths =
      filterMigrationScripts(paths, lowerVersion, highVersion, direction = "up")
    migrationSciptPaths = sortMigrationScripts(migrationSciptPaths)

    ## Then
    check:
      migrationSciptPaths ==
        @[
          sourceDir / "00001_valid.up.sql",
          sourceDir / "00002_alsoValidWithUpperCaseExtension.UP.SQL",
          sourceDir / "00003_validRepeated.up.sql",
          sourceDir / "00003_validRepeated.up.sql",
          sourceDir / "00007_unorderedValid.up.sql",
        ]

  test "break migration scripts into queries":
    ## Given
    let statement1 = """CREATE TABLE contacts1 (
                          contact_id INTEGER PRIMARY KEY,
                          first_name TEXT NOT NULL,
                          last_name TEXT NOT NULL,
                          email TEXT NOT NULL UNIQUE,
                          phone TEXT NOT NULL UNIQUE
                        );"""
    let statement2 = """CREATE TABLE contacts2 (
                          contact_id INTEGER PRIMARY KEY,
                          first_name TEXT NOT NULL,
                          last_name TEXT NOT NULL,
                          email TEXT NOT NULL UNIQUE,
                          phone TEXT NOT NULL UNIQUE
                        );"""
    let script = statement1 & statement2

    ## When
    let statements = script.breakIntoStatements()

    ## Then
    check:
      statements == @[statement1, statement2]

  test "break statements script into queries - empty statements":
    ## Given
    let statement1 = """CREATE TABLE contacts1 (
                          contact_id INTEGER PRIMARY KEY,
                          first_name TEXT NOT NULL,
                          last_name TEXT NOT NULL,
                          email TEXT NOT NULL UNIQUE,
                          phone TEXT NOT NULL UNIQUE
                        );"""
    let statement2 = """CREATE TABLE contacts2 (
                          contact_id INTEGER PRIMARY KEY,
                          first_name TEXT NOT NULL,
                          last_name TEXT NOT NULL,
                          email TEXT NOT NULL UNIQUE,
                          phone TEXT NOT NULL UNIQUE
                        );"""
    let script = statement1 & "; ;" & statement2

    ## When
    let statements = script.breakIntoStatements()

    ## Then
    check:
      statements == @[statement1, statement2]

  test "migrate runs the in-memory scripts above the user_version in version order":
    ## Given a database at version 1, and scripts that are not in version order
    let database = newSqliteDatabase()
    database.setUserVersion(1).expect("the user version")

    let scripts = [
      SqliteMigrationScript(version: 3, content: "INSERT INTO t (v) VALUES (3);"),
      SqliteMigrationScript(version: 1, content: "CREATE TABLE below (v INTEGER);"),
      SqliteMigrationScript(
        version: 2, content: "CREATE TABLE t (v INTEGER); INSERT INTO t (v) VALUES (2);"
      ),
      SqliteMigrationScript(version: 4, content: "CREATE TABLE above (v INTEGER);"),
    ]

    ## When
    migrate(database, 3, scripts).expect("the migration to version 3")

    ## Then script 2 has run before script 3, and scripts 1 and 4 have not run
    var values: seq[int64]
    proc onValue(s: ptr sqlite3_stmt) =
      values.add(sqlite3_column_int64(s, 0))

    discard
      database.query("SELECT v FROM t ORDER BY rowid;", onValue).expect("the rows")

    var tables: seq[string]
    proc onTable(s: ptr sqlite3_stmt) =
      tables.add($cstring(sqlite3_column_text(s, 0)))

    discard database
      .query("SELECT name FROM sqlite_master WHERE type = 'table';", onTable)
      .expect("the table names")

    check:
      values == @[2'i64, 3'i64]
      tables == @["t"]
      database.getUserVersion().expect("the user version") == 3

    ## Cleanup
    database.close()

  test "embedMigrationScripts reads the up scripts of a folder":
    ## Given the scripts of the message store, which are numbered from 1 without a gap
    const scripts = embedMigrationScripts(MessageStoreMigrationPath)

    ## Then
    check:
      scripts.len > 0
      scripts.mapIt(it.version) == toSeq(1'i64 .. int64(scripts.len))
      scripts.allIt(it.content.len > 0)
      "CREATE TABLE" in scripts[0].content

  test "a file is an up script only when its name starts with a version":
    ## Given a badly named script, read at compile time as embedMigrationScripts does
    const badlyNamedAtCompileTime = upScriptVersion("00X00_invalidVersion.up.sql")

    ## Then
    check:
      upScriptVersion(sourceDir / "00011_addProofColumn.up.sql") == Opt.some(11'i64)
      upScriptVersion(sourceDir / "00002_upperCaseExtension.UP.SQL") == Opt.some(2'i64)
      upScriptVersion(sourceDir / "00X00_invalidVersion.up.sql").isNone()
      upScriptVersion(sourceDir / "00012-noUnderscore.up.sql").isNone()
      upScriptVersion(sourceDir / "noVersion.up.sql").isNone()
      upScriptVersion(sourceDir / "00003_downScript.down.sql").isNone()
      upScriptVersion(sourceDir / "00004_noMigrationScript.bmp").isNone()
      badlyNamedAtCompileTime.isNone()
