{.used.}

## A `KernelConfCLI` gives the same `WakuConf` on the old path, `toWakuConf`,
## and through `KernelConf`, for each preset, mode and set of flags.

import std/[net, strutils, tables, typetraits], results, testutils/unittests
import chronos/timer, libp2p/[multiaddress, peerid], libp2p/crypto/[crypto, secp]
import
  tools/confutils/cli_args,
  logos_delivery/waku/factory/waku_conf,
  logos_delivery/waku/waku_mix,
  logos_delivery/waku/discovery/waku_kademlia,
  logos_delivery/conf/adaptors/node_conf_adaptor

const TestMixNode =
  "/ip4/203.0.113.9/tcp/30303/p2p/16Uiu2HAmTUbnxLGT9JvV6mu9oPyDjqHK4Phs1VDJNUgESgNSkuby:c288a425a6209c74ec07e2e8b6816e9b6995d1cd59b1ab482317c3dfb3ba200f"
const TestKadNode =
  "/ip4/203.0.113.10/tcp/30304/p2p/16Uiu2HAmTUbnxLGT9JvV6mu9oPyDjqHK4Phs1VDJNUgESgNSkuby"
const TestEnr =
  "enr:-QESuEC1p_s3xJzAC_XlOuuNrhVUETmfhbm1wxRGis0f7DlqGSw2FM-p2Vn7gmfkTTnAe8Ys2cgGBN8ufJnvzKQFZqFMBgmlkgnY0iXNlY3AyNTZrMaEDS8-D878DrdbNwcuY-3p1qdDp5MOoCurhdsNPJTXZ3c5g3RjcIJ2X4N1ZHCCd2g"
const TestStaticNode =
  "/ip4/203.0.113.11/tcp/30303/p2p/16Uiu2HAmTUbnxLGT9JvV6mu9oPyDjqHK4Phs1VDJNUgESgNSkuby"

type FlagSet =
  tuple[name: string, apply: proc(n: var KernelConfCLI) {.gcsafe, raises: [].}]

let flagSets: seq[FlagSet] = @[
  (
    "defaults",
    proc(n: var KernelConfCLI) =
      discard,
  ),
  (
    "ports",
    proc(n: var KernelConfCLI) =
      n.tcpPort = Port(61000)
      n.portsShift = 2
      n.websocketSupport = true
      n.websocketPort = Port(8100)
      n.quicPort = Opt.some(Port(61001))
      n.discv5UdpPort = Port(9100),
  ),
  (
    "store",
    proc(n: var KernelConfCLI) =
      n.store = Opt.some(true)
      n.storeSync = true
      n.storeSyncInterval = 100
      n.storeMessageDbUrl = "sqlite://other.sqlite3"
      n.storeMessageRetentionPolicy = "time:3600;size:1GB"
      n.storeMaxNumDbConnections = 7
      n.configuredStoreNodesOnly = true,
  ),
  (
    "store sync without store",
    proc(n: var KernelConfCLI) =
      n.store = Opt.some(false)
      n.storeSync = true,
  ),
  (
    "rln credentials",
    proc(n: var KernelConfCLI) =
      n.rlnRelayCredPath = "/tmp/rln-keystore.json"
      n.rlnRelayCredPassword = "secret"
      n.rlnRelayCredIndex = Opt.some(3'u)
      n.rlnRelayUserMessageLimit = Opt.some(20'u64),
  ),
  (
    "rln off",
    proc(n: var KernelConfCLI) =
      n.rlnRelay = Opt.some(false),
  ),
  (
    "mix",
    proc(n: var KernelConfCLI) =
      n.mix = Opt.some(true)
      n.mixkey = Opt.some(repeat("11", 32))
      n.mixnodes = @[parseMixNode(TestMixNode).expect("a valid mix node")]
      n.mixAllowAllAddresses = true
      n.mixRlnRegistryId = "logos:local:mix"
      n.mixRlnMetadataTopic = "/mix/1/metadata/proto",
  ),
  (
    "mix key rotation",
    proc(n: var KernelConfCLI) =
      n.mixKeyRotation = Opt.some(true),
  ),
  (
    "kademlia",
    proc(n: var KernelConfCLI) =
      n.enableKadDiscovery = Opt.some(true)
      n.kadBootstrapNodes = @[TestKadNode]
      n.kadRandomLookupIntervalSec = 30,
  ),
  (
    "kademlia bootstrap only",
    proc(n: var KernelConfCLI) =
      n.kadBootstrapNodes = @[TestKadNode],
  ),
  (
    "plugin kademlia",
    proc(n: var KernelConfCLI) =
      n.pluginKadDiscovery = Opt.some(true)
      n.kadBootstrapNodes = @[TestKadNode],
  ),
  (
    "rendezvous",
    proc(n: var KernelConfCLI) =
      n.rendezvous = Opt.some(true),
  ),
  (
    "no discv5",
    proc(n: var KernelConfCLI) =
      n.discv5Discovery = Opt.some(false),
  ),
  (
    "rate limits",
    proc(n: var KernelConfCLI) =
      n.rateLimits = @["lightpush:2/1s", "store:5/1m"],
  ),
  (
    "nat and addresses",
    proc(n: var KernelConfCLI) =
      n.nat = "extip:198.51.100.7"
      n.extMultiAddrs = @["/ip4/198.51.100.7/tcp/60000"]
      n.dns4DomainName = "node.example.org"
      n.circuitRelayClient = true,
  ),
  (
    "sharding",
    proc(n: var KernelConfCLI) =
      n.numShardsInNetwork = 4
      n.shards = @[1'u16, 2]
      n.contentTopics = @["/app/1/chat/proto"],
  ),
  (
    "autosharding shards",
    proc(n: var KernelConfCLI) =
      n.autoshardingShards = @[32'u16, 64]
      n.extraListenShards = @[7'u16],
  ),
  (
    "entry and static nodes",
    proc(n: var KernelConfCLI) =
      n.staticNodes = @[TestStaticNode]
      n.entryNodes = @[TestKadNode]
      n.storenode = TestStaticNode
      n.filternode = TestStaticNode
      n.lightpushnode = TestStaticNode
      n.peerExchangeNode = TestStaticNode,
  ),
  (
    "app settings",
    proc(n: var KernelConfCLI) =
      n.rest = true
      n.restPort = 8700
      n.metricsServer = true
      n.agentString = "test-agent"
      n.maxMessageSize = "100KiB"
      n.maxConnections = 200
      n.peerPersistence = true
      n.logOutput = "stderr",
  ),
  (
    "node settings",
    proc(n: var KernelConfCLI) =
      n.natDiscoveryTimeoutMs = 2500
      n.extMultiAddrs = @["/ip4/198.51.100.8/tcp/60000"]
      n.extMultiAddrsOnly = true
      n.peerStoreCapacity = Opt.some(300)
      n.relayPeerExchange = true
      n.discv5BootstrapNodes = @[TestEnr]
      n.discv5TableIpLimit = 20
      n.discv5BucketIpLimit = 3
      n.discv5BitsPerHop = 2
      n.restAdmin = true
      n.restAllowOrigin = @["https://example.org"]
      n.restRelayCacheCapacity = 70
      n.metricsLogging = false,
  ),
  (
    "service settings",
    proc(n: var KernelConfCLI) =
      n.store = Opt.some(true)
      n.storeResume = true
      n.storeMessageDbMigration = false
      n.filter = Opt.some(true)
      n.filterMaxPeersToServe = 20
      n.filterMaxCriteria = 30,
  ),
  (
    "rln static membership",
    proc(n: var KernelConfCLI) =
      n.rlnRelayDynamic = Opt.some(false),
  ),
]

proc sameKademlia(a, b: Opt[KademliaDiscoveryConf]): bool =
  if a.isSome() != b.isSome():
    return false
  if a.isNone():
    return true
  let (x, y) = (a.get(), b.get())
  return
    x.clusterId == y.clusterId and $x.bootstrapNodes == $y.bootstrapNodes and
    x.randomLookupInterval == y.randomLookupInterval and
    x.serviceLookupInterval == y.serviceLookupInterval and x.clientMode == y.clientMode and
    x.xprPublishing == y.xprPublishing

proc sameMix(a, b: Opt[MixConf]): bool =
  if a.isSome() != b.isSome():
    return false
  return a.isNone() or a.get()[] == b.get()[]

proc diff(a, b: WakuConf): seq[string] =
  var diffs: seq[string]
  for name, x, y in fieldPairs(a[], b[]):
    when name == "kademliaDiscoveryConf":
      if not sameKademlia(x, y):
        diffs.add(name)
    elif name == "mixConf":
      if not sameMix(x, y):
        diffs.add(name)
    elif x is distinct:
      if distinctBase(x) != distinctBase(y):
        diffs.add(name)
    elif compiles(x == y):
      if x != y:
        diffs.add(name & ": " & $x & " != " & $y)
    else:
      if $x != $y:
        diffs.add(name & ": " & $x & " != " & $y)
  return diffs

proc baseConf(preset: string, mode: LogosDeliveryMode, key: PrivateKey): KernelConfCLI =
  ## The kernel config the library builds for `mode` and `preset`.
  var n = defaultKernelConf(ModeProtocolFlags()).valueOr:
    raiseAssert error
  n.preset = preset
  applyMode(n, mode)
  applyModeFlags(n, DefaultKernelModeFlags)
  n.nodeKey = Opt.some(key)
  return n

suite "Config equivalence: KernelConfCLI to WakuConf, old and new path":
  let key = PrivateKey(
    scheme: Secp256k1, skkey: SkPrivateKey.init(repeat("11", 32)).expect("a valid key")
  )

  for preset in ["", "twn", "logos.dev", "logos.test", "status.prod"]:
    for mode in [LogosDeliveryMode.Edge, LogosDeliveryMode.Core]:
      for flags in flagSets:
        test preset & " " & $mode & " " & flags.name:
          var n = baseConf(preset, mode, key)
          flags.apply(n)
          let oldConf = n.toWakuConf()
          let newConf = n.toWakuConfViaKernelConf()
          check oldConf.isOk() == newConf.isOk()
          if oldConf.isOk() and newConf.isOk():
            let diffs = diff(oldConf.get(), newConf.get())
            if diffs.len > 0:
              echo diffs.join("\n")
            check diffs.len == 0
          elif oldConf.isOk() != newConf.isOk():
            echo "old: ", (if oldConf.isErr(): oldConf.error else: "ok")
            echo "new: ", (if newConf.isErr(): newConf.error else: "ok")
