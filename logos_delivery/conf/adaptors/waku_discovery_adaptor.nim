## Discovery of the `WakuConf`: discv5, DNS discovery and Kademlia, in-process
## or in a plugin.

{.push raises: [].}

import
  std/[strutils],
  results,
  chronicles,
  chronos,
  libp2p/peerinfo,
  libp2p/protocols/service_discovery/types as sd_types
import
  logos_delivery/waku/factory/[waku_conf, waku_conf_parts],
  logos_delivery/waku/discovery/waku_kademlia,
  ../kernel_conf

logScope:
  topics = "conf waku conf"

const DefaultKadServiceLookupInterval* = chronos.seconds(60)

proc discv5Conf*(k: KernelConf, bootstrapEnrs: seq[string]): Opt[Discv5Conf] =
  if not k.networkConf.discovery.discv5:
    return Opt.none(Discv5Conf)
  let d = k.nodeConf.discovery
  return Opt.some(
    Discv5Conf(
      bootstrapNodes: bootstrapEnrs & k.networkConf.discovery.discv5BootstrapNodes,
      enrAutoUpdate: d.discv5EnrAutoUpdate,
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

func lookupIntervals(d: DiscoveryNodeConf): (Duration, Duration) =
  ## (random, service). A random interval of 0 turns random lookups off; a
  ## service interval of 0 keeps the default.
  let service =
    if d.kademliaServiceLookupIntervalSec > 0:
      chronos.seconds(int64(d.kademliaServiceLookupIntervalSec))
    else:
      DefaultKadServiceLookupInterval
  return (chronos.seconds(int64(d.kademliaRandomLookupIntervalSec)), service)

proc kademliaConf*(k: KernelConf): Result[Opt[KademliaDiscoveryConf], string] =
  if not k.networkConf.discovery.kademlia or k.nodeConf.discovery.kademliaInPlugin:
    return ok(Opt.none(KademliaDiscoveryConf))
  let nodes = ?parseKadBootstrapNodes(k.networkConf.discovery.kadBootstrapNodes)
  let (random, service) = lookupIntervals(k.nodeConf.discovery)
  return ok(
    Opt.some(
      KademliaDiscoveryConf(
        clusterId: k.networkConf.clusterId,
        bootstrapNodes: nodes,
        randomLookupInterval: random,
        serviceLookupInterval: service,
        kadDhtConfig: KadDHTConfig.new(),
        discoConfig: sd_types.ServiceDiscoveryConfig.new(),
        clientMode: false,
        xprPublishing: true,
      )
    )
  )

proc externalDiscoveryConf*(k: KernelConf): Result[Opt[ExternalDiscoveryConf], string] =
  if not k.networkConf.discovery.kademlia or not k.nodeConf.discovery.kademliaInPlugin:
    return ok(Opt.none(ExternalDiscoveryConf))
  let nodes = ?pluginBootstrapNodes(k.networkConf.discovery.kadBootstrapNodes)
  let (random, service) = lookupIntervals(k.nodeConf.discovery)
  return ok(
    Opt.some(
      ExternalDiscoveryConf(
        serviceLookupInterval: service,
        randomLookupInterval: random,
        bootstrapNodes: nodes,
      )
    )
  )

{.pop.}
