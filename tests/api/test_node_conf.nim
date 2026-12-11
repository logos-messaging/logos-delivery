{.used.}

import std/[sequtils, strutils]
import chronos, results, testutils/unittests
import
  logos_delivery/api/conf/logos_delivery_conf_json,
  logos_delivery/api/conf/logos_delivery_conf,
  tools/confutils/cli_args,
  logos_delivery/waku/factory/waku_conf,
  logos_delivery/waku/factory/conf_builder/kademlia_discovery_conf_builder,
  logos_delivery/waku/factory/networks_config

suite "WakuNodeConf - preset integration":
  test "TWN preset applies TheWakuNetworkConf":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "twn"

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    require wakuConf.validate().isOk()
    check:
      wakuConf.clusterId == 1

  test "LogosDev preset applies LogosDevConf":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logosdev"

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    require wakuConf.validate().isOk()
    check:
      wakuConf.clusterId == 3

  test "LogosDev preset keeps discv5 off under the default protocol flags":
    ## Given the order of the node CLI: flags, then the default protocol flags
    var conf = defaultKernelConf(ModeProtocolFlags()).valueOr:
      raiseAssert error
    conf.preset = "logosdev"
    applyModeFlags(conf, DefaultKernelModeFlags)

    ## When
    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error

    ## Then
    check:
      conf.discv5Discovery.isNone()
      wakuConf.discv5Conf.isNone()

  test "LogosDev preset routes multiaddr entry nodes into kad bootstrap":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logosdev"

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    require wakuConf.externalDiscoveryConf.isSome()
    let preset = NetworkPresetConf.LogosDevConf()
    check:
      wakuConf.externalDiscoveryConf.get().bootstrapNodes.len ==
        preset.kadBootstrapNodes.len + preset.entryNodes.len

  test "LogosDev preset gives the in-process kad discovery the node's cluster":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logosdev"
    conf.pluginKadDiscovery = Opt.some(false)

    let wakuConf = conf.toWakuConf().valueOr:
      checkpoint error
      fail()
      return
    check:
      wakuConf.clusterId == 3
      wakuConf.kademliaDiscoveryConf.isSome() and
        wakuConf.kademliaDiscoveryConf.get().clusterId == 3

  test "LogosTest preset applies LogosTestConf":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logostest"

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    require wakuConf.validate().isOk()
    check:
      wakuConf.clusterId == 2
    check wakuConf.staticNodes == NetworkPresetConf.LogosTestConf().entryNodes

  test "Cluster id 2 alone sets the cluster only, without a preset":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.clusterId = Opt.some(2'u16)

    ## When
    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error

    ## Then
    check:
      wakuConf.clusterId == 2
      wakuConf.staticNodes.len == 0

  test "Cluster id 2 with the logos.test preset applies LogosTestConf":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.clusterId = Opt.some(2'u16)
    conf.preset = "logos.test"

    ## When
    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error

    ## Then
    check:
      wakuConf.validate().isOk()
      wakuConf.clusterId == 2
      wakuConf.staticNodes == NetworkPresetConf.LogosTestConf().entryNodes

  test "StatusProd preset applies StatusProdConf":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "status.prod"

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    require wakuConf.validate().isOk()
    check:
      wakuConf.clusterId == 16
      wakuConf.shardingConf.kind == AutoSharding
      toSeq(wakuConf.shardingConf.shards) == @[32'u16]
      wakuConf.subscribeShards == @[32'u16]
      wakuConf.extraListenShards == @[64'u16]
      wakuConf.presetStoreNodes == NetworkPresetConf.StatusProdConf().storeNodes
      wakuConf.rlnEvmConf.isNone()

  test "StatusStaging preset applies StatusStagingConf":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "status.staging"

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    require wakuConf.validate().isOk()
    check:
      wakuConf.clusterId == 16
      toSeq(wakuConf.shardingConf.shards) == @[32'u16]
      wakuConf.subscribeShards == @[32'u16]
      wakuConf.extraListenShards == @[64'u16]
      wakuConf.presetStoreNodes == NetworkPresetConf.StatusStagingConf().storeNodes
      wakuConf.rlnEvmConf.isNone()

  test "configured-store-nodes-only keeps the preset's store nodes":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "status.prod"
    conf.configuredStoreNodesOnly = true

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    check:
      wakuConf.validate().isOk()
      wakuConf.configuredStoreNodesOnly
      wakuConf.presetStoreNodes == NetworkPresetConf.StatusProdConf().storeNodes

  test "num-shards-in-network replaces a preset's shards":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "status.prod"
    conf.numShardsInNetwork = 2

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    check toSeq(wakuConfRes.get().shardingConf.shards) == @[0'u16, 1]

  test "StatusProd preset with autosharding shards lands on those shards":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "status.prod"
    conf.autoshardingShards = @[32'u16]

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    require wakuConf.validate().isOk()
    check:
      toSeq(wakuConf.shardingConf.shards) == @[32'u16]
      wakuConf.subscribeShards == @[32'u16]

  test "Extra listen shards reach the node configuration":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "status.prod"
    conf.autoshardingShards = @[32'u16]
    conf.extraListenShards = @[64'u16]

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    require wakuConf.validate().isOk()
    check:
      wakuConf.subscribeShards == @[32'u16]
      wakuConf.extraListenShards == @[64'u16]

  test "Autosharding shards set the shard count over the preset's":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "status.prod"
    conf.autoshardingShards = @[32'u16, 64]

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    require wakuConfRes.isOk()
    let wakuConf = wakuConfRes.get()
    require wakuConf.validate().isOk()
    check:
      wakuConf.shardingConf.numShards == 2
      wakuConf.subscribeShards == @[32'u16, 64]

  test "Autosharding shards must not repeat a shard":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "status.prod"
    conf.autoshardingShards = @[32'u16, 32]

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    check wakuConfRes.isErr()

  test "Autosharding shards must match num-shards-in-network":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "status.prod"
    conf.numShardsInNetwork = 1
    conf.autoshardingShards = @[32'u16, 64]

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    check wakuConfRes.isErr()

  test "Invalid preset returns error":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "nonexistent"

    ## When
    let wakuConfRes = conf.toWakuConf()

    ## Then
    check wakuConfRes.isErr()

suite "WakuNodeConf - external discovery":
  test "off by default":
    ## Given
    let conf = defaultKernelConf().valueOr:
      raiseAssert error

    ## When
    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error

    ## Then
    ## Nothing can imply intent: the plugin arrives at runtime and carries no
    ## config, so only the explicit flag builds the backend.
    check wakuConf.externalDiscoveryConf.isNone()

  test "enabling it builds the conf with the given intervals":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.pluginKadDiscovery = Opt.some(true)
    conf.kadServiceLookupIntervalSec = 15
    conf.kadRandomLookupIntervalSec = 25

    ## When
    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error

    ## Then
    require wakuConf.externalDiscoveryConf.isSome()
    let extConf = wakuConf.externalDiscoveryConf.get()
    check:
      extConf.serviceLookupInterval == chronos.seconds(15)
      extConf.randomLookupInterval == chronos.seconds(25)

  test "enabling it without intervals falls back to the defaults":
    ## Given
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.pluginKadDiscovery = Opt.some(true)

    ## When
    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error

    ## Then
    require wakuConf.externalDiscoveryConf.isSome()
    let extConf = wakuConf.externalDiscoveryConf.get()
    check:
      extConf.serviceLookupInterval == DefaultServiceLookupInterval
      extConf.randomLookupInterval == DefaultRandomLookupInterval
      ## The default is off: a zero interval is what the backends read as
      ## "do not start the random lookup loop".
      extConf.randomLookupInterval == ZeroDuration

suite "WakuNodeConf - service discovery exclusivity":
  test "internal and external together are refused":
    ## The same libp2p protocol from two hosts, each with its own switch and
    ## peer store: the node would join the DHT twice under two identities.
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.enableKadDiscovery = Opt.some(true)
    conf.pluginKadDiscovery = Opt.some(true)

    let res = conf.toWakuConf()
    check:
      res.isErr()
      "mutually exclusive" in res.error

  test "a preset enabling kademlia yields to an explicit plugin request":
    ## The operator names the plugin; the preset's in-process default steps
    ## aside, and the preset's entry nodes become the plugin's DHT peers.
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logosdev"
    conf.pluginKadDiscovery = Opt.some(true)

    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error
    check:
      wakuConf.kademliaDiscoveryConf.isNone()
      wakuConf.externalDiscoveryConf.isSome()
      ## The preset's kad bootstrap peers (the fleet's libp2p_module hosts) come
      ## first: the host hands libp2p only the first bootstrap peer.
      wakuConf.externalDiscoveryConf.get().bootstrapNodes ==
        NetworkPresetConf.LogosDevConf().kadBootstrapNodes &
        NetworkPresetConf.LogosDevConf().entryNodes

  test "--kad-bootstrap-node feeds the plugin instead of enabling in-process kademlia":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.pluginKadDiscovery = Opt.some(true)
    conf.kadBootstrapNodes = @[
      "/ip4/127.0.0.1/tcp/44001/p2p/16Uiu2HAmTUbnxLGT9JvV6mu9oPyDjqHK4Phs1VDJNUgESgNSkuby"
    ]

    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error
    check:
      wakuConf.kademliaDiscoveryConf.isNone()
      wakuConf.externalDiscoveryConf.get().bootstrapNodes == conf.kadBootstrapNodes

  test "a malformed plugin bootstrap node is refused":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.pluginKadDiscovery = Opt.some(true)
    conf.kadBootstrapNodes = @["/ip4/127.0.0.1/tcp/44001"]
    check conf.toWakuConf().isErr()

  test "LogosDev preset hosts kademlia on the plugin by default":
    ## The fleet's kademlia runs on libp2p_module; a node that names no host
    ## joins it the same way, bootstrapped from the fleet's hosts first.
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logosdev"

    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error
    check:
      wakuConf.kademliaDiscoveryConf.isNone()
      wakuConf.externalDiscoveryConf.isSome()
      wakuConf.externalDiscoveryConf.get().bootstrapNodes ==
        NetworkPresetConf.LogosDevConf().kadBootstrapNodes &
        NetworkPresetConf.LogosDevConf().entryNodes

  test "declining the plugin under LogosDev falls back to in-process kademlia":
    ## A host without a plugin (no libp2p_module, Windows) opts out.
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logosdev"
    conf.pluginKadDiscovery = Opt.some(false)

    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error
    check:
      wakuConf.kademliaDiscoveryConf.isSome()
      wakuConf.externalDiscoveryConf.isNone()

  test "an explicit kademlia flag overrides the LogosDev plugin default":
    var inProcess = defaultKernelConf().valueOr:
      raiseAssert error
    inProcess.preset = "logosdev"
    inProcess.enableKadDiscovery = Opt.some(true)
    let a = inProcess.toWakuConf().valueOr:
      raiseAssert error

    var neither = defaultKernelConf().valueOr:
      raiseAssert error
    neither.preset = "logosdev"
    neither.enableKadDiscovery = Opt.some(false)
    let b = neither.toWakuConf().valueOr:
      raiseAssert error

    check:
      a.kademliaDiscoveryConf.isSome() and a.externalDiscoveryConf.isNone()
      b.kademliaDiscoveryConf.isNone() and b.externalDiscoveryConf.isNone()

  test "LogosTest preset hosts kademlia on the plugin by default":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logostest"

    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error
    check:
      wakuConf.kademliaDiscoveryConf.isNone()
      wakuConf.externalDiscoveryConf.isSome()
      wakuConf.externalDiscoveryConf.get().bootstrapNodes ==
        NetworkPresetConf.LogosTestConf().kadBootstrapNodes &
        NetworkPresetConf.LogosTestConf().entryNodes

  test "declining the plugin under LogosTest falls back to in-process kademlia":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logostest"
    conf.pluginKadDiscovery = Opt.some(false)

    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error
    check:
      wakuConf.kademliaDiscoveryConf.isSome()
      wakuConf.externalDiscoveryConf.isNone()

  test "turning kademlia off lets external run under a preset":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.preset = "logosdev"
    conf.pluginKadDiscovery = Opt.some(true)
    conf.enableKadDiscovery = Opt.some(false)

    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error
    check:
      wakuConf.kademliaDiscoveryConf.isNone()
      wakuConf.externalDiscoveryConf.isSome()

  test "either alone, and neither, are all fine":
    ## Both off is a valid node: discv5 or static peers may be doing the work.
    var internalOnly = defaultKernelConf().valueOr:
      raiseAssert error
    internalOnly.enableKadDiscovery = Opt.some(true)
    let a = internalOnly.toWakuConf().valueOr:
      raiseAssert error

    var externalOnly = defaultKernelConf().valueOr:
      raiseAssert error
    externalOnly.pluginKadDiscovery = Opt.some(true)
    let b = externalOnly.toWakuConf().valueOr:
      raiseAssert error

    let c = defaultKernelConf().valueOr(raiseAssert "defaults").toWakuConf().valueOr:
        raiseAssert error

    check:
      a.kademliaDiscoveryConf.isSome() and a.externalDiscoveryConf.isNone()
      b.kademliaDiscoveryConf.isNone() and b.externalDiscoveryConf.isSome()
      c.kademliaDiscoveryConf.isNone() and c.externalDiscoveryConf.isNone()

  test "discv5 stays independent of both":
    ## Discv5 is a different protocol over a different peer set; the exclusion
    ## rule must not touch it.
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.discv5Discovery = Opt.some(true)
    conf.pluginKadDiscovery = Opt.some(true)

    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error
    check:
      wakuConf.discv5Conf.isSome()
      wakuConf.externalDiscoveryConf.isSome()

suite "MessagingClientConf - discovery overrides":
  ## The structured entry layers (messaging / channels) build their kernel conf
  ## from mode + MessagingClientConf + preset, so a discovery setting is only
  ## reachable there if it has a field here.

  proc kernelOf(js: string): WakuConf =
    let parsed = parseLogosDeliveryConf(js).valueOr:
      raiseAssert error
    WakuNodeConf(parsed.kernelConf).toWakuConf().valueOr:
      raiseAssert error

  test "channels layer can enable plugin-hosted kademlia":
    let c = kernelOf(
      """{"entryLayer":"channels","messagingOverrides":{"pluginKadDiscovery":true}}"""
    )
    check:
      c.externalDiscoveryConf.isSome()
      c.kademliaDiscoveryConf.isNone()

  test "choosing the plugin switches the in-process backend off under a preset":
    ## The preset enables in-process kademlia. Without the switch in `merge`
    ## this would trip the mutual-exclusion check instead of building.
    let c = kernelOf(
      """{"entryLayer":"channels","preset":"logosdev",
         "messagingOverrides":{"pluginKadDiscovery":true}}"""
    )
    check:
      c.externalDiscoveryConf.isSome()
      c.kademliaDiscoveryConf.isNone()

  test "the LogosDev preset hosts kademlia on the plugin from the messaging layer":
    let c = kernelOf("""{"entryLayer":"messaging","preset":"logos.dev"}""")
    check:
      c.externalDiscoveryConf.isSome()
      c.kademliaDiscoveryConf.isNone()

  test "declining the plugin from the messaging layer keeps in-process kademlia":
    let c = kernelOf(
      """{"entryLayer":"messaging","preset":"logos.dev",
         "messagingOverrides":{"pluginKadDiscovery":false}}"""
    )
    check:
      c.externalDiscoveryConf.isNone()
      c.kademliaDiscoveryConf.isSome()

  test "channels layer can enable the in-process backend":
    let c = kernelOf(
      """{"entryLayer":"channels","messagingOverrides":{"enableKadDiscovery":true}}"""
    )
    check:
      c.kademliaDiscoveryConf.isSome()
      c.externalDiscoveryConf.isNone()

  test "channels layer can turn discv5 off":
    ## Discv5 is on by default and was previously unreachable from this layer.
    let on = kernelOf("""{"entryLayer":"channels"}""")
    let off = kernelOf(
      """{"entryLayer":"channels","messagingOverrides":{"discv5Discovery":false}}"""
    )
    check:
      on.discv5Conf.isSome()
      off.discv5Conf.isNone()

  test "a preset that disables discv5 keeps it off in each config shape":
    for js in [
      """{"entryLayer":"messaging","mode":"Core","preset":"logos.dev"}""",
      """{"entryLayer":"messaging","mode":"Edge","preset":"logos.dev"}""",
      """{"entryLayer":"kernel","kernelConf":{"preset":"logos.dev"}}""",
      """{"mode":"Core","preset":"logos.dev","relay":true}""",
    ]:
      checkpoint js
      check kernelOf(js).discv5Conf.isNone()

  test "an explicit discv5Discovery=true overrides a preset that disables it":
    for js in [
      """{"entryLayer":"messaging","preset":"logos.dev",
          "messagingOverrides":{"discv5Discovery":true}}""",
      """{"entryLayer":"kernel",
          "kernelConf":{"preset":"logos.dev","discv5Discovery":true}}""",
      """{"mode":"Core","preset":"logos.dev","discv5Discovery":true}""",
    ]:
      checkpoint js
      check kernelOf(js).discv5Conf.isSome()

  test "a preset that enables discv5 keeps it on":
    check kernelOf("""{"entryLayer":"messaging","preset":"twn"}""").discv5Conf.isSome()

  test "one pair of interval knobs serves whichever kademlia host runs":
    let overrides =
      """"kadServiceLookupIntervalSec":11,"kadRandomLookupIntervalSec":22"""
    let plugin = kernelOf(
      """{"entryLayer":"channels","messagingOverrides":{"pluginKadDiscovery":true,""" &
        overrides & "}}"
    )
    let inProcess = kernelOf(
      """{"entryLayer":"channels","messagingOverrides":{"enableKadDiscovery":true,""" &
        overrides & "}}"
    )
    check:
      plugin.externalDiscoveryConf.get().serviceLookupInterval == chronos.seconds(11)
      plugin.externalDiscoveryConf.get().randomLookupInterval == chronos.seconds(22)
      inProcess.kademliaDiscoveryConf.get().serviceLookupInterval == chronos.seconds(11)
      inProcess.kademliaDiscoveryConf.get().randomLookupInterval == chronos.seconds(22)

  test "kebab-case switch names work alongside field names":
    let c = kernelOf(
      """{"entryLayer":"channels","messagingOverrides":{"plugin-kad-discovery":true,
         "kad-service-lookup-interval":33}}"""
    )
    check:
      c.externalDiscoveryConf.isSome()
      c.externalDiscoveryConf.get().serviceLookupInterval == chronos.seconds(33)

  test "messaging layer reaches them too, with bootstrap nodes":
    let c = kernelOf(
      """{"entryLayer":"messaging","preset":"logosdev",
         "messagingOverrides":{"enableKadDiscovery":true,
         "kadBootstrapNodes":["/ip4/1.2.3.4/tcp/60000/p2p/16Uiu2HAm7r91vZXfGsVMLva87nLhEk3Cpnv7VhXqp7mA4MKhC3bu"]}}"""
    )
    require c.kademliaDiscoveryConf.isSome()
    check c.kademliaDiscoveryConf.get().bootstrapNodes.len > 0

suite "WakuNodeConf - edge nodes and kademlia client mode":
  test "a node that serves nothing runs kademlia in client mode":
    ## An edge node consumes discovery rather than providing it, so it should
    ## not hold routing state for others.
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.enableKadDiscovery = Opt.some(true)
    conf.relay = Opt.some(false)
    conf.filter = Opt.some(false)
    conf.lightpush = Opt.some(false)
    conf.store = Opt.some(false)

    let c = conf.toWakuConf().valueOr:
      raiseAssert error
    require c.kademliaDiscoveryConf.isSome()
    check:
      not c.wakuFlags.isServiceNode()
      c.kademliaDiscoveryConf.get().clientMode

  test "a serving node stays a full kademlia participant":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.enableKadDiscovery = Opt.some(true)
    conf.relay = Opt.some(true)

    let c = conf.toWakuConf().valueOr:
      raiseAssert error
    require c.kademliaDiscoveryConf.isSome()
    check:
      c.wakuFlags.isServiceNode()
      not c.kademliaDiscoveryConf.get().clientMode

suite "QUIC port defaults":
  proc quicPortOf(conf: WakuNodeConf): Port =
    let wakuConf = conf.toWakuConf().valueOr:
      raiseAssert error
    return wakuConf.quicConf.get().port

  test "an unset quic port follows the tcp port":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    check conf.quicPortOf() == conf.tcpPort
    conf.tcpPort = Port(30304)
    check conf.quicPortOf() == Port(30304)

  test "an explicit quic port wins over the tcp port":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.tcpPort = Port(30304)
    conf.quicPort = Opt.some(Port(40404))
    check conf.quicPortOf() == Port(40404)

  test "ports-shift moves a defaulted quic port with the tcp port":
    var conf = defaultKernelConf().valueOr:
      raiseAssert error
    conf.tcpPort = Port(30304)
    conf.portsShift = 2
    check conf.quicPortOf() == Port(30306)

  test "a json tcpPort of 0 auto-assigns quic too, and quicPort parses":
    let auto = parseLogosDeliveryConf("""{"tcpPort": 0}""").valueOr:
      raiseAssert error
    check WakuNodeConf(auto.kernelConf).quicPortOf() == Port(0)

    let explicit = parseLogosDeliveryConf("""{"tcpPort": 0, "quicPort": 40404}""").valueOr:
      raiseAssert error
    check WakuNodeConf(explicit.kernelConf).quicPortOf() == Port(40404)
