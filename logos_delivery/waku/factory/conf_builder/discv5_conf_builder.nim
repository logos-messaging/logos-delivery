import chronicles, std/[net, sequtils], results
import ../waku_conf

logScope:
  topics = "waku conf builder discv5"

const
  DefaultDiscv5Enabled*: bool = false
  DefaultDiscv5EnrAutoUpdate: bool = true
  DefaultDiscv5UdpPort: Port = Port(9000)

###########################
## Discv5 Config Builder ##
###########################
type Discv5ConfBuilder* = object
  enabled*: Opt[bool]

  bootstrapNodes*: seq[string]
  enrAutoUpdate*: Opt[bool]
  udpPort*: Opt[Port]

proc init*(T: type Discv5ConfBuilder): Discv5ConfBuilder =
  Discv5ConfBuilder()

proc withEnabled*(b: var Discv5ConfBuilder, enabled: bool) =
  b.enabled = Opt.some(enabled)

proc withEnrAutoUpdate*(b: var Discv5ConfBuilder, enrAutoUpdate: bool) =
  b.enrAutoUpdate = Opt.some(enrAutoUpdate)

proc withUdpPort*(b: var Discv5ConfBuilder, udpPort: Port) =
  b.udpPort = Opt.some(udpPort)

proc withUdpPort*(b: var Discv5ConfBuilder, udpPort: uint16) =
  b.udpPort = Opt.some(Port(udpPort))

proc withBootstrapNodes*(b: var Discv5ConfBuilder, bootstrapNodes: seq[string]) =
  # TODO: validate ENRs?
  b.bootstrapNodes = concat(b.bootstrapNodes, bootstrapNodes)

proc build*(b: Discv5ConfBuilder): Result[Opt[Discv5Conf], string] =
  if not b.enabled.get(DefaultDiscv5Enabled):
    return ok(Opt.none(Discv5Conf))

  return ok(
    Opt.some(
      Discv5Conf(
        bootstrapNodes: b.bootstrapNodes,
        enrAutoUpdate: b.enrAutoUpdate.get(DefaultDiscv5EnrAutoUpdate),
        udpPort: b.udpPort.get(DefaultDiscv5UdpPort),
      )
    )
  )
