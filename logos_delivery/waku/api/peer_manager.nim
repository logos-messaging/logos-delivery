## Waku layer API — peer management operations.
{.push raises: [].}

import std/[sequtils, strutils]
import results, chronos
import libp2p/peerid

import logos_delivery/waku/waku
import logos_delivery/waku/[waku_core, node/waku_node, node/peer_manager]

# `PeerConnInfo` is defined in `api/types` (surfaced here via `import waku`).

proc connect*(
    self: Waku, peers: seq[string], timeoutMs: uint32
): Future[Result[bool, string]] {.async.} =
  try:
    if self.isEdgePaused():
      return err("node is paused")
    await self.node.connectToNodes(peers.mapIt(strip(it)), source = "static")
    return ok(true)
  except CatchableError as e:
    return err(e.msg)

proc disconnectPeerById*(
    self: Waku, peerId: string
): Future[Result[bool, string]] {.async.} =
  try:
    let pId = PeerId.init(peerId).valueOr:
      return err($error)
    await self.node.peerManager.disconnectNode(pId)
    return ok(true)
  except CatchableError as e:
    return err(e.msg)

proc disconnectAllPeers*(self: Waku): Future[Result[bool, string]] {.async.} =
  try:
    await self.node.peerManager.disconnectAllPeers()
    return ok(true)
  except CatchableError as e:
    return err(e.msg)

proc dialPeer*(
    self: Waku, peerAddr: string, protocol: string, timeoutMs: int
): Future[Result[bool, string]] {.async.} =
  ## Dials one peer over `protocol`. `peerAddr` is one fully qualified
  ## multiaddress, or several for the same peer separated by commas.
  try:
    if self.isEdgePaused():
      return err("node is paused")
    let remotePeerInfo = parsePeerAddrList(peerAddr).valueOr:
      return err($error)
    let conn = await self.node.peerManager.dialPeer(remotePeerInfo, protocol)
    if conn.isNone():
      return err("failed dialing peer")
    return ok(true)
  except CatchableError as e:
    return err(e.msg)

proc dialPeerById*(
    self: Waku, peerId: string, protocol: string, timeoutMs: int
): Future[Result[bool, string]] {.async.} =
  try:
    if self.isEdgePaused():
      return err("node is paused")
    let pId = PeerId.init(peerId).valueOr:
      return err($error)
    let conn = await self.node.peerManager.dialPeer(pId, protocol)
    if conn.isNone():
      return err("failed dialing peer")
    return ok(true)
  except CatchableError as e:
    return err(e.msg)

proc peerIdsFromPeerstore*(self: Waku): Future[Result[seq[string], string]] {.async.} =
  try:
    return ok(self.node.peerManager.switch.peerStore.peers().mapIt($it.peerId))
  except CatchableError as e:
    return err(e.msg)

proc connectedPeersInfo*(
    self: Waku
): Future[Result[seq[PeerConnInfo], string]] {.async.} =
  ## Structured info (protocols, addresses) for every connected peer.
  try:
    var infos: seq[PeerConnInfo]
    for peer in self.node.peerManager.switch.peerStore.peers():
      if peer.connectedness == Connected:
        infos.add(
          PeerConnInfo(
            peerId: $peer.peerId,
            protocols: peer.protocols,
            addresses: peer.addrs.mapIt($it),
          )
        )
    return ok(infos)
  except CatchableError as e:
    return err(e.msg)

proc hasConnectedPeer*(self: Waku): bool =
  ## True when the node has at least one connected peer.
  let (inPeers, outPeers) = self.node.peerManager.connectedPeers()
  return inPeers.len + outPeers.len > 0

proc connectedPeers*(self: Waku): Future[Result[seq[string], string]] {.async.} =
  try:
    let (inPeerIds, outPeerIds) = self.node.peerManager.connectedPeers()
    return ok(concat(inPeerIds, outPeerIds).mapIt($it))
  except CatchableError as e:
    return err(e.msg)

proc peerIdsByProtocol*(
    self: Waku, protocol: string
): Future[Result[seq[string], string]] {.async.} =
  try:
    return ok(
      self.node.peerManager.switch.peerStore
        .getPeersByProtocol(protocol)
        .filterIt(it.connectedness == Connected)
        .mapIt($it.peerId)
    )
  except CatchableError as e:
    return err(e.msg)
