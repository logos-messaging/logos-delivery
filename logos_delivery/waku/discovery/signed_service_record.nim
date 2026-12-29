{.push raises: [].}

## This node's signed extended peer record for one service.
##
## The two kademlia hosts publish this record as it is, signed with this node's key.
## A record that nim-libp2p builds has all the addresses of its switch.
## This record has only the addresses that the node selects.
## The plugin host also runs on the switch of libp2p_module.
## A record that is built there has the peer ID of that switch.
##
## Registrars file a record only under the service key it was REGISTERed with,
## and lookups read one shelf: the record is found under `serviceId` alone.
## `extraServices` are listed in the same record for whoever reads it
## there, as the mix key of a delivery node is. They cost no registration of
## their own, and a second registration is what a registrar makes a node wait
## for.

import std/[sequtils, tables, times]
import results
import
  libp2p/[
    multiaddress, peerid, peerinfo, crypto/crypto, extended_peer_record, signed_envelope
  ]
import logos_delivery/waku/discovery/peer_discovery_interface

const MaxTrackedPeers = 1024

var lastSeqByPeer {.threadvar.}: Table[PeerId, uint64]

proc nextServiceRecordSeqNo(peerId: PeerId): uint64 =
  ## Keeps sequence numbers strictly increasing across same-second re-signs.
  if lastSeqByPeer.len >= MaxTrackedPeers and peerId notin lastSeqByPeer:
    lastSeqByPeer.clear()
  let nowSec = getTime().toUnix().uint64
  let prev = lastSeqByPeer.getOrDefault(peerId, 0'u64)
  let seqNo = max(nowSec, prev + 1'u64)
  lastSeqByPeer[peerId] = seqNo
  return seqNo

proc signedServiceRecord*(
    peerInfo: PeerInfo,
    key: crypto.PrivateKey,
    addresses: seq[MultiAddress],
    serviceId: string,
    data: seq[byte],
    extraServices: seq[DiscoveredService] = @[],
): Result[seq[byte], string] =
  if peerInfo.isNil():
    return err("signed record: node has no peer info")
  # `peerInfo` has no addresses until the node starts.
  if peerInfo.addrs.len == 0 or addresses.len == 0:
    return err("signed record: node has no addresses to advertise")

  let record = ExtendedPeerRecord.init(
    peerInfo.peerId,
    addresses,
    seqNo = nextServiceRecordSeqNo(peerInfo.peerId),
    services =
      @[ServiceInfo(id: serviceId, data: Opt.some(data))] &
      extraServices.mapIt(ServiceInfo(id: it.id, data: Opt.some(it.data))),
  )
  let signed = SignedExtendedPeerRecord.init(key, record).valueOr:
    return err("signed record: cannot sign: " & $error)
  ok(signed.encode())
