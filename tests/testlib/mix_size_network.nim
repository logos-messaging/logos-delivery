{.used.}

import std/[net, sequtils]
import chronos, results, testutils/unittests, brokers/broker_context
import libp2p/[crypto/crypto, peerinfo, switch]
import libp2p_mix/curve25519
import
  logos_delivery/waku/[waku, waku_core, waku_node, waku_mix],
  logos_delivery/waku/node/peer_manager,
  logos_delivery/waku/waku_lightpush/common,
  logos_delivery/waku/api/publish,
  logos_delivery/waku/factory/waku_conf,
  logos_delivery/api/types,
  logos_delivery/messaging/rate_limit_manager/rate_limit_manager,
  logos_delivery/messaging/delivery_service/send_service/send_service,
  ./[wakucore, wakunode, testasync, wakunodeconf]
import logos_delivery/conf/adaptors/node_conf_adaptor

type MixSizeNetwork* = object
  nodes*: seq[WakuNode]
  infos*: seq[MixNodePubInfo]

proc exit*(net: MixSizeNetwork): WakuNode =
  net.nodes[0]

proc meshFormed(net: MixSizeNetwork): bool =
  for node in net.nodes:
    for other in net.nodes:
      if node != other and
          not node.hasMeshPeer(DefaultPubsubTopic, other.peerInfo.peerId):
        return false
  return true

proc startMixNodes*(): Future[MixSizeNetwork] {.async.} =
  ## Starts four connected mix nodes on ephemeral loopback ports.
  var net: MixSizeNetwork
  for i in 0 ..< 4:
    let node = newTestWakuNode(
      generateSecp256k1Key(), parseIpAddress("127.0.0.1"), Port(0), quicEnabled = false
    )
    (await node.mountRelay()).expect("mount relay")
    (await node.mountLightpush()).expect("mount lightpush")
    node.mountMetadata(uint32(DefaultClusterId), @[0'u16]).expect("mount metadata")
    let keys = generateKeyPair().expect("mix keys")
    (
      await node.mountMix(
        DefaultClusterId, keys.privateKey, @[], allowAllAddresses = true
      )
    ).expect("mount mix")
    await node.start()
    net.nodes.add(node)
    net.infos.add(
      MixNodePubInfo(
        multiAddr:
          "/ip4/127.0.0.1/tcp/" & $node.boundTcpPort() & "/p2p/" & $node.peerInfo.peerId,
        pubKey: keys.publicKey,
      )
    )
  for i, node in net.nodes:
    node.wakuMix.addBootNodes(
      (0 ..< net.nodes.len).toSeq().filterIt(it != i).mapIt(net.infos[it])
    )
    proc receive(topic: PubsubTopic, message: WakuMessage) {.async.} =
      discard

    node.subscribe((kind: PubsubSub, topic: DefaultPubsubTopic), receive).expect(
      "subscribe"
    )
  for i in 0 ..< net.nodes.len:
    for j in i + 1 ..< net.nodes.len:
      await net.nodes[i].switch.connect(
        net.nodes[j].peerInfo.peerId, net.nodes[j].peerInfo.addrs
      )
  checkUntilTimeout:
    net.meshFormed()
  return net

proc stop*(net: MixSizeNetwork, senders: seq[WakuNode]) {.async.} =
  for node in senders:
    await node.stop()
  for node in net.nodes:
    await node.stop()

proc senderConf(): WakuConf =
  ## The configuration of a sender on the cluster of the mix nodes.
  var nodeConf = defaultTestWakuNodeConf()
  nodeConf.clusterId = Opt.some(DefaultClusterId)
  return nodeConf.toWakuConf().valueOr:
    raiseAssert error

proc startMixSender*(net: MixSizeNetwork): Future[Waku] {.async.} =
  ## Starts a sender with `net` as its mix pool and the exit as its lightpush peer.
  ## It gets its own `BrokerContext`, the scope of its event listeners.
  ## So the events of the mix nodes do not reach its send service.
  var waku: Waku
  lockNewGlobalBrokerContext:
    waku = (await Waku.new(senderConf())).expect("Waku.new")
    let keys = generateKeyPair().expect("mix key pair")
    (
      await waku.node.mountMix(
        DefaultClusterId, keys.privateKey, net.infos, allowAllAddresses = true
      )
    ).isOkOr:
      raiseAssert "mountMix: " & $error
    (await waku.start()).expect("start")
  for node in net.nodes:
    await waku.node.switch.connect(node.peerInfo.peerId, node.peerInfo.addrs)
  waku.node.peerManager.addServicePeer(
    net.exit.peerInfo.toRemotePeerInfo(), WakuLightPushCodec
  )
  checkUntilTimeout:
    waku.mixReady()
    waku.selectMixLightpushPeer(DefaultPubsubTopic).isSome()
  return waku

proc newSendService*(waku: Waku, level: AnonymityLevel): SendService =
  ## A started send service with the processor chain of `level`.
  let manager =
    RateLimitManager.new(DefaultRateLimitConfig).expect("RateLimitManager.new")
  let chain = setupSendProcessorChain(waku, level).expect("chain")
  let service = SendService
    .new(false, waku, manager, chain, retryInterval = chronos.hours(1))
    .expect("SendService.new")
  service.startSendService()
  return service
