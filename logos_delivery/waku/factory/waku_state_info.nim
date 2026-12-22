## This module is aimed to collect and provide information about the state of the node,
## such as its version, metrics values, etc.
## It has been originally designed to be used by the debug API, which acts as a consumer of
## this information, but any other module can populate the information it needs to be
## accessible through the debug API.

import std/[json, strutils]
import metrics, eth/p2p/discoveryv5/enr, libp2p/peerid
import logos_delivery/waku/[waku_node, net/bound_ports]
import logos_delivery/conf/kernel_conf

type
  NodeInfoId* {.pure.} = enum
    Version
    Metrics
    Multiaddrs
    ENR
    PeerId
    MixPubKey
    BoundPorts
    # TODO: remove the deprecated `MyBoundPorts` alias once `BoundPorts` lands
    # in all consumers.
    MyBoundPorts
    MaxMessageSize
    IsRunning
    StoreNodes

  WakuStateInfo* {.requiresInit.} = object
    node: WakuNode
    conf: KernelConf

proc getAllPossibleInfoItemIds*(self: WakuStateInfo): seq[NodeInfoId] =
  ## Returns all possible options that can be queried to learn about the node's information.
  var ret = newSeq[NodeInfoId](0)
  for item in NodeInfoId:
    ret.add(item)
  return ret

proc getMetrics(): string =
  {.gcsafe.}:
    return defaultRegistry.toText() ## defaultRegistry is {.global.} in metrics module

proc getNodeInfoItem*(self: WakuStateInfo, infoItemId: NodeInfoId): string =
  ## Returns the content of the info item with the given id if it exists.
  case infoItemId
  of NodeInfoId.Version:
    return git_version
  of NodeInfoId.Metrics:
    return getMetrics()
  of NodeInfoId.Multiaddrs:
    return self.node.info().listenAddresses.join(",")
  of NodeInfoId.ENR:
    return self.node.enr.toURI()
  of NodeInfoId.PeerId:
    return $PeerId(self.node.peerId())
  of NodeInfoId.BoundPorts, NodeInfoId.MyBoundPorts:
    return $self.node.ports
  of NodeInfoId.MixPubKey:
    ## Empty when the mix protocol is not mounted on this node, or holds no key.
    return self.node.mixPubKeyHex().get("")
  of NodeInfoId.MaxMessageSize:
    ## Configured max message size (in bytes) for this node.
    return $self.conf.networkConf.maxMessageSizeBytes
  of NodeInfoId.IsRunning:
    ## "true" between a successful start and stop, "false" otherwise.
    return $self.node.started
  of NodeInfoId.StoreNodes:
    ## The preset's store nodes and `storenode`, as a JSON array of multiaddrs.
    return $(%self.conf.configuredStoreNodes())

proc init*(T: typedesc[WakuStateInfo], node: WakuNode, conf: KernelConf): T =
  return WakuStateInfo(node: node, conf: conf)
