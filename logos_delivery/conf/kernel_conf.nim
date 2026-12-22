## The kernel config: the network, the protocols this node runs and its own
## settings.

{.push raises: [].}

import std/strutils, results
import
  logos_delivery/waku/common/utils/parse_size_units,
  logos_delivery/waku/factory/waku_conf_parts
import ./network/network_conf, ./protocols/protocols_conf, ./node/node_conf

export network_conf, protocols_conf, node_conf

type KernelConf* = object
  networkConf*: NetworkConf
  protocolsConf*: ProtocolsConf
  nodeConf*: NodeConf

func checkShards(self: KernelConf): Result[void, string] =
  let sharding = self.networkConf.sharding
  if self.networkConf.extraListenShards.len > 0 and sharding.kind != AutoSharding:
    return err("extra-listen-shard needs auto-sharding")
  if sharding.kind == AutoSharding:
    if sharding.shards.hasDuplicates():
      return err("the network repeats a shard: " & $sharding.shards)
    for shard in self.nodeConf.subscriptions.shards:
      if shard notin sharding.shards:
        return err("subscribed shard is not a shard of the network: " & $shard)
  return ok()

func rlnActive(self: KernelConf): bool =
  let rln = self.networkConf.rln
  return rln.enabled.get(rln.required and self.protocolsConf.relay)

func checkRln(self: KernelConf): Result[void, string] =
  ## A relay node on a contract-backed RLN network cannot disable RLN, and an
  ## enabled on-chain RLN network needs a positive epoch size.
  let rln = self.networkConf.rln
  if self.protocolsConf.relay and rln.required and rln.ethContractAddress != "" and
      rln.enabled == Opt.some(false):
    return err("the network mandates RLN relay: cannot relay with RLN disabled")
  if self.rlnActive() and rln.ethContractAddress != "" and rln.epochSizeSec == 0:
    return err("the RLN epoch size must be at least 1 second")
  return ok()

func checkPeerManager(self: KernelConf): Result[void, string] =
  parseRelayServiceRatio(self.nodeConf.peerManager.relayServiceRatio).isOkOr:
    return err("invalid relay-service-ratio: " & error)
  return ok()

func checkNoEmptyStrings(self: KernelConf): Result[void, string] =
  if isEmptyOrWhitespace(self.nodeConf.peerManager.relayServiceRatio):
    return err("relay-service-ratio is an empty string")
  for node in self.networkConf.entryNodes:
    if isEmptyOrWhitespace(node):
      return err("entry node is an empty string")
  # Empty strings mean unset on these fields; whitespace-only values are errors.
  for (name, value) in [
    ("dns4-domain-name", self.nodeConf.transport.dns4DomainName),
    ("storenode", self.protocolsConf.store.storeNode),
    ("lightpushnode", self.protocolsConf.lightpush.lightpushNode),
    ("filternode", self.protocolsConf.filter.filterNode),
    ("peer-exchange-node", self.nodeConf.discovery.peerExchangeNode),
  ]:
    if value.len > 0 and isEmptyOrWhitespace(value):
      return err(name & " is only whitespace")
  if self.rlnActive():
    for (name, value) in [
      ("rln-relay-eth-contract-address", self.networkConf.rln.ethContractAddress),
      ("rln-relay-cred-path", self.nodeConf.rln.credPath),
      ("rln-relay-cred-password", self.nodeConf.rln.credPassword),
    ]:
      if value.len > 0 and isEmptyOrWhitespace(value):
        return err(name & " is only whitespace")
  return ok()

proc validate*(self: KernelConf): Result[void, string] =
  ## Checks the parts against each other, the transport settings, blank strings,
  ## the relay-service ratio and the message size. The kernel checks the other
  ## values when it reads them.
  self.checkShards().isOkOr:
    return err("invalid sharding: " & error)
  self.checkRln().isOkOr:
    return err("invalid RLN config: " & error)
  self.nodeConf.transport.validate().isOkOr:
    return err("invalid transport config: " & error)
  self.checkNoEmptyStrings().isOkOr:
    return err("blank config value: " & error)
  self.checkPeerManager().isOkOr:
    return err("invalid peer manager config: " & error)
  checkMaxMessageSize(self.networkConf.maxMessageSizeBytes).isOkOr:
    return err("invalid network config: " & error)
  return ok()

{.pop.}
