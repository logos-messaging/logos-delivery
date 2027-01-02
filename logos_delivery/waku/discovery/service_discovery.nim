{.push raises: [].}

## IPeerDiscovery implementation for libp2p service discovery, wrapping
## `WakuKademlia`. Phase 1: the wrapped entity keeps
## feeding the PeerManager itself; this wrapper adds the interface surface
## and bridges the node-level PeersDiscoveredEvent onto the instance event.

import std/[sequtils, strutils]
import chronos, chronicles, results
import libp2p/[peerid, multiaddress, peerinfo, extended_peer_record]
from libp2p/protocols/kademlia import updatePeers
from libp2p/protocols/service_discovery import lookupRandom
import brokers/broker_implement
import logos_delivery/waku/discovery/peer_discovery_interface
import
  logos_delivery/waku/discovery/waku_kademlia,
  logos_delivery/waku/discovery/peer_discovery_conversion,
  logos_delivery/waku/discovery/signed_service_record,
  logos_delivery/waku/waku_core,
  logos_delivery/waku/api/events/discovery_events

export peer_discovery_interface

logScope:
  topics = "waku discovery service"

const ServiceBackendId* = "service"

type ServicePeerDiscovery* = ref object of IPeerDiscovery
  inner*: WakuKademlia
  running: bool
  discoveredListener: Opt[PeersDiscoveredEventListener]
    ## Bridge from the node's PeersDiscoveredEvent; held from startDiscovery
    ## to stopDiscovery.

proc serviceIdOf(key: string): Result[string, string] =
  ## Any non-prefixed key and service:/topic:/cap: keys are literal service
  ## ids; the service: prefix is stripped.
  if key.len == 0:
    return err("service backend: empty criteria key")
  if key.startsWith(ServiceKeyPrefix):
    return ok(key[ServiceKeyPrefix.len ..^ 1])
  ok(key)

BrokerImplement ServicePeerDiscovery of IPeerDiscovery:
  proc new(
      T: typedesc[ServicePeerDiscovery], inner: WakuKademlia
  ): ServicePeerDiscovery =
    ServicePeerDiscovery(inner: inner)

  method backendInfo(
      self: ServicePeerDiscovery
  ): Future[Result[DiscoveryBackendInfo, string]] {.async.} =
    ok(
      DiscoveryBackendInfo(
        id: ServiceBackendId,
        running: self.running,
        keyKinds: @["service", "topic", "cap"],
        boundPorts: @[],
      )
    )

  method startDiscovery(
      self: ServicePeerDiscovery
  ): Future[Result[void, string]] {.async.} =
    if self.inner.isNil():
      return err("service backend: not mounted")
    if self.running:
      return ok()
    var started = false
    defer:
      if not started:
        await noCancel self.inner.stop()
    try:
      await self.inner.start()
    except CancelledError:
      return err("service backend: start cancelled")

    # Bridge the node-level event onto the instance-scoped interface event,
    # on the node's context only; dropped again in stopDiscovery.
    self.discoveredListener = Opt.some(
      ?PeersDiscoveredEvent.listen(
        self.inner.brokerCtx,
        proc(ev: PeersDiscoveredEvent): Future[void] {.async: (raises: []), gcsafe.} =
          let mine = ev.peers.filterIt(it.origin == PeerOrigin.Kademlia)
          if mine.len > 0:
            let converted = mine.mapIt(it.toDiscoveredPeer())
            PeersDiscovered.emit(
              self.brokerCtx, origin = ServiceBackendId, key = "", peers = converted
            )
        ,
      )
    )
    self.running = true
    started = true
    ok()

  method stopDiscovery(
      self: ServicePeerDiscovery
  ): Future[Result[void, string]] {.async.} =
    if not self.running:
      return ok()
    self.running = false
    if self.discoveredListener.isSome():
      let listener = self.discoveredListener.get()
      self.discoveredListener = Opt.none(PeersDiscoveredEventListener)
      await PeersDiscoveredEvent.dropListener(self.inner.brokerCtx, listener)
    await self.inner.stop()
    ok()

  method lookupServicePeers(
      self: ServicePeerDiscovery, key: string, limit: int
  ): Future[Result[seq[DiscoveredPeer], string]] {.async.} =
    if self.inner.isNil():
      return err("service backend: not mounted")
    if not self.running:
      return err("service backend: not running")
    let serviceId = ?serviceIdOf(key)
    let peers = ?await self.inner.lookupServicePeers(serviceId)
    var found = peers.mapIt(it.toDiscoveredPeer())
    if limit > 0 and found.len > limit:
      found.setLen(limit)
    ok(found)

  method startAdvertising(
      self: ServicePeerDiscovery,
      key: string,
      data: seq[byte],
      extraServices: seq[DiscoveredService],
  ): Future[Result[void, string]] {.async.} =
    if self.inner.isNil():
      return err("service backend: not mounted")
    if not self.running:
      return err("service backend: not running")
    ## Same as the external backend: this node signs the record it advertises
    ## and libp2p publishes it verbatim under this one service. The switch is
    ## ours here, so identity and key are read from it directly.
    let serviceId = ?serviceIdOf(key)
    let peerInfo = self.inner.protocol.switch.peerInfo
    let record = signedServiceRecord(
      peerInfo, peerInfo.privateKey, serviceId, data, extraServices
    ).valueOr:
      # The record that is advertised is outdated, so it stops even though the
      # new one cannot be signed.
      let signError = error
      let removed = catch:
        await self.inner.removeServiceToAdvertise(serviceId)
      removed.isOkOr:
        return err("service backend: stop advertising failed: " & error.msg)
      return err(signError)
    # A refused record leaves the advertised one in place, and the caller sees
    # the refusal.
    self.inner.addServiceToAdvertise(
      ServiceInfo(id: serviceId, data: Opt.some(data)), record
    ).isOkOr:
      return err("service backend: start advertising failed: " & error)
    ok()

  method stopAdvertising(
      self: ServicePeerDiscovery, key: string
  ): Future[Result[void, string]] {.async.} =
    if self.inner.isNil():
      return err("service backend: not mounted")
    let serviceId = ?serviceIdOf(key)
    let res = catch:
      await self.inner.removeServiceToAdvertise(serviceId)
    res.isOkOr:
      return err("service backend: stop advertising failed: " & error.msg)
    ok()

  method registerInterest(
      self: ServicePeerDiscovery, key: string
  ): Future[Result[void, string]] {.async.} =
    if self.inner.isNil():
      return err("service backend: not mounted")
    let serviceId = ?serviceIdOf(key)
    self.inner.addServiceToDiscover(serviceId)
    ok()

  method unregisterInterest(
      self: ServicePeerDiscovery, key: string
  ): Future[Result[void, string]] {.async.} =
    if self.inner.isNil():
      return err("service backend: not mounted")
    let serviceId = ?serviceIdOf(key)
    self.inner.removeServiceToDiscover(serviceId)
    ok()

  method addBootstrapEntries(
      self: ServicePeerDiscovery, entries: seq[string]
  ): Future[Result[void, string]] {.async.} =
    if self.inner.isNil():
      return err("service backend: not mounted")
    var parsed: seq[(PeerId, seq[MultiAddress])]
    for entry in entries:
      let (peerId, ma) = parseFullAddress(entry).valueOr:
        return
          err("service backend: invalid bootstrap entry '" & entry & "': " & $error)
      parsed.add((peerId, @[ma]))
    if parsed.len > 0:
      self.inner.protocol.updatePeers(parsed)
    ok()

  method lookupRandom(
      self: ServicePeerDiscovery
  ): Future[Result[seq[DiscoveredPeer], string]] {.async.} =
    if self.inner.isNil():
      return err("service backend: not mounted")
    if not self.running:
      return err("service backend: not running")
    let recordsRes = catch:
      await self.inner.protocol.lookupRandom()
    let records = recordsRes.valueOr:
      return err("service backend: random lookup failed: " & error.msg)

    let found = self.inner.processRecords(records, "random lookup")
    return ok(found.mapIt(it.toDiscoveredPeer()))
