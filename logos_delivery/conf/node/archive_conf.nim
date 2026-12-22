## The message archive a store node keeps.

{.push raises: [].}

type ArchiveConf* = object
  messageDbUrl*: string = "sqlite://store.sqlite3"
  messageRetentionPolicy*: string = "time:172800"
  messageDbVacuum*: bool
  messageDbMigration*: bool = true
  maxNumDbConnections*: int = 50

{.pop.}
