## How the network's nodes find each other.

{.push raises: [].}

import
  std/strutils, chronicles, results, libp2p/multiaddress, libp2p/peerid, libp2p/peerinfo

logScope:
  topics = "waku conf"

type DiscoveryNetworkConf* = object
  discv5*: bool = true
  kademlia*: bool
  rendezvous*: Opt[bool] ## Unset: on for a relay node without Kademlia.
  kadBootstrapNodes*: seq[string]
    ## Kademlia hosts. A preset with Kademlia also adds its entry nodes here.
  discv5BootstrapNodes*: seq[string] ## ENRs, on top of those of the entry nodes.

proc parseKadBootstrapNodes*(
    self: DiscoveryNetworkConf
): Result[seq[(PeerId, seq[MultiAddress])], string] =
  var parsed: seq[(PeerId, seq[MultiAddress])]
  for node in self.kadBootstrapNodes:
    let (peerId, ma) = parseFullAddress(node).valueOr:
      return err("Failed to parse kademlia bootstrap node: " & $error)
    parsed.add((peerId, @[ma]))
  return ok(parsed)

proc pluginBootstrapNodes*(
    self: DiscoveryNetworkConf, logIgnored = true
): Result[seq[string], string] =
  ## One malformed node does not sink the rest. Losing all of them would make
  ## the host read this node as a seed, so that is an error.
  var nodes: seq[string]
  var ignored: seq[string]
  for node in self.kadBootstrapNodes:
    discard parseFullAddress(node).valueOr:
      if logIgnored:
        notice "Ignoring unparseable plugin discovery bootstrap node",
          node = node, error = $error
      ignored.add(node & " (" & $error & ")")
      continue
    if node notin nodes:
      nodes.add(node)
  if self.kadBootstrapNodes.len > 0 and nodes.len == 0:
    return err(
      "No usable plugin discovery bootstrap node among the configured: " &
        ignored.join("; ")
    )
  return ok(nodes)

{.pop.}
