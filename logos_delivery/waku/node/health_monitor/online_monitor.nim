import std/sequtils
import chronos, chronicles, libp2p/nameresolving/dnsresolver, libp2p/peerstore

import ../peer_manager/waku_peer_store, ../../common/system_resolver

logScope:
  topics = "waku online monitor"

type
  OnOnlineStateChange* = proc(online: bool) {.gcsafe, raises: [].}

  OnlineMonitor* = ref object
    onOnlineStateChange: OnOnlineStateChange
    dnsNameServers*: seq[IpAddress]
    onlineStateObservers: seq[OnOnlineStateChange]
    networkConnLoopHandle: Future[void] # node: WakuNode
    peerStore: PeerStore
    online: bool
    paused: bool

proc checkInternetConnectivity(
    nameServerIps: seq[IpAddress], timeout = 2.seconds
): Future[bool] {.async.} =
  const DNSCheckDomain = "one.one.one.one"
  ## The probe asks whether the network is reachable, so it must put a packet
  ## on the wire: the host resolver could answer from a cache or /etc/hosts.
  ## This is the one lookup that bypasses the host's resolver on purpose.
  let nameServers =
    if nameServerIps.len > 0:
      nameServerIps.mapIt(initTAddress(it, Port(53)))
    else:
      @DefaultFallbackServers
  let dnsResolver = DnsResolver.new(nameServers)

  # Resolve domain IP
  let resolved = await dnsResolver.resolveIp(DNSCheckDomain, 0.Port, Domain.AF_UNSPEC)
  if resolved.len > 0:
    return true
  else:
    return false

proc updateOnlineState(self: OnlineMonitor) {.async.} =
  if self.onlineStateObservers.len == 0:
    trace "No online state observers registered, cannot notify about online state change"
    return

  let peerConnected = not self.peerStore.isNil() and self.peerStore.hasConnectedPeers()

  let online =
    if peerConnected:
      true
    else:
      await checkInternetConnectivity(self.dnsNameServers)

  if online != self.online:
    if online:
      info "Node is online"
    else:
      warn "Node is offline"
  self.online = online

  for onlineStateObserver in self.onlineStateObservers:
    onlineStateObserver(self.online)

proc networkConnectivityLoop(self: OnlineMonitor): Future[void] {.async.} =
  ## Checks periodically whether the node is online or not
  ## and triggers any change that depends on the network connectivity state
  while true:
    await self.updateOnlineState()
    await sleepAsync(5.seconds)

proc startOnlineMonitor*(self: OnlineMonitor) =
  ## A no-op on a running monitor.
  if self.paused:
    self.paused = false
    let nowOnline = not self.peerStore.isNil() and self.peerStore.hasConnectedPeers()
    if nowOnline != self.online:
      self.online = nowOnline
      for observer in self.onlineStateObservers:
        observer(nowOnline)
  if not self.networkConnLoopHandle.isNil() and not self.networkConnLoopHandle.finished():
    return
  self.networkConnLoopHandle = self.networkConnectivityLoop()

proc setPausedWithoutProbes*(self: OnlineMonitor) =
  ## Marks the monitor paused without starting the periodic DNS probe loop.
  self.paused = true

proc pauseOnlineMonitor*(self: OnlineMonitor) {.async: (raises: []).} =
  ## Stops periodic DNS probes while reporting connected-peer online state.
  self.paused = true
  if not self.networkConnLoopHandle.isNil():
    await self.networkConnLoopHandle.cancelAndWait()
    self.networkConnLoopHandle = nil

proc stopOnlineMonitor*(self: OnlineMonitor) {.async: (raises: []).} =
  self.paused = false
  if not self.networkConnLoopHandle.isNil():
    await self.networkConnLoopHandle.cancelAndWait()
    self.networkConnLoopHandle = nil
  if self.online:
    self.online = false
    for observer in self.onlineStateObservers:
      observer(false)

proc setPeerStoreToOnlineMonitor*(self: OnlineMonitor, peerStore: PeerStore) =
  self.peerStore = peerStore

proc addOnlineStateObserver*(self: OnlineMonitor, observer: OnOnlineStateChange) =
  ## Adds an observer that will be called when the online state changes
  if observer notin self.onlineStateObservers:
    self.onlineStateObservers.add(observer)

proc amIOnline*(self: OnlineMonitor): bool =
  if self.paused:
    return not self.peerStore.isNil() and self.peerStore.hasConnectedPeers()
  return self.online

proc init*(T: type OnlineMonitor, dnsNameServers: seq[IpAddress]): OnlineMonitor =
  T(dnsNameServers: dnsNameServers, onlineStateObservers: @[])
