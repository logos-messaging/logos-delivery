## Waku Relay module. Thin layer on top of GossipSub.
##
## See https://github.com/vacp2p/specs/blob/master/specs/waku/v2/waku-relay.md
## for spec.
{.push raises: [].}

import
  std/[os, strformat, strutils, sets],
  stew/byteutils,
  results,
  sequtils,
  chronos,
  chronicles,
  metrics,
  libp2p/multihash,
  libp2p/protocols/protocol,
  libp2p/protocols/pubsub/[floodsub, gossipsub, timedcache],
  libp2p/protocols/pubsub/rpc/[messages, protobuf],
  libp2p/stream/connection,
  libp2p/switch,
  libp2p/utils/opt,
  brokers/broker_context

import
  logos_delivery/waku/waku_core,
  logos_delivery/waku/node/health_monitor/topic_health,
  logos_delivery/waku/requests/health_requests,
  logos_delivery/waku/api/events/health_events,
  ./message_id,
  ./content_topic_proofs_metrics,
  logos_delivery/waku/api/events/peer_events

from logos_delivery/waku/waku_core/codecs import WakuRelayCodec
export WakuRelayCodec

type ShardMetrics = object
  count: float64
  sizeSum: float64
  avgSize: float64
  maxSize: float64

logScope:
  topics = "waku relay"

declareCounter logos_delivery_relay_network_bytes,
  "total traffic per topic, distinct gross/net and direction",
  labels = ["topic", "type", "direction"]

declarePublicCounter logos_delivery_relay_invalid_messages,
  "messages that the WakuMessage decoder refuses, per stage", labels = ["stage"]

declarePublicCounter logos_delivery_relay_too_large_messages,
  "messages encoded above the max message size, per stage", labels = ["stage"]

# Counted before the validators, so it includes the messages that they reject.
# The proof is not verified: `has_proof` only tells that the proof field has bytes.
declarePublicCounter logos_delivery_rln_relay_messages,
  "messages received from relay peers, per shard id and presence of an RLN proof",
  labels = ["shard", "has_proof"]

# Counts content topics once per hour, not messages. A content topic that is
# active all day counts 24 times.
declarePublicCounter logos_delivery_rln_content_topics,
  "content topics received per hour, per shard id and whether their messages carry an RLN proof (the proof is not verified)",
  labels = ["shard", "migrated"]

declarePublicGauge(
  logos_delivery_relay_total_msg_bytes_per_shard,
  "total length of messages seen per shard",
  labels = ["shard"],
)

declarePublicGauge(
  logos_delivery_relay_max_msg_bytes_per_shard,
  "Maximum length of messages seen per shard",
  labels = ["shard"],
)

declarePublicGauge(
  logos_delivery_relay_avg_msg_bytes_per_shard,
  "Average length of messages seen per shard",
  labels = ["shard"],
)

# see: https://github.com/libp2p/specs/blob/master/pubsub/gossipsub/gossipsub-v1.1.md#overview-of-new-parameters
const TopicParameters = TopicParams(
  topicWeight: 1,

  # p1: favours peers already in the mesh
  timeInMeshWeight: 0.01,
  timeInMeshQuantum: 1.seconds,
  timeInMeshCap: 10.0,

  # p2: rewards fast peers
  firstMessageDeliveriesWeight: 1.0,
  firstMessageDeliveriesDecay: 0.5,
  firstMessageDeliveriesCap: 10.0,

  # p3: penalizes lazy peers. safe low value
  meshMessageDeliveriesWeight: 0.0,
  meshMessageDeliveriesDecay: 0.0,
  meshMessageDeliveriesCap: 0,
  meshMessageDeliveriesThreshold: 0,
  meshMessageDeliveriesWindow: 0.milliseconds,
  meshMessageDeliveriesActivation: 0.seconds,

  # p3b: tracks history of prunes
  meshFailurePenaltyWeight: 0.0,
  meshFailurePenaltyDecay: 0.0,

  # p4: penalizes invalid messages. highly penalize
  # peers sending wrong messages
  invalidMessageDeliveriesWeight: -100.0,
  invalidMessageDeliveriesDecay: 0.5,
)

# see: https://rfc.vac.dev/spec/29/#gossipsub-v10-parameters
const GossipsubParameters = GossipSubParams.init(
  pruneBackoff = chronos.minutes(1),
  unsubscribeBackoff = chronos.seconds(5),
  floodPublish = true,
  gossipFactor = 0.25,
  d = 6,
  dLow = 4,
  dHigh = 8,
  dScore = 6,
  dOut = 3,
  dLazy = 6,
  heartbeatInterval = chronos.seconds(1),
  historyLength = 6,
  historyGossip = 3,
  fanoutTTL = chronos.minutes(1),
  seenTTL = chronos.minutes(2),

  # no gossip is sent to peers below this score
  gossipThreshold = -100,

  # no self-published msgs are sent to peers below this score
  publishThreshold = -1000,

  # used to trigger disconnections + ignore peer if below this score
  graylistThreshold = -10000,

  # grafts better peers if the mesh median score drops below this. unset.
  opportunisticGraftThreshold = 0,

  # how often peer scoring is updated
  decayInterval = chronos.seconds(12),

  # below this we consider the parameter to be zero
  decayToZero = 0.01,

  # remember peer score during x after it disconnects
  retainScore = chronos.minutes(10),

  # p5: application specific, unset
  appSpecificWeight = 0.0,

  # p6: penalizes peers sharing more than threshold ips.
  # The threshold is overridden by the node's colocation limit, see `gossipsubParams`.
  ipColocationFactorWeight = -50.0,
  ipColocationFactorThreshold = 5.0,

  # p7: penalizes bad behaviour (weight and decay)
  behaviourPenaltyWeight = -10.0,
  behaviourPenaltyDecay = 0.986,

  # triggers disconnections of bad peers aka score <graylistThreshold
  disconnectBadPeers = true,
)

const GraftRefusalWindow* = chronos.seconds(2)
  ## Gossipsub adds a peer to the mesh when it sends the GRAFT. A peer with a full
  ## mesh answers with a PRUNE, and a peer that accepts does not answer. So a peer
  ## that this node grafts counts as a mesh peer once this time passes.

const MaxGraftRefusalWindow* = chronos.seconds(10)
  ## The longest wait for a peer that refused late before. A PRUNE after it is
  ## taken as the peer leaving the mesh, not as a refusal.

const DefaultIpColocationLimit = int(GossipsubParameters.ipColocationFactorThreshold)

const ContentTopicsExportInterval = chronos.hours(1)
  ## The unit of `logos_delivery_rln_content_topics`: content topics per hour.

func gossipsubParams(ipColocationLimit: int): GossipSubParams =
  ## Aligns gossipsub's P6 penalty with the peer manager's colocation limit.
  ## Otherwise a limit above the P6 threshold has gossipsub graylist and
  ## disconnect peers the peer manager accepts. A limit of 0 disables both.
  var params = GossipsubParameters
  if ipColocationLimit <= 0:
    params.ipColocationFactorWeight = 0.0
  else:
    params.ipColocationFactorThreshold = float64(ipColocationLimit)
  return params

type
  WakuRelayResult*[T] = Result[T, string]
  WakuRelayHandler* = proc(pubsubTopic: PubsubTopic, message: WakuMessage): Future[void] {.
    gcsafe, raises: [Defect]
  .}
  WakuValidatorHandler* = proc(
    pubsubTopic: PubsubTopic, message: WakuMessage
  ): Future[ValidationResult] {.gcsafe, raises: [Defect].}
  WakuRelay* = ref object of GossipSub
    brokerCtx: BrokerContext
    peerEventListener: WakuPeerEventListener
    # seq of tuples: the first entry in the tuple contains the validators are called for every topic
    # the second entry contains the error messages to be returned when the validator fails
    wakuValidators: seq[tuple[handler: WakuValidatorHandler, errorMessage: string]]
    # a map of validators to error messages to return when validation fails
    topicValidator: Table[PubsubTopic, ValidatorHandler]
      # map topic with its assigned validator within pubsub
    topicHandlers: Table[PubsubTopic, TopicHandler]
      # map topic with the TopicHandler proc in charge of attending topic's incoming message events
    topicsHealth*: Table[string, TopicHealth]
    onTopicHealthChange*: TopicHealthChangeHandler
    topicHealthLoopHandle*: Future[void]
    contentTopicsExportLoopHandle*: Future[void]
    topicHealthUpdateEvent: AsyncEvent
    topicHealthDirty: HashSet[string]
      # list of topics that need their health updated in the update event
    topicHealthCheckAll: bool
      # true if all topics need to have their health status refreshed in the update event
    msgMetricsPerShard*: Table[string, ShardMetrics]
    metricTopics*: TopicLabels ## the topics that may be metric labels
    contentTopicMigration*: ContentTopicMigration
      ## the content topics received since the last export, with whether their
      ## messages had an RLN proof
    ownMessageHandler*: WakuRelayHandler
      ## Called once per message id by `publish` with a message this node
      ## publishes, to serve it (store, filter push, sync). The `subscribe`
      ## handlers are not called: the message did not come from the network.
    selfHandled: TimedCache[MessageId]
      ## Ids `publish` already handed to `ownMessageHandler` or, for a message
      ## published for a peer, to the `subscribe` handlers.
    graftsSent: Table[PubsubTopic, Table[PeerId, Moment]]
      ## When this node last sent each peer a GRAFT that the peer can still refuse.
    slowestRefusal: Table[PeerId, Duration]
      ## The longest time each peer took to refuse a GRAFT of this node.
    maxEncodedMessageSize*: int
      ## The max size of an encoded `WakuMessage`, from `--max-msg-size`.
      ## Gossipsub's `maxMessageSize` is the read cap of one RPC message, this
      ## limit plus `DefaultSafetyBufferProtocolOverhead`.

# predefinition for more detailed results from publishing new message
type PublishOutcome* {.pure.} = enum
  NoTopicSpecified
  DuplicateMessage
  NoPeersToPublish
  CannotGenerateMessageId
  InvalidMessage ## The `WakuMessage` decoder refuses the message.
  MessageTooLarge ## The encoded `WakuMessage` is above `maxEncodedMessageSize`.

proc initProtocolHandler(w: WakuRelay) =
  proc handler(conn: Connection, proto: string) {.async: (raises: [CancelledError]).} =
    ## main protocol handler that gets triggered on every
    ## connection for a protocol string
    ## e.g. ``/wakusub/0.0.1``, etc...
    debug "Incoming WakuRelay connection", connection = conn, protocol = proto

    try:
      await w.handleConn(conn, proto)
    except CancelledError:
      # This is top-level procedure which will work as separate task, so it
      # do not need to propogate CancelledError.
      debug "Unexpected cancellation in relay handler",
        conn = conn, error = getCurrentExceptionMsg()
    except CatchableError:
      error "WakuRelay handler leaks an error",
        conn = conn, error = getCurrentExceptionMsg()

  # XXX: Handler hijack GossipSub here?
  w.handler = handler
  # `codec=` prepends to GossipSub's `/meshsub/*` list, so replace `codecs` directly.
  w.codecs = @[WakuRelayCodec]

let RelayMsgInfoLogs = getEnv("RELAY_MSG_INFO_LOGS").toLowerAscii() in ["1", "true"]
  ## Opt-in at runtime (`RELAY_MSG_INFO_LOGS=1`), e.g. for DST nodes.
  ## Off by default so production logs are not flooded.

template relayMsgLog(args: varargs[untyped]): untyped =
  if RelayMsgInfoLogs:
    info args
  else:
    trace args

proc logMessageInfo*(
    w: WakuRelay,
    remotePeerId: string,
    topic: string,
    msg_id_short: string,
    msg: WakuMessage,
    onRecv: bool,
) =
  let msg_hash = computeMessageHash(topic, msg).to0xHex()
  let payloadSize = float64(msg.payload.len)

  if onRecv:
    relayMsgLog "Received relay message",
      my_peer_id = w.switch.peerInfo.peerId,
      msg_hash = msg_hash,
      msg_id = msg_id_short,
      from_peer_id = remotePeerId,
      topic = topic,
      contentTopic = msg.contentTopic,
      receivedTime = getNowInNanosecondTime(),
      payloadSizeBytes = payloadSize
  else:
    relayMsgLog "Sent relay message",
      my_peer_id = w.switch.peerInfo.peerId,
      msg_hash = msg_hash,
      msg_id = msg_id_short,
      to_peer_id = remotePeerId,
      topic = topic,
      contentTopic = msg.contentTopic,
      sentTime = getNowInNanosecondTime(),
      payloadSizeBytes = payloadSize

  # Peers pick the topic (a lightpush request, a crafted RPC).
  let label = w.metricTopics.topicLabel(topic)
  var shardMetrics = w.msgMetricsPerShard.getOrDefault(label, ShardMetrics())
  shardMetrics.count += 1
  shardMetrics.sizeSum += payloadSize
  if payloadSize > shardMetrics.maxSize:
    shardMetrics.maxSize = payloadSize
  shardMetrics.avgSize = shardMetrics.sizeSum / shardMetrics.count
  w.msgMetricsPerShard[label] = shardMetrics

  logos_delivery_relay_max_msg_bytes_per_shard.set(
    shardMetrics.maxSize, labelValues = [label]
  )

  logos_delivery_relay_avg_msg_bytes_per_shard.set(
    shardMetrics.avgSize, labelValues = [label]
  )

  logos_delivery_relay_total_msg_bytes_per_shard.set(
    shardMetrics.sizeSum, labelValues = [label]
  )

proc isSubscribed*(w: WakuRelay, topic: PubsubTopic): bool =
  GossipSub(w).topics.hasKey(topic)

proc recalculateTopicHealth*(w: WakuRelay, topic: PubsubTopic) =
  ## Makes `topicsHealthLoop` calculate the health of `topic` again.
  # Peers send subscriptions and control messages for any topic.
  if not w.isSubscribed(topic):
    return
  w.topicHealthDirty.incl(topic)
  w.topicHealthUpdateEvent.fire()

proc initRelayObservers(w: WakuRelay) =
  proc decodeRpcMessageInfo(
      peer: PubSubPeer, msg: Message
  ): Result[
      tuple[msgId: string, topic: string, wakuMessage: WakuMessage, msgSize: int], void
  ] =
    let msg_id = w.msgIdProvider(msg).valueOr:
      debug "Error generating message id",
        my_peer_id = w.switch.peerInfo.peerId,
        from_peer_id = peer.peerId,
        pubsub_topic = msg.topic,
        error = $error
      return err()

    let msg_id_short = shortLog(msg_id)

    let wakuMessage = WakuMessage.decode(msg.payloadBytes).valueOr:
      debug "Error decoding to Waku Message",
        my_peer_id = w.switch.peerInfo.peerId,
        msg_id = msg_id_short,
        from_peer_id = peer.peerId,
        pubsub_topic = msg.topic,
        error = $error
      return err()

    let msgSize = msg.payloadBytes.len + msg.topic.len
    return ok((msg_id_short, msg.topic, wakuMessage, msgSize))

  proc updateMetrics(
      peer: PubSubPeer,
      pubsub_topic: string,
      msg: WakuMessage,
      msgSize: int,
      onRecv: bool,
  ) =
    # Peers pick the topic (a lightpush request, a crafted RPC).
    let label = w.metricTopics.topicLabel(pubsub_topic)
    if onRecv:
      logos_delivery_relay_network_bytes.inc(
        msgSize.int64, labelValues = [label, "gross", "in"]
      )
    else:
      # sent traffic can only be "net"
      # TODO: If we can measure unsuccessful sends would mean a possible distinction between gross/net
      logos_delivery_relay_network_bytes.inc(
        msgSize.int64, labelValues = [label, "net", "out"]
      )

  proc recalculateMeshTopics(msgs: RPCMsg) =
    ## A GRAFT or a PRUNE changes the mesh of its topic, whichever side sends it.
    if msgs.control.isNone():
      return
    let ctrl = msgs.control.get()

    for graft in ctrl.graft:
      if graft.topicID.len > 0:
        w.recalculateTopicHealth(graft.topicID)

    for prune in ctrl.prune:
      if prune.topicID.len > 0:
        w.recalculateTopicHealth(prune.topicID)

  proc recordGraftsSent(peer: PubSubPeer, msgs: RPCMsg) =
    ## Recorded here, not read from gossipsub's peer stats, to stay decoupled
    ## from libp2p internals. The observer is set before the first subscribe, so
    ## no GRAFT is missed.
    if msgs.control.isNone():
      return
    let now = Moment.now()
    for graft in msgs.control.get().graft:
      let sent = addr w.graftsSent.mgetOrPut(graft.topicID, initTable[PeerId, Moment]())
      for peerId in toSeq(sent[].keys()):
        if now - sent[].getOrDefault(peerId) >= MaxGraftRefusalWindow:
          sent[].del(peerId)
      sent[][peer.peerId] = now

  proc recordRefusals(peer: PubSubPeer, msgs: RPCMsg) =
    ## A peer that refused late once gets a longer wait, so it causes at most one
    ## short false status.
    if msgs.control.isNone():
      return
    let now = Moment.now()
    for prune in msgs.control.get().prune:
      w.graftsSent.withValue(prune.topicID, sent):
        sent[].withValue(peer.peerId, at):
          let took = now - at[]
          if took < MaxGraftRefusalWindow:
            w.slowestRefusal[peer.peerId] =
              max(took, w.slowestRefusal.getOrDefault(peer.peerId))
        sent[].del(peer.peerId)

  proc onRecv(peer: PubSubPeer, msgs: var RPCMsg) =
    recordRefusals(peer, msgs)
    recalculateMeshTopics(msgs)
    # A peer that joins or leaves a shard changes whether the shard has peers.
    for sub in msgs.subscriptions:
      if sub.topic.isSome():
        w.recalculateTopicHealth(sub.topic.get())

    for msg in msgs.messages:
      let (msg_id_short, topic, wakuMessage, msgSize) = decodeRpcMessageInfo(peer, msg).valueOr:
        continue
      # message receive log happens in onValidated observer as onRecv is called before checks
      updateMetrics(peer, topic, wakuMessage, msgSize, onRecv = true)
    discard

  proc onValidated(peer: PubSubPeer, msg: Message, msgId: MessageId) =
    let msg_id_short = shortLog(msgId)
    let wakuMessage = WakuMessage.decode(msg.payloadBytes).valueOr:
      debug "onValidated: failed decoding to Waku Message",
        my_peer_id = w.switch.peerInfo.peerId,
        msg_id = msg_id_short,
        from_peer_id = peer.peerId,
        pubsub_topic = msg.topic,
        error = $error
      return

    logMessageInfo(
      w, shortLog(peer.peerId), msg.topic, msg_id_short, wakuMessage, onRecv = true
    )

  proc onSend(peer: PubSubPeer, msgs: var RPCMsg) =
    recalculateMeshTopics(msgs)
    recordGraftsSent(peer, msgs)

    for msg in msgs.messages:
      let (msg_id_short, topic, wakuMessage, msgSize) = decodeRpcMessageInfo(peer, msg).valueOr:
        debug "onSend: failed decoding RPC info",
          my_peer_id = w.switch.peerInfo.peerId, to_peer_id = peer.peerId
        continue
      logMessageInfo(
        w, shortLog(peer.peerId), topic, msg_id_short, wakuMessage, onRecv = false
      )
      updateMetrics(peer, topic, wakuMessage, msgSize, onRecv = false)

  let administrativeObserver =
    PubSubObserver(onRecv: onRecv, onSend: onSend, onValidated: onValidated)

  w.addObserver(administrativeObserver)

method subscribePeer*(w: WakuRelay, peer: PeerId) {.gcsafe.} =
  ## Opens our relay stream to a peer that we dialled, unless the relay peer limit
  ## would refuse the peer's own stream. A peer that dialled us opens its stream
  ## first, and gossipsub opens ours when it handles that stream. The limit then
  ## admits such a peer before we open a stream to it.
  let dialled = not w.switch.connManager.selectMuxer(peer, Direction.Out).isNil()
  if dialled and w.canAcceptIncoming(peer):
    procCall GossipSub(w).subscribePeer(peer)

proc new*(
    T: type WakuRelay,
    switch: Switch,
    maxMessageSize = int(DefaultMaxWakuMessageSize),
    maxRelayPeers = Opt.none(int),
    ipColocationLimit = DefaultIpColocationLimit,
): WakuRelayResult[T] =
  ## maxMessageSize: max num bytes that are allowed for the encoded WakuMessage.
  ## Gossipsub gets this limit plus `DefaultSafetyBufferProtocolOverhead` as the
  ## read cap of one RPC message.
  ## maxRelayPeers: inbound relay streams admitted at once, at most one per peer.
  ## None admits all.
  ## ipColocationLimit: peers sharing one IP before gossipsub scoring penalizes
  ## them. 0 disables the penalty.

  var w: WakuRelay
  try:
    w = WakuRelay.init(
      switch = switch,
      anonymize = true,
      verifySignature = false,
      sign = false,
      triggerSelf = false,
      msgIdProvider = defaultMessageIdProvider,
      maxMessageSize = maxMessageSize + DefaultSafetyBufferProtocolOverhead,
      rng = switch.rng,
      parameters = gossipsubParams(ipColocationLimit),
    )
    w.maxEncodedMessageSize = maxMessageSize
    w.brokerCtx = globalBrokerContext()

    procCall GossipSub(w).initPubSub()
    w.selfHandled = TimedCache[MessageId].init(
      GossipsubParameters.seenTTL, maxSize = GossipsubParameters.seenMaxSize
    )
    w.contentTopicMigration = ContentTopicMigration.init()
    w.topicsHealth = initTable[string, TopicHealth]()
    w.topicHealthUpdateEvent = newAsyncEvent()
    w.topicHealthDirty = initHashSet[string]()
    w.topicHealthCheckAll = false
    w.initProtocolHandler()
    w.initRelayObservers()
    if maxRelayPeers.isSome():
      w.setStreamLimits(
        maxIncomingStreamsTotal = maxRelayPeers.get(), maxIncomingStreamsPerPeer = 1
      )
  except InitializationError:
    return err("initialization error: " & getCurrentExceptionMsg())

  return ok(w)

proc addValidator*(
    w: WakuRelay, handler: WakuValidatorHandler, errorMessage: string = ""
) {.gcsafe.} =
  w.wakuValidators.add((handler, errorMessage))

proc addObserver*(w: WakuRelay, observer: PubSubObserver) {.gcsafe.} =
  ## Observes when a message is sent/received from the GossipSub PoV
  procCall GossipSub(w).addObserver(observer)

proc getDHigh*(T: type WakuRelay): int =
  return GossipsubParameters.dHigh

proc getPubSubPeersInMesh*(
    w: WakuRelay, pubsubTopic: PubsubTopic
): Result[HashSet[PubSubPeer], string] =
  ## Returns the list of PubSubPeers in a mesh defined by the passed pubsub topic.
  ## The 'mesh' atribute is defined in the GossipSub ref object.

  # If pubsubTopic is empty, we return all peers in mesh for any pubsub topic
  if pubsubTopic == "":
    var allPeers = initHashSet[PubSubPeer]()
    for topic, topicMesh in w.mesh.pairs:
      allPeers = allPeers.union(topicMesh)
    return ok(allPeers)

  if not w.mesh.hasKey(pubsubTopic):
    debug "No mesh peer for the given pubsub topic", pubsubTopic = pubsubTopic
    return ok(initHashSet[PubSubPeer]())

  let peersRes = catch:
    w.mesh[pubsubTopic]

  let peers: HashSet[PubSubPeer] = peersRes.valueOr:
    return err(
      "getPubSubPeersInMesh - exception accessing " & pubsubTopic & ": " & error.msg
    )

  return ok(peers)

proc getPeersInMesh*(
    w: WakuRelay, pubsubTopic: PubsubTopic = ""
): Result[seq[PeerId], string] =
  ## Returns the list of peerIds in a mesh defined by the passed pubsub topic.
  ## The 'mesh' atribute is defined in the GossipSub ref object.
  let pubSubPeers = ?w.getPubSubPeersInMesh(pubsubTopic)
  let peerIds = toSeq(pubSubPeers).mapIt(it.peerId)

  return ok(peerIds)

proc getNumPeersInMesh*(w: WakuRelay, pubsubTopic: PubsubTopic): Result[int, string] =
  ## Returns the number of peers in a mesh defined by the passed pubsub topic.

  let peers = w.getPubSubPeersInMesh(pubsubTopic).valueOr:
    return err(
      "getNumPeersInMesh - failed retrieving peers in mesh: " & pubsubTopic & ": " &
        error
    )

  return ok(peers.len)

proc subscribedTopics*(w: WakuRelay): seq[PubsubTopic] =
  return toSeq(GossipSub(w).topics.keys())

proc graftRefusalWindow*(w: WakuRelay, peerId: PeerId): Duration =
  ## Twice the slowest refusal seen from the peer, within the window bounds.
  let learned = w.slowestRefusal.getOrDefault(peerId) * 2
  return min(MaxGraftRefusalWindow, max(GraftRefusalWindow, learned))

proc graftConfirmedAt(w: WakuRelay, peerId: PeerId, topic: PubsubTopic): Moment =
  ## When a GRAFT of this node to the peer stops being refusable. `default(Moment)`
  ## if this node sent the peer no GRAFT.
  w.graftsSent.withValue(topic, sent):
    sent[].withValue(peerId, at):
      return at[] + w.graftRefusalWindow(peerId)
  return default(Moment)

proc canStillRefuseGraft(w: WakuRelay, peerId: PeerId, topic: PubsubTopic): bool =
  return Moment.now() < w.graftConfirmedAt(peerId, topic)

proc nextGraftConfirmation*(w: WakuRelay): Opt[Moment] =
  ## The earliest moment a mesh peer that can still refuse a GRAFT starts to
  ## count. A peer that accepts a GRAFT sends nothing, so no event marks it.
  var next = Opt.none(Moment)
  for topic in w.subscribedTopics():
    for peerId in w.getPeersInMesh(topic).get(@[]):
      let at = w.graftConfirmedAt(peerId, topic)
      if Moment.now() < at and (next.isNone() or at < next.get()):
        next = Opt.some(at)
  return next

proc getConfirmedMeshSize(w: WakuRelay, topic: PubsubTopic): int =
  ## Leaves out the peers that can still refuse the GRAFT of this node.
  let peers = w.getPeersInMesh(topic).get(@[])
  return peers.countIt(not w.canStillRefuseGraft(it, topic))

proc hasPeersOnShard(w: WakuRelay, topic: PubsubTopic): bool =
  ## A connected peer subscribed to the shard, in the mesh or not. Outside the
  ## mesh it still gossips the shard's messages to this node, and flood
  ## publishing sends to it.
  return w.gossipsub.getOrDefault(topic).len > 0

proc hasPeersOnAllShards*(w: WakuRelay): bool =
  let topics = w.subscribedTopics()
  return topics.len > 0 and topics.allIt(w.hasPeersOnShard(it))

proc calculateTopicHealth(wakuRelay: WakuRelay, topic: string): TopicHealth =
  ## Counts the confirmed mesh peers, and with none the peers on the shard
  ## outside the mesh, as the connection status does.
  let numPeersInMesh = wakuRelay.getConfirmedMeshSize(topic)

  if numPeersInMesh < 1:
    if wakuRelay.hasPeersOnShard(topic):
      return TopicHealth.MINIMALLY_HEALTHY
    return TopicHealth.UNHEALTHY
  elif numPeersInMesh < wakuRelay.parameters.dLow:
    return TopicHealth.MINIMALLY_HEALTHY
  return TopicHealth.SUFFICIENTLY_HEALTHY

proc getMinMeshSize*(w: WakuRelay): int =
  ## Returns the confirmed mesh size of the subscribed shard with the fewest mesh peers.
  let meshSizes = w.subscribedTopics().mapIt(w.getConfirmedMeshSize(it))
  if meshSizes.len == 0:
    return 0
  return min(meshSizes)

proc topicsHealthLoop(w: WakuRelay) {.async.} =
  while true:
    let next = w.nextGraftConfirmation()
    if next.isNone():
      await w.topicHealthUpdateEvent.wait()
    elif not await w.topicHealthUpdateEvent.wait().withTimeout(
      next.get() - Moment.now() + 10.milliseconds
    ):
      # A peer that accepts a GRAFT sends nothing, so its topic is not known here.
      w.topicHealthCheckAll = true
    w.topicHealthUpdateEvent.clear()

    var topicsToCheck: seq[string]

    if w.topicHealthCheckAll:
      topicsToCheck = toSeq(w.topics.keys)
    else:
      topicsToCheck = toSeq(w.topicHealthDirty)

    w.topicHealthCheckAll = false
    w.topicHealthDirty.clear()

    var futs = newSeq[Future[void]]()

    for topic in topicsToCheck:
      # guard against topic being unsubscribed since fire()
      if not w.isSubscribed(topic):
        continue

      let
        oldHealth = w.topicsHealth.getOrDefault(topic, TopicHealth.UNHEALTHY)
        currentHealth = w.calculateTopicHealth(topic)

      if oldHealth == currentHealth:
        continue

      w.topicsHealth[topic] = currentHealth

      EventShardTopicHealthChange.emit(w.brokerCtx, topic, currentHealth)

      if not w.onTopicHealthChange.isNil():
        futs.add(w.onTopicHealthChange(topic, currentHealth))

    if futs.len() > 0:
      try:
        discard await allFinished(futs)
      except CancelledError:
        break
      except CatchableError as e:
        debug "Error in topic health callback", error = e.msg

    # safety cooldown to protect from edge cases
    await sleepAsync(100.milliseconds)

proc exportContentTopics*(w: WakuRelay) =
  ## Adds the content topics received since the last export to
  ## `logos_delivery_rln_content_topics` and empties the table.
  for topic, counts in w.contentTopicMigration.flush():
    # `topic` is a configured pubsub topic or `other`, as `topicLabel` returns.
    let shard = w.metricTopics.shardLabel(topic)
    for migrated in Migrated:
      logos_delivery_rln_content_topics.inc(
        counts[migrated].int64, labelValues = [shard, enumLabel(migrated)]
      )

proc contentTopicsExportLoop(w: WakuRelay) {.async: (raises: [CancelledError]).} =
  while true:
    await sleepAsync(ContentTopicsExportInterval)
    w.exportContentTopics()

method start*(w: WakuRelay) {.async: (raises: [CancelledError]).} =
  info "start"
  await procCall GossipSub(w).start()

  w.peerEventListener = WakuPeerEvent.listen(
    w.brokerCtx,
    proc(evt: WakuPeerEvent): Future[void] {.async: (raises: []), gcsafe.} =
      if evt.kind == WakuPeerEventKind.EventDisconnected:
        w.topicHealthCheckAll = true
        w.topicHealthUpdateEvent.fire()
    ,
  ).valueOr:
    error "could not listen to peer events", error = error
    WakuPeerEventListener()
  w.topicHealthLoopHandle = w.topicsHealthLoop()
  w.contentTopicsExportLoopHandle = w.contentTopicsExportLoop()

method stop*(w: WakuRelay) {.async: (raises: []).} =
  info "stop"
  await procCall GossipSub(w).stop()

  await WakuPeerEvent.dropListener(w.brokerCtx, w.peerEventListener)

  if not w.topicHealthLoopHandle.isNil():
    await w.topicHealthLoopHandle.cancelAndWait()
  if not w.contentTopicsExportLoopHandle.isNil():
    await w.contentTopicsExportLoopHandle.cancelAndWait()

  # GossipSub.stop emptied the meshes without waking the health loop
  for topic in toSeq(w.topicsHealth.keys):
    let currentHealth = w.calculateTopicHealth(topic)
    if w.topicsHealth.getOrDefault(topic, TopicHealth.UNHEALTHY) != currentHealth:
      w.topicsHealth[topic] = currentHealth
      EventShardTopicHealthChange.emit(w.brokerCtx, topic, currentHealth)

proc observeContentTopic(w: WakuRelay, pubsubTopic: PubsubTopic, msg: WakuMessage) =
  w.contentTopicMigration.observe(
    w.metricTopics.topicLabel(pubsubTopic), msg.contentTopic, msg.proof.len > 0
  )

proc generateOrderedValidator(w: WakuRelay): ValidatorHandler {.gcsafe.} =
  # rejects messages that are not WakuMessage
  let wrappedValidator = proc(
      pubsubTopic: string, message: messages.Message
  ): Future[ValidationResult] {.async.} =
    # Gossipsub caps only the RPC read, so the WakuMessage limit is applied here.
    if message.payloadBytes.len > w.maxEncodedMessageSize:
      logos_delivery_relay_too_large_messages.inc(labelValues = ["receive"])
      trace "Rejecting relay message, too large",
        pubsubTopic = pubsubTopic,
        messageSizeBytes = message.payloadBytes.len,
        maxMessageSize = w.maxEncodedMessageSize
      return ValidationResult.Reject

    # can be optimized by checking if the message is a WakuMessage without allocating memory
    # see nim-libp2p protobuf library
    let msg = WakuMessage.decode(message.payloadBytes).valueOr:
      debug "Rejecting relay message, decode error",
        pubsubTopic = pubsubTopic, error = $error
      return ValidationResult.Reject

    logos_delivery_rln_relay_messages.inc(
      labelValues = [
        w.metricTopics.shardLabel(pubsubTopic),
        if msg.proof.len > 0: "true" else: "false",
      ]
    )
    w.observeContentTopic(pubsubTopic, msg)

    # now sequentially validate the message
    for (validator, errorMessage) in w.wakuValidators:
      let validatorRes = await validator(pubsubTopic, msg)

      if validatorRes != ValidationResult.Accept:
        let msgHash = computeMessageHash(pubsubTopic, msg).to0xHex()
        debug "Rejecting relay message, waku validator rejected",
          msg_hash = msgHash,
          pubsubTopic = pubsubTopic,
          contentTopic = msg.contentTopic,
          validatorRes = validatorRes,
          error = errorMessage

        return validatorRes

    return ValidationResult.Accept

  return wrappedValidator

proc validateMessage*(
    w: WakuRelay, pubsubTopic: string, msg: WakuMessage
): Future[Result[void, string]] {.async.} =
  let messageSizeBytes = msg.encode().len
  let msgHash = computeMessageHash(pubsubTopic, msg).to0xHex()

  validateWakuMessageFields(msg).isOkOr:
    logos_delivery_relay_invalid_messages.inc(labelValues = ["validate"])
    debug "Waku message that the decoder refuses", msg_hash = msgHash, error = $error
    return err($error)

  if messageSizeBytes > w.maxEncodedMessageSize:
    logos_delivery_relay_too_large_messages.inc(labelValues = ["validate"])
    let message = fmt"Message size exceeded maximum of {w.maxEncodedMessageSize} bytes"
    debug "Too large Waku message",
      msg_hash = msgHash,
      error = message,
      messageSizeBytes = messageSizeBytes,
      maxMessageSize = w.maxEncodedMessageSize

    return err(message)

  for (validator, message) in w.wakuValidators:
    let validatorRes = await validator(pubsubTopic, msg)
    if validatorRes != ValidationResult.Accept:
      if message.len > 0:
        debug "Invalid Waku message", msg_hash = msgHash, error = message
        return err(message)
      else:
        ## This should never happen
        error "uncertain invalid Waku message", msg_hash = msgHash, error = message
        return err("validator failed")

  return ok()

proc subscribe*(w: WakuRelay, pubsubTopic: PubsubTopic, handler: WakuRelayHandler) =
  debug "Subscribing to pubsub topic", pubsubTopic = pubsubTopic

  # We need to wrap the handler since gossipsub doesnt understand WakuMessage
  let topicHandler = proc(
      pubsubTopic: string, data: seq[byte]
  ): Future[void] {.gcsafe, raises: [].} =
    let decMsg = WakuMessage.decode(data).valueOr:
      debug "Failed to decode WakuMessage, validator passed a wrong message",
        pubsubTopic = pubsubTopic, error = error
      let fut = newFuture[void]()
      fut.complete()
      return fut
    # this subscription handler is called once for every validated message
    # that will be relayed, hence this is the place we can count net incoming traffic
    logos_delivery_relay_network_bytes.inc(
      data.len.int64 + pubsubTopic.len.int64,
      labelValues = [w.metricTopics.topicLabel(pubsubTopic), "net", "in"],
    )

    return handler(pubsubTopic, decMsg)

  # Add the ordered validator to the topic
  # This assumes that if `w.validatorInserted.hasKey(pubSubTopic) is true`, it contains the ordered validator.
  # Otherwise this might lead to unintended behaviour.
  if not w.topicValidator.hasKey(pubSubTopic):
    let newValidator = w.generateOrderedValidator()
    procCall GossipSub(w).addValidator(pubSubTopic, newValidator)
    w.topicValidator[pubSubTopic] = newValidator

  # set this topic parameters for scoring
  w.topicParams[pubsubTopic] = TopicParameters

  # subscribe to the topic with our wrapped handler
  procCall GossipSub(w).subscribe(pubsubTopic, topicHandler)

  w.topicHandlers[pubsubTopic] = topicHandler
  w.recalculateTopicHealth(pubsubTopic)

proc unsubscribeAll*(w: WakuRelay, pubsubTopic: PubsubTopic) =
  ## Unsubscribe all handlers on this pubsub topic

  debug "Unsubscribe all", pubsubTopic = pubsubTopic

  procCall GossipSub(w).unsubscribeAll(pubsubTopic)
  w.topicValidator.del(pubsubTopic)
  w.topicHandlers.del(pubsubTopic)
  w.topicsHealth.del(pubsubTopic)
  w.topicHealthDirty.excl(pubsubTopic)

proc unsubscribe*(w: WakuRelay, pubsubTopic: PubsubTopic) =
  if not w.topicValidator.hasKey(pubsubTopic):
    debug "Unsubscribe: no validator for this topic", pubsubTopic
    return

  if not w.topicHandlers.hasKey(pubsubTopic):
    debug "Not subscribed to the given topic", pubsubTopic
    return

  var topicHandler: TopicHandler
  var topicValidator: ValidatorHandler
  try:
    topicHandler = w.topicHandlers[pubsubTopic]
    topicValidator = w.topicValidator[pubsubTopic]
  except KeyError:
    error "exception in unsubscribe", pubsubTopic, error = getCurrentExceptionMsg()
    return

  debug "Unsubscribe", pubsubTopic
  procCall GossipSub(w).unsubscribe(pubsubTopic, topicHandler)
  procCall GossipSub(w).removeValidator(pubsubTopic, topicValidator)

  w.topicValidator.del(pubsubTopic)
  w.topicHandlers.del(pubsubTopic)
  w.topicsHealth.del(pubsubTopic)
  w.topicHealthDirty.excl(pubsubTopic)

type LocalDelivery = proc(
  w: WakuRelay, pubsubTopic: PubsubTopic, message: WakuMessage, data: seq[byte]
): Future[void] {.async, nimcall.}

proc deliverAsOwn(
    w: WakuRelay, pubsubTopic: PubsubTopic, message: WakuMessage, data: seq[byte]
) {.async.} =
  if not w.ownMessageHandler.isNil():
    await w.ownMessageHandler(pubsubTopic, message)

proc deliverAsReceived(
    w: WakuRelay, pubsubTopic: PubsubTopic, message: WakuMessage, data: seq[byte]
) {.async.} =
  # Gossipsub does not bring a message back to its publisher, so the
  # `subscribe` handlers get it here. They serve it too.
  await procCall PubSub(w).handleData(pubsubTopic, data)

proc publishImpl(
    w: WakuRelay,
    pubsubTopic: PubsubTopic,
    wakuMessage: WakuMessage,
    deliverLocally: LocalDelivery,
): Future[Result[int, PublishOutcome]] {.async.} =
  if pubsubTopic.isEmptyOrWhitespace():
    return err(NoTopicSpecified)

  validateWakuMessageFields(wakuMessage).isOkOr:
    logos_delivery_relay_invalid_messages.inc(labelValues = ["publish"])
    debug "Not publishing a message that the decoder refuses",
      pubsubTopic = pubsubTopic, error = $error
    return err(InvalidMessage)

  var message = wakuMessage
  if message.timestamp == 0:
    message.timestamp = getNowInNanosecondTime()

  let data = message.encode()

  let msgHash = computeMessageHash(pubsubTopic, message).to0xHex()
  if data.len > w.maxEncodedMessageSize:
    logos_delivery_relay_too_large_messages.inc(labelValues = ["publish"])
    debug "Not publishing a message that is too large",
      msg_hash = msgHash,
      pubsubTopic = pubsubTopic,
      messageSizeBytes = data.len,
      maxMessageSize = w.maxEncodedMessageSize
    return err(MessageTooLarge)

  trace "Start publish Waku message",
    msg_hash = msgHash, pubsubTopic = pubsubTopic, contentTopic = message.contentTopic

  let pubsubMessage = Message(data: data, topic: pubsubTopic)
  let msgId = w.msgIdProvider(pubsubMessage).valueOr:
    return err(CannotGenerateMessageId)

  if w.hasSeen(w.salt(msgId)):
    return err(DuplicateMessage)

  let fitsMaxSize = RPCMsg.withMessages(pubsubMessage).encodedSize() <= w.maxMessageSize

  let relayedPeerCount = await procCall GossipSub(w).publish(pubsubTopic, data)

  # A lone node still serves its own message (store, filter push), so this does
  # not wait for a peer. The id is consumed only for a topic that has a handler,
  # and a retry after `NoPeersToPublish` is not handled twice.
  if fitsMaxSize and w.topicHandlers.hasKey(pubsubTopic) and not w.selfHandled.put(
    msgId
  ):
    await deliverLocally(w, pubsubTopic, message, data)

  if relayedPeerCount <= 0:
    return err(NoPeersToPublish)

  return ok(relayedPeerCount)

proc publish*(
    w: WakuRelay, pubsubTopic: PubsubTopic, wakuMessage: WakuMessage
): Future[Result[int, PublishOutcome]] {.async.} =
  ## Publishes a message of this node. This node serves it through
  ## `ownMessageHandler`, not the `subscribe` handlers.
  return await w.publishImpl(pubsubTopic, wakuMessage, deliverAsOwn)

proc publishForPeer*(
    w: WakuRelay, pubsubTopic: PubsubTopic, wakuMessage: WakuMessage
): Future[Result[int, PublishOutcome]] {.async.} =
  ## Publishes a message of another peer, as a lightpush server does for its
  ## clients. To this node it is a received message: it goes to the `subscribe`
  ## handlers, once per message id, instead of `ownMessageHandler`.
  return await w.publishImpl(pubsubTopic, wakuMessage, deliverAsReceived)

proc getConnectedPubSubPeers*(
    w: WakuRelay, pubsubTopic: PubsubTopic
): Result[HashSet[PubsubPeer], string] =
  ## Returns the list of peerIds of connected peers and subscribed to the passed pubsub topic.
  ## The 'gossipsub' atribute is defined in the GossipSub ref object.

  if pubsubTopic == "":
    ## Return all the connected peers
    var peerIds = initHashSet[PubsubPeer]()
    for k, v in w.gossipsub:
      peerIds = peerIds + v
    return ok(peerIds)

  if not w.gossipsub.hasKey(pubsubTopic):
    return err(
      "getConnectedPeers - there is no gossipsub peer for the given pubsub topic: " &
        pubsubTopic
    )

  let peersRes = catch:
    w.gossipsub[pubsubTopic]

  let peers: HashSet[PubSubPeer] = peersRes.valueOr:
    return
      err("getConnectedPeers - exception accessing " & pubsubTopic & ": " & error.msg)

  return ok(peers)

proc getConnectedPeers*(
    w: WakuRelay, pubsubTopic: PubsubTopic
): Result[seq[PeerId], string] =
  ## Returns the list of peerIds of connected peers and subscribed to the passed pubsub topic.
  ## The 'gossipsub' atribute is defined in the GossipSub ref object.

  let peers = ?w.getConnectedPubSubPeers(pubsubTopic)

  let peerIds = toSeq(peers).mapIt(it.peerId)
  return ok(peerIds)

proc getNumConnectedPeers*(
    w: WakuRelay, pubsubTopic: PubsubTopic
): Result[int, string] =
  ## Returns the number of connected peers and subscribed to the passed pubsub topic.

  ## Return all the connected peers
  let peers = w.getConnectedPubSubPeers(pubsubTopic).valueOr:
    return err(
      "getNumConnectedPeers - failed retrieving peers in mesh: " & pubsubTopic & ": " &
        error
    )

  return ok(peers.len)

proc getSubscribedTopics*(w: WakuRelay): seq[PubsubTopic] =
  ## Returns a seq containing the current list of subscribed topics
  return PubSub(w).topics.keys.toSeq().mapIt(cast[PubsubTopic](it))
