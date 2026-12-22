import chronicles, std/[net, sequtils], results
import ../waku_conf, ../waku_conf_parts

logScope:
  topics = "waku conf builder rest server"

const
  DefaultRestEnabled: bool = false
  DefaultRestPort: Port = Port(8645)
  DefaultRestAdmin: bool = false
  DefaultRestMessagingCacheCapacity*: uint32 = 50

################################
## REST Server Config Builder ##
################################
type RestServerConfBuilder* = object
  enabled*: Opt[bool]

  allowOrigin*: seq[string]
  listenAddress*: Opt[IpAddress]
  port*: Opt[Port]
  admin*: Opt[bool]
  relayCacheCapacity*: Opt[uint32]
  messagingCacheCapacity*: Opt[uint32]

proc init*(T: type RestServerConfBuilder): RestServerConfBuilder =
  RestServerConfBuilder()

proc withEnabled*(b: var RestServerConfBuilder, enabled: bool) =
  b.enabled = Opt.some(enabled)

proc withAllowOrigin*(b: var RestServerConfBuilder, allowOrigin: seq[string]) =
  b.allowOrigin = concat(b.allowOrigin, allowOrigin)

proc withListenAddress*(b: var RestServerConfBuilder, listenAddress: IpAddress) =
  b.listenAddress = Opt.some(listenAddress)

proc withPort*(b: var RestServerConfBuilder, port: Port) =
  b.port = Opt.some(port)

proc withPort*(b: var RestServerConfBuilder, port: uint16) =
  b.port = Opt.some(Port(port))

proc withAdmin*(b: var RestServerConfBuilder, admin: bool) =
  b.admin = Opt.some(admin)

proc withRelayCacheCapacity*(b: var RestServerConfBuilder, relayCacheCapacity: uint32) =
  b.relayCacheCapacity = Opt.some(relayCacheCapacity)

proc withMessagingCacheCapacity*(
    b: var RestServerConfBuilder, messagingCacheCapacity: uint32
) =
  b.messagingCacheCapacity = Opt.some(messagingCacheCapacity)

proc build*(b: RestServerConfBuilder): Result[Opt[RestServerConf], string] =
  if not b.enabled.get(DefaultRestEnabled):
    return ok(Opt.none(RestServerConf))
  if b.listenAddress.isNone():
    return err("restServer.listenAddress is not specified")
  if b.relayCacheCapacity.isNone():
    return err("restServer.relayCacheCapacity is not specified")
  let conf = ?restServerConf(
    b.listenAddress.get(),
    b.port.get(DefaultRestPort),
    b.admin.get(DefaultRestAdmin),
    b.relayCacheCapacity.get(),
    b.messagingCacheCapacity.get(DefaultRestMessagingCacheCapacity),
    b.allowOrigin,
  )
  return ok(Opt.some(conf))
