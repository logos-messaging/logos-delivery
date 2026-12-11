import chronicles, results, logos_delivery/waku/discovery/waku_kademlia
import chronos
import libp2p/[peerid, multiaddress, peerinfo]
import libp2p/protocols/kademlia/types
import libp2p/protocols/service_discovery/types as sd_types

logScope:
  topics = "waku conf builder kademlia discovery"

const
  DefaultKadEnabled*: bool = false
  DefaultRandomLookupInterval* = ZeroDuration
    ## Off by default. A random walk retrieves the *self-published* record of
    ## every DHT peer it meets, so it can only ever return peers that run the
    ## DHT themselves: under plugin-hosted discovery those are the hosts, not
    ## the delivery nodes they advertise for. Service lookups are what find
    ## delivery peers. A positive `--kad-random-lookup-interval` turns the
    ## loop back on.
  DefaultServiceLookupInterval* = chronos.seconds(60)

type KademliaDiscoveryConfBuilder* = object
  enabled*: Opt[bool]
  bootstrapNodes*: seq[string]
  randomLookupInterval*: Opt[Duration]
  serviceLookupInterval*: Opt[Duration]

proc init*(T: type KademliaDiscoveryConfBuilder): KademliaDiscoveryConfBuilder =
  KademliaDiscoveryConfBuilder()

proc withEnabled*(b: var KademliaDiscoveryConfBuilder, enabled: bool) =
  b.enabled = Opt.some(enabled)

proc withBootstrapNodes*(
    b: var KademliaDiscoveryConfBuilder, bootstrapNodes: seq[string]
) =
  b.bootstrapNodes = bootstrapNodes

proc withRandomLookupInterval*(
    b: var KademliaDiscoveryConfBuilder, interval: Duration
) =
  b.randomLookupInterval = Opt.some(interval)

proc withServiceLookupInterval*(
    b: var KademliaDiscoveryConfBuilder, interval: Duration
) =
  b.serviceLookupInterval = Opt.some(interval)

func isEnabled*(b: KademliaDiscoveryConfBuilder): bool =
  ## Whether kademlia runs, on whichever host. An explicit setting wins;
  ## unset, any bootstrap node turns it on.
  b.enabled.get(DefaultKadEnabled or b.bootstrapNodes.len > 0)

proc build*(
    b: KademliaDiscoveryConfBuilder, clusterId: uint16
): Result[Opt[KademliaDiscoveryConf], string] =
  if not b.isEnabled():
    return ok(Opt.none(KademliaDiscoveryConf))

  var parsedNodes: seq[(PeerId, seq[MultiAddress])]
  for nodeStr in b.bootstrapNodes:
    let (peerId, ma) = parseFullAddress(nodeStr).valueOr:
      return err("Failed to parse kademlia bootstrap node: " & $error)
    parsedNodes.add((peerId, @[ma]))

  return ok(
    Opt.some(
      KademliaDiscoveryConf(
        clusterId: clusterId,
        bootstrapNodes: parsedNodes,
        randomLookupInterval: b.randomLookupInterval.get(DefaultRandomLookupInterval),
        serviceLookupInterval: b.serviceLookupInterval.get(DefaultServiceLookupInterval),
        kadDhtConfig: KadDHTConfig.new(),
        discoConfig: sd_types.ServiceDiscoveryConfig.new(),
        clientMode: false,
        xprPublishing: true,
      )
    )
  )
