{.used.}

import std/json
import chronos, results, testutils/unittests, libp2p_mix/curve25519
import libp2p/crypto/curve25519
import libp2p/protocols/connectivity/autonat/types as autonat_types
import mix_rln_spam_protection/module_api
import libp2p_mix/[cover_traffic, mix_protocol]
import
  logos_delivery/waku/[
    waku_core,
    net/bound_ports,
    node/waku_node,
    node/waku_node/mix_rln,
    node/waku_node/relay,
    discovery/self_advert_brokers,
  ],
  ../testlib/[wakucore, wakunode]

const
  MixRegistry = "logos:local:mix"
  MixIdentifierHex = "6d69782d726c6e2d7370616d2d70726f74656374696f6e2f7631000000000000"

type FakeRlnModule = ref object
  state: string ## What `get_membership_state` answers; empty fails the call.
  rateLimit: int = 100
  calls: seq[tuple[methodName: string, args: JsonNode]]

proc call(module: FakeRlnModule): RlnModuleCall =
  return proc(
      methodName: string, args: JsonNode
  ): Future[Result[JsonNode, string]] {.async: (raises: [CancelledError]).} =
    module.calls.add((methodName, args))
    if methodName == "get_registry_parameters":
      # The Mix profile the plugin checks at its start.
      return ok(%*{"epoch_size_sec": 10, "max_epoch_gap": 3})
    if methodName != "get_membership_state":
      return err("unexpected call: " & methodName)
    if module.state.len == 0:
      return err("backend is down")
    return ok(%*{"state": module.state, "rate_limit": module.rateLimit})

proc mixRln(module: FakeRlnModule): ModuleRlnProtection =
  ModuleRlnProtection
    .new(
      ModuleRlnConfig(
        registryId: MixRegistry,
        rlnIdentifierHex: MixIdentifierHex,
        epochSeconds: 10,
        maxEpochGap: 3,
        metadataTopic: "/test/1/mix-rln-metadata/proto",
      ),
      module.call(),
    )
    .expect("a valid Mix RLN config")

proc ready(rateLimit: uint64): MixMembership =
  MixMembership(state: MixMembershipState.Ready, rateLimit: rateLimit)

suite "Waku Mix RLN - membership":
  asyncTest "the membership is read on the Mix scope":
    let module = FakeRlnModule(state: "active", rateLimit: 20)
    let plugin = module.mixRln()

    await plugin.refreshMembership()

    check:
      plugin.membership() == ready(20)
      module.calls.len == 1
      module.calls[0].methodName == "get_membership_state"
      module.calls[0].args == %*[MixRegistry, MixIdentifierHex]

  asyncTest "a membership that is not active yet is not ready":
    let plugin = FakeRlnModule(state: "pending").mixRln()
    await plugin.refreshMembership()
    check plugin.membership().state == MixMembershipState.Awaiting

  asyncTest "a backend that does not answer keeps the last membership":
    let module = FakeRlnModule(state: "active")
    let plugin = module.mixRln()
    await plugin.refreshMembership()
    module.state = ""
    await plugin.refreshMembership()
    check plugin.membership().state == MixMembershipState.Ready

  asyncTest "a state this node does not know keeps the last membership":
    let module = FakeRlnModule(state: "slashed")
    let plugin = module.mixRln()
    await plugin.refreshMembership()
    module.state = "some-new-state"
    await plugin.refreshMembership()
    check plugin.membership().state == MixMembershipState.Unusable

proc nodeWith(module: FakeRlnModule, changes: ref int): WakuNode =
  let node = WakuNode(ports: BoundPorts.init(), wakuMixRln: module.mixRln())
  ## `changes` counts the reports that this node's record changed. A report
  ## reaches a listener on a later turn of the event loop, so a test waits.
  let listening = AdvertChangedEvent.listenIt(node.advertCtx):
    inc changes[]
  discard listening.expect("listens")
  return node

suite "Waku Mix RLN - membership changes":
  asyncTest "a membership that becomes usable is reported once":
    let
      module = FakeRlnModule(state: "pending")
      changes = new int
      node = module.nodeWith(changes)
    check (await node.startMixRln()).isOk()
    defer:
      await node.stopMixRln()
    await sleepAsync(chronos.milliseconds(10))
    check:
      not node.mixAdvertReady()
      changes[] == 0

    module.state = "active"
    await node.wakuMixRln.refreshMembership()
    await node.wakuMixRln.refreshMembership()
    await sleepAsync(chronos.milliseconds(10))
    check:
      node.mixAdvertReady()
      changes[] == 1

  asyncTest "a membership that stops being usable is reported":
    let
      module = FakeRlnModule(state: "active")
      changes = new int
      node = module.nodeWith(changes)
    check (await node.startMixRln()).isOk()
    defer:
      await node.stopMixRln()

    module.state = "expired"
    await node.wakuMixRln.refreshMembership()
    await sleepAsync(chronos.milliseconds(10))

    check:
      not node.mixAdvertReady()
      changes[] == 2

  asyncTest "a new rate limit changes no readiness and is not reported":
    let
      module = FakeRlnModule(state: "active", rateLimit: 20)
      changes = new int
      node = module.nodeWith(changes)
    check (await node.startMixRln()).isOk()
    defer:
      await node.stopMixRln()

    module.rateLimit = 50
    await node.wakuMixRln.refreshMembership()
    await sleepAsync(chronos.milliseconds(10))
    check:
      node.wakuMixRln.membership().rateLimit == 50
      changes[] == 1

  asyncTest "an unanswered check keeps the last known answer":
    let
      module = FakeRlnModule(state: "active")
      changes = new int
      node = module.nodeWith(changes)
    check (await node.startMixRln()).isOk()
    defer:
      await node.stopMixRln()

    module.state = ""
    await node.wakuMixRln.refreshMembership()
    await sleepAsync(chronos.milliseconds(10))

    check:
      node.mixAdvertReady()
      changes[] == 1

  asyncTest "an unknown state keeps the last known answer until a known one":
    let
      module = FakeRlnModule(state: "active")
      changes = new int
      node = module.nodeWith(changes)
    check (await node.startMixRln()).isOk()
    defer:
      await node.stopMixRln()

    module.state = "revoked"
    await node.wakuMixRln.refreshMembership()
    await node.wakuMixRln.refreshMembership()
    await sleepAsync(chronos.milliseconds(10))
    check:
      node.mixAdvertReady()
      changes[] == 1

    module.state = "expired"
    await node.wakuMixRln.refreshMembership()
    await sleepAsync(chronos.milliseconds(10))
    check:
      not node.mixAdvertReady()
      changes[] == 2

  asyncTest "an unanswered check after an unknown state keeps the last known answer":
    let
      module = FakeRlnModule(state: "revoked")
      changes = new int
      node = module.nodeWith(changes)
    check (await node.startMixRln()).isOk()
    defer:
      await node.stopMixRln()

    module.state = ""
    await node.wakuMixRln.refreshMembership()
    await sleepAsync(chronos.milliseconds(10))

    check:
      not node.mixAdvertReady()
      changes[] == 0

  asyncTest "stopping Mix RLN does not trigger a record re-advertisement":
    let
      module = FakeRlnModule(state: "active", rateLimit: 20)
      changes = new int
      node = module.nodeWith(changes)
    check (await node.startMixRln()).isOk()
    await sleepAsync(chronos.milliseconds(10))
    let beforeStop = changes[]
    check beforeStop == 1

    await node.stopMixRln()
    await sleepAsync(chronos.milliseconds(10))
    check changes[] == beforeStop

    # Restarting still reports Ready again.
    check (await node.startMixRln()).isOk()
    await sleepAsync(chronos.milliseconds(10))
    check changes[] == beforeStop + 1
    await node.stopMixRln()

suite "Waku Mix RLN - readiness to advertise":
  test "a node without Mix RLN is ready":
    check WakuNode(ports: BoundPorts.init()).mixAdvertReady()

  test "a node with Mix RLN is ready only with a usable membership":
    let node = WakuNode(
      ports: BoundPorts.init(), wakuMixRln: FakeRlnModule(state: "active").mixRln()
    )
    check not node.mixAdvertReady()

    node.wakuMixRln.setMembership(ready(100))
    check node.mixAdvertReady()

  asyncTest "the Rendezvous record carries the mix key only when the node is ready":
    check WakuNode(ports: BoundPorts.init()).rendezvousMixKey().len == 0

    let node = newTestWakuNode(generateSecp256k1Key())
    let mixKeys = generateKeyPair().expect("mix key pair")
    (await node.mountRelay()).isOkOr:
      raiseAssert "Failed to mount relay: " & $error
    (
      await node.mountMix(
        DefaultClusterId, mixKeys.privateKey, @[], allowAllAddresses = true
      )
    ).isOkOr:
      raiseAssert "Failed to mount mix: " & $error
    node.wakuMixRln = FakeRlnModule(state: "active").mixRln()
    check:
      node.advertisedMixKey().isNone()
      node.rendezvousMixKey().len == 0

    node.wakuMixRln.setMembership(ready(100))
    check:
      node.advertisedMixKey() == Opt.some(mixKeys.publicKey)
      node.rendezvousMixKey() == mixKeys.publicKey.to0xHex()

    node.wakuMixRln = nil
    check node.rendezvousMixKey() == mixKeys.publicKey.to0xHex()

suite "Waku Mix RLN - a node without Relay":
  asyncTest "starts without Relay RLN and without coordination":
    let
      module = FakeRlnModule(state: "active")
      changes = new int
      node = module.nodeWith(changes)
    check:
      node.wakuRelay.isNil()
      node.rlnPlugin.isNone()

    # The node has no subscription manager: a subscription to the metadata
    # topic would fail the start.
    let started = await node.startMixRln()

    check:
      started.isOk()
      node.mixAdvertReady()
      node.wakuMixRlnListener.isNone()
    await node.stopMixRln()

  asyncTest "still reads its Mix membership":
    let
      module = FakeRlnModule(state: "pending")
      changes = new int
      node = module.nodeWith(changes)

    check (await node.startMixRln()).isOk()

    check:
      not node.mixAdvertReady()
      module.calls[^1].methodName == "get_membership_state"
      module.calls[^1].args == %*[MixRegistry, MixIdentifierHex]
    await node.stopMixRln()

suite "Waku Mix RLN - cover traffic follows the membership":
  proc coverNode(module: FakeRlnModule): Future[WakuNode] {.async.} =
    let node = newTestWakuNode(generateSecp256k1Key())
    node.wakuMixRln = module.mixRln()
    let mixKeys = generateKeyPair().expect("mix key pair")
    (
      await node.mountMix(
        DefaultClusterId,
        mixKeys.privateKey,
        @[],
        spamProtection = Opt.some(SpamProtection(node.wakuMixRln)),
        allowAllAddresses = true,
        cover = Opt.some(CoverConf()),
      )
    ).isOkOr:
      raiseAssert "Failed to mount mix: " & $error
    return node

  proc coverSlots(node: WakuNode): int =
    node.wakuMix.coverTraffic.get().slotPool.totalSlots

  asyncTest "no cover until the membership is usable, then R from its rate limit":
    let module = FakeRlnModule(state: "pending", rateLimit: 20)
    let node = await module.coverNode()
    let nowUnix = 1_700_000_000'i64
    node.wakuMixRln.setNowUnix(
      proc(): int64 {.gcsafe, raises: [].} =
        nowUnix
    )
    check node.wakuMix.coverTraffic.isNone()

    check (await node.startMixRln()).isOk()
    defer:
      await node.stopMixRln()
    check node.wakuMix.coverTraffic.isNone()

    module.state = "active"
    await node.wakuMixRln.refreshMembership()
    # The plugin announced an epoch at its start: cover waits for the next one.
    check:
      node.wakuMix.coverTraffic.isNone()
      node.wakuMix.coverTrafficPending()

    node.wakuMixRln.notifyEpochChange(uint64(nowUnix div 10) + 1)
    check:
      node.wakuMix.coverTraffic.isSome()
      not node.wakuMix.coverTrafficPending()
      node.coverSlots() == 20
      ConstantRateCoverTraffic(node.wakuMix.coverTraffic.get()).enablePrecomputation

  asyncTest "a membership usable at start runs cover from the first epoch":
    let module = FakeRlnModule(state: "active", rateLimit: 20)
    let node = await module.coverNode()

    check (await node.startMixRln()).isOk()
    defer:
      await node.stopMixRln()
    check node.coverSlots() == 20

  asyncTest "a membership that ends stops cover":
    let module = FakeRlnModule(state: "active", rateLimit: 20)
    let node = await module.coverNode()
    check (await node.startMixRln()).isOk()
    defer:
      await node.stopMixRln()

    module.state = "slashed"
    await node.wakuMixRln.refreshMembership()
    check:
      node.wakuMix.coverTraffic.isNone()
      not node.mixAdvertReady()

proc newMixNode(
    relay: bool, allowAllAddresses: bool
): Future[(WakuNode, Curve25519Key)] {.async.} =
  ## A node that mounts mix, with or without relay, and its mix public key.
  let node = newTestWakuNode(generateSecp256k1Key())
  if relay:
    (await node.mountRelay()).isOkOr:
      raiseAssert "Failed to mount relay: " & $error
  let mixKeys = generateKeyPair().expect("mix key pair")
  (
    await node.mountMix(
      DefaultClusterId, mixKeys.privateKey, @[], allowAllAddresses = allowAllAddresses
    )
  ).isOkOr:
    raiseAssert "Failed to mount mix: " & $error
  return (node, mixKeys.publicKey)

suite "Waku Mix - a hop for others":
  asyncTest "a node without relay advertises no mix key, and can still prove":
    let (node, _) = await newMixNode(relay = false, allowAllAddresses = true)

    check:
      node.mixAdvertReady()
      not node.mixHopReady()
      node.advertisedMixKey().isNone()
      node.rendezvousMixKey().len == 0

  asyncTest "a relay node with no AutoNAT verdict advertises its mix key":
    ## A busy node may never get a verdict, and no verdict is no proof of NAT.
    let (node, mixKey) = await newMixNode(relay = true, allowAllAddresses = false)
    check:
      node.mixReachability == NetworkReachability.Unknown
      node.mixHopReady()
      node.advertisedMixKey() == Opt.some(mixKey)
      node.rendezvousMixKey() == mixKey.to0xHex()

  asyncTest "a relay node that AutoNAT reports reachable advertises its mix key":
    let (node, mixKey) = await newMixNode(relay = true, allowAllAddresses = false)
    node.setMixReachability(NetworkReachability.Reachable)
    check:
      node.mixHopReady()
      node.advertisedMixKey() == Opt.some(mixKey)
      node.rendezvousMixKey() == mixKey.to0xHex()

  asyncTest "a relay node that AutoNAT reports not reachable advertises no mix key":
    let (node, mixKey) = await newMixNode(relay = true, allowAllAddresses = false)
    node.setMixReachability(NetworkReachability.NotReachable)
    check:
      not node.mixHopReady()
      node.advertisedMixKey().isNone()
      node.rendezvousMixKey().len == 0
      node.mixAdvertReady()

    node.setMixReachability(NetworkReachability.Reachable)
    check node.advertisedMixKey() == Opt.some(mixKey)

  asyncTest "with allowAllAddresses a relay node does not wait for AutoNAT":
    let (node, mixKey) = await newMixNode(relay = true, allowAllAddresses = true)

    check:
      node.mixReachability == NetworkReachability.Unknown
      node.mixHopReady()
      node.advertisedMixKey() == Opt.some(mixKey)

  asyncTest "only a change of whether the node is a hop reports a record change":
    let
      (node, _) = await newMixNode(relay = true, allowAllAddresses = false)
      changes = new int
    let listening = AdvertChangedEvent.listenIt(node.advertCtx):
      inc changes[]
    discard listening.expect("listens")

    ## Unknown and Reachable both make the node a hop.
    node.setMixReachability(NetworkReachability.Reachable)
    node.setMixReachability(NetworkReachability.Reachable)
    await sleepAsync(chronos.milliseconds(10))
    check changes[] == 0

    node.setMixReachability(NetworkReachability.NotReachable)
    await sleepAsync(chronos.milliseconds(10))
    check changes[] == 1

    node.setMixReachability(NetworkReachability.Reachable)
    await sleepAsync(chronos.milliseconds(10))
    check changes[] == 2
