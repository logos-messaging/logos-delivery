{.used.}

## The builders and the `KernelConf` mapping must give the node the same
## derived values for the same flags, before the front-ends switch over.

import
  std/[net, strutils],
  results,
  chronos,
  confutils,
  testutils/unittests,
  libp2p/crypto/crypto
import
  logos_delivery/api/conf/modes,
  logos_delivery/waku/factory/[preset_registry, waku_conf],
  logos_delivery/conf/kernel_conf,
  logos_delivery/waku/persistency/persistency,
  tools/confutils/kernel_conf_from_cli,
  tools/confutils/cli_args

const
  NodeKey = "--nodekey=f157b19b13e9ee818acfc9d3d7eec6b81f70c0a978dec19def261172acbe26e6"
  MixKey = "--mixkey=f157b19b13e9ee818acfc9d3d7eec6b81f70c0a978dec19def261172acbe26e6"
  Presets = ["", "twn", "logos.dev", "logos.test", "status.prod", "status.staging"]
  FlagSets = [
    newSeq[string](),
    @["--store=true", "--store-sync=true"],
    @["--relay=false", "--lightpush=true", "--filter=true"],
    @["--mix=true", "--mix-allow-all-addresses=true", MixKey],
    @["--peer-exchange=false", "--rendezvous=false", "--discv5-discovery=false"],
    @["--websocket-support=true", "--rest=true", "--metrics-server=true"],
    @["--shard=0", "--max-msg-size=512KiB", "--ext-multiaddr=/ip4/1.2.3.4/tcp/60000"],
    @["--rln-relay=false"],
    @["--rln-relay-chain-id=1"],
    @["--rln-relay-epoch-sec=601"],
    @["--rln-relay-eth-contract-address=0x0000000000000000000000000000000000000001"],
    @["--rln-relay-user-message-limit=7", "--rln-disable-validation=true"],
    @["--plugin-kad-discovery=true", "--enable-kad-discovery=true"],
    @[
      "--kad-bootstrap-node=/ip4/1.2.3.4/tcp/60000/p2p/16Uiu2HAmQE7FXQc6iZHdBzYfw3qCSDa9dLc1wsBJKoP4aZvztq2d"
    ],
    @[
      "--entry-node=/ip4/1.2.3.4/tcp/60000/p2p/16Uiu2HAmQE7FXQc6iZHdBzYfw3qCSDa9dLc1wsBJKoP4aZvztq2d"
    ],
    @["--num-shards-in-network=4", "--cluster-id=5"],
    @["--autosharding-shards=3", "--autosharding-shards=7"],
    @["--max-msg-size=512KiB", "--ext-multiaddr=/ip4/1.2.3.4/tcp/60000"],
    @[
      "--rln-relay=true", "--rln-relay-chain-id=59141",
      "--rln-relay-eth-contract-address=0x0000000000000000000000000000000000000001",
    ],
    @["--mix=true", "--mix-key-rotation=false", MixKey],
  ]

proc mixParts(mix: Opt[waku_conf.MixConf]): string =
  ## `MixConf` is a ref object, which `$` of a tuple prints as "...".
  if mix.isNone():
    return "none"
  let m = mix.get()
  return
    $(m.mixKey, m.mixnodes, m.allowAllAddresses, m.keyRotation, m.mixRlnConfig.isSome())

proc testNodeConf(
    preset: string, mode: LogosDeliveryMode, flags: seq[string]
): NodeCliConf =
  var cmdLine = @[NodeKey, "--nat=none", "--tcp-port=0", "--discv5-udp-port=0"]
  if preset != "":
    cmdLine.add("--preset=" & preset)
  var n = NodeCliConf.load(version = "", cmdLine = cmdLine & flags)
  n.applyMode(mode)
  n.listenAddress = parseIpAddress("0.0.0.0")
  n.localStoragePath = InMemoryStoragePath
  return n

proc viaBuilders(n: NodeCliConf): Result[string, string] =
  let w = n.toWakuConf().valueOr:
    return err("could not build the config: " & error)
  w.validate().isOkOr:
    return err("invalid built config: " & error)
  return ok(
    $(
      w.nodeKey.getRawBytes().get(),
      w.subscribeShards,
      uint8(w.wakuFlags),
      w.staticNodes,
      w.endpointConf,
      w.quicConf,
      w.rateLimit,
      w.discv5Conf,
      w.dnsDiscoveryConf,
      w.kademliaDiscoveryConf,
      w.externalDiscoveryConf,
      w.storeServiceConf,
      w.rlnEvmConf,
      w.rlnRelay,
      mixParts(w.mixConf),
      w.lightPush,
      w.rendezvous,
      w.clusterId,
      w.shardingConf,
      w.maxMessageSizeBytes,
      w.extraListenShards,
      w.protectedShards,
      w.relay,
      w.filterService,
      w.peerExchangeService,
      w.circuitRelayClient,
      w.rlnDisableValidation,
      w.restServerConf,
      w.metricsServerConf,
      w.webSocketConf,
      w.dnsAddrsNameServers,
      w.configuredStoreNodes(),
      w.presetMix,
      w.configuredStoreNodesOnly,
      w.remoteStoreNode.get(""),
      w.remoteFilterNode.get(""),
      w.remoteLightPushNode.get(""),
      w.remotePeerExchangeNode.get(""),
      w.maxConnections,
      w.colocationLimit,
      w.peerPersistence,
      w.relayShardedPeerManagement,
      w.relayServiceRatio,
      w.localStoragePath,
      w.logLevel,
      w.logFormat,
      w.logOutput,
    )
  )

proc viaMapping(n: NodeCliConf): Result[string, string] =
  var k = KernelConf.init(n).valueOr:
    return err("could not map the config: " & error)
  k.nodeConf.ensureNodeKey(crypto.newRng()).isOkOr:
    return err("could not set the node key: " & error)
  k.validate().isOkOr:
    return err("invalid mapped config: " & error)
  return ok(
    $(
      k.nodeConf.nodeKey.get().getRawBytes().get(),
      k.subscribeShards().get(),
      uint8(k.wakuFlags()),
      k.staticNodes().get(),
      k.nodeConf.transport.endpointConf().get(),
      k.nodeConf.transport.quicConf(),
      k.nodeConf.rateLimit().get(),
      k.discv5Conf().get(),
      k.dnsDiscoveryConf().get(),
      k.kademliaConf().get(),
      k.externalDiscoveryConf().get(),
      k.storeServiceConf().get(),
      k.rlnEvmConf().get(),
      k.rlnEnabled(),
      mixParts(k.mixConf().get()),
      k.protocolsConf.lightpushService(),
      k.rendezvousEnabled(),
      k.networkConf.clusterId,
      k.networkConf.sharding,
      k.networkConf.maxMessageSizeBytes,
      k.networkConf.extraListenShards,
      k.networkConf.protectedShards,
      k.protocolsConf.relay,
      k.protocolsConf.filter.enabled,
      k.nodeConf.discovery.peerExchange,
      k.nodeConf.transport.circuitRelayClient,
      not k.networkConf.rln.validation,
      k.nodeConf.rest,
      k.nodeConf.metrics,
      k.nodeConf.transport.websocket,
      k.nodeConf.transport.dnsNameServers,
      k.configuredStoreNodes(),
      k.networkConf.mix.enabled,
      k.protocolsConf.store.configuredStoreNodesOnly,
      k.protocolsConf.store.storeNode,
      k.protocolsConf.filter.filterNode,
      k.protocolsConf.lightpush.lightpushNode,
      k.nodeConf.discovery.peerExchangeNode,
      k.nodeConf.peerManager.maxConnections,
      k.nodeConf.peerManager.colocationLimit,
      k.nodeConf.peerManager.peerPersistence,
      k.nodeConf.peerManager.relayShardedPeerManagement,
      k.nodeConf.peerManager.relayServiceRatio,
      k.nodeConf.storagePath,
      k.nodeConf.log.level,
      k.nodeConf.log.format,
      k.nodeConf.log.output,
    )
  )

suite "Config equivalence: builders and KernelConf mapping":
  for preset in Presets:
    for mode in [LogosDeliveryMode.Edge, LogosDeliveryMode.Core]:
      for flags in FlagSets:
        test "preset '" & preset & "', " & $mode & ", " & flags.join(" "):
          let
            n = testNodeConf(preset, mode, flags)
            old = n.viaBuilders()
            new = n.viaMapping()

          check old.isOk() == new.isOk()
          if old.isOk() and new.isOk():
            check $old.get() == $new.get()

  test "the node's DNS discovery URL wins over the preset's, unlike the builders":
    const Url =
      "enrtree://AOGYWMBYOUIMOENHXCHILPKY3ZRFEULMFI4DOM442QSZ73TT2A7VI@custom.example.org"
    let n = testNodeConf("twn", LogosDeliveryMode.Core, @["--dns-discovery-url=" & Url])
    check:
      n.toWakuConf().get().dnsDiscoveryConf.get().enrTreeUrl != Url
      KernelConf.init(n).get().dnsDiscoveryConf().get().get().enrTreeUrl == Url

  test "a plugin-RLN preset with RLN off accepts a leftover contract flag":
    require registerPreset(
      "test.rln-plugin-off",
      """{"clusterId":9,"maxMessageSize":"150KiB","shardingConf":[0],"rlnRelay":true,"rlnEpochSizeSec":600,"rlnRelayUserMessageLimit":100}""",
    )
      .isOk()
    let n = testNodeConf(
      "test.rln-plugin-off",
      LogosDeliveryMode.Core,
      @[
        "--rln-relay=false",
        "--rln-relay-eth-contract-address=0x0000000000000000000000000000000000000001",
      ],
    )
    check:
      n.viaBuilders().isOk()
      n.viaMapping().isOk()
