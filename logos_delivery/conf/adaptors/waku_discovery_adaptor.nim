## Discovery of the `WakuConf`: discv5, DNS discovery and Kademlia, in-process
## or in a plugin.

{.push raises: [].}

import
  std/[strutils],
  results,
  chronicles,
  chronos,
  libp2p/crypto/crypto,
  libp2p/crypto/curve25519,
  libp2p/multiaddress,
  libp2p/peerinfo,
  libp2p/protocols/kademlia/types,
  libp2p/protocols/service_discovery/types as sd_types
import
  logos_delivery/waku/factory/waku_conf,
  logos_delivery/waku/discovery/waku_kademlia,
  ../kernel_conf

logScope:
  topics = "conf waku conf"

const
  DefaultKadServiceLookupInterval* = chronos.seconds(60)
  DefaultKadRandomLookupInterval* = ZeroDuration
    ## Off: a random walk only finds peers that run the DHT themselves.

proc discv5Conf*(k: KernelConf, bootstrapEnrs: seq[string]): Opt[Discv5Conf] =
  if not k.networkConf.discovery.discv5:
    return Opt.none(Discv5Conf)
  let d = k.nodeConf.discovery
  return Opt.some(
    Discv5Conf(
      bootstrapNodes: bootstrapEnrs & k.networkConf.discovery.discv5BootstrapNodes,
      bitsPerHop: d.discv5BitsPerHop,
      bucketIpLimit: d.discv5BucketIpLimit,
      enrAutoUpdate: d.discv5EnrAutoUpdate,
      tableIpLimit: d.discv5TableIpLimit,
      udpPort: d.discv5UdpPort,
    )
  )

proc dnsDiscoveryConf*(
    enrTreeUrls: seq[string], nodeUrl: string
): Result[Opt[DnsDiscoveryConf], string] =
  ## The node's own URL wins, else the last `enrtree:` entry node.
  if nodeUrl == "" and enrTreeUrls.len == 0:
    return ok(Opt.none(DnsDiscoveryConf))
  let url =
    if nodeUrl != "":
      nodeUrl
    else:
      enrTreeUrls[^1]
  if isEmptyOrWhitespace(url):
    return err("dnsDiscovery.enrTreeUrl cannot be an empty string")
  return ok(Opt.some(DnsDiscoveryConf(enrTreeUrl: url)))

func kadInterval(sec: uint32, default: Duration): Duration =
  if sec > 0:
    return chronos.seconds(sec.int64)
  return default

proc kademliaConf*(k: KernelConf): Result[Opt[KademliaDiscoveryConf], string] =
  if not k.networkConf.discovery.kademlia or k.nodeConf.discovery.kademliaInPlugin:
    return ok(Opt.none(KademliaDiscoveryConf))
  var nodes: seq[(PeerId, seq[MultiAddress])]
  for node in k.networkConf.discovery.kadBootstrapNodes:
    let (peerId, ma) = parseFullAddress(node).valueOr:
      return err("Failed to parse kademlia bootstrap node: " & $error)
    nodes.add((peerId, @[ma]))
  let d = k.nodeConf.discovery
  return ok(
    Opt.some(
      KademliaDiscoveryConf(
        clusterId: k.networkConf.clusterId,
        bootstrapNodes: nodes,
        randomLookupInterval:
          kadInterval(d.kademliaRandomLookupIntervalSec, DefaultKadRandomLookupInterval),
        serviceLookupInterval: kadInterval(
          d.kademliaServiceLookupIntervalSec, DefaultKadServiceLookupInterval
        ),
        kadDhtConfig: KadDHTConfig.new(),
        discoConfig: sd_types.ServiceDiscoveryConfig.new(),
        clientMode: false,
        xprPublishing: true,
      )
    )
  )

proc externalDiscoveryConf*(k: KernelConf): Result[Opt[ExternalDiscoveryConf], string] =
  ## One malformed bootstrap node does not sink the rest; losing all of them
  ## would make the host read this node as a seed, so that is an error.
  if not k.networkConf.discovery.kademlia or not k.nodeConf.discovery.kademliaInPlugin:
    return ok(Opt.none(ExternalDiscoveryConf))
  let supplied = k.networkConf.discovery.kadBootstrapNodes
  var nodes: seq[string]
  for node in supplied:
    discard parseFullAddress(node).valueOr:
      notice "Ignoring unparseable plugin discovery bootstrap node",
        node = node, error = $error
      continue
    if node notin nodes:
      nodes.add(node)
  if supplied.len > 0 and nodes.len == 0:
    return err(
      "No usable plugin discovery bootstrap node among the configured: " & $supplied.len
    )
  let d = k.nodeConf.discovery
  return ok(
    Opt.some(
      ExternalDiscoveryConf(
        serviceLookupInterval: kadInterval(
          d.kademliaServiceLookupIntervalSec, DefaultKadServiceLookupInterval
        ),
        randomLookupInterval:
          kadInterval(d.kademliaRandomLookupIntervalSec, DefaultKadRandomLookupInterval),
        bootstrapNodes: nodes,
      )
    )
  )

{.pop.}
