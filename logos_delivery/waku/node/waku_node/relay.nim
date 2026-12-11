{.push raises: [].}

import
  std/net,
  chronos,
  chronicles,
  metrics,
  results,
  stew/byteutils,
  eth/common/keys,
  eth/p2p/discoveryv5/enr,
  libp2p/crypto/crypto,
  libp2p/protocols/ping,
  libp2p/protocols/pubsub/gossipsub,
  libp2p/protocols/pubsub/pubsub,
  libp2p/protocols/pubsub/rpc/messages,
  libp2p/builders,
  libp2p/transports/tcptransport,
  libp2p/transports/wstransport,
  brokers/broker_context

import
  logos_delivery/waku/[
    waku_relay,
    waku_core,
    waku_core/topics/sharding,
    rln/markers,
    rln/protocol_metrics,
    rln/rln_plugin,
    node/waku_node,
    node/subscription_manager,
    node/peer_manager,
    rln/types,
  ]
import logos_delivery/api/events/kernel_events # MessageSeenEvent

export waku_relay.WakuRelayHandler

logScope:
  topics = "waku node relay api"

## Waku relay

proc getTopicOfSubscriptionEvent(
    node: WakuNode, subscription: SubscriptionEvent
): Result[(PubsubTopic, Opt[ContentTopic]), string] =
  case subscription.kind
  of ContentSub, ContentUnsub:
    if node.wakuAutoSharding.isSome():
      let shard = node.wakuAutoSharding.get().getShard((subscription.topic)).valueOr:
          return err("Autosharding error: " & error)
      return ok(($shard, Opt.some(subscription.topic)))
    else:
      return
        err("Static sharding is used, relay subscriptions must specify a pubsub topic")
  of PubsubSub, PubsubUnsub:
    return ok((subscription.topic, Opt.none(ContentTopic)))

proc validateShardOfNode*(
    node: WakuNode, pubsubTopic: PubsubTopic
): Result[void, string] =
  ## A node stays on its own cluster and, under autosharding, on the cluster's shards.
  ## Topics that are not shards are not this check's concern.
  let shard = RelayShard.parseStaticSharding(pubsubTopic).valueOr:
    return ok()

  if node.wakuAutoSharding.isSome():
    let sharding = node.wakuAutoSharding.get()
    if uint32(shard.clusterId) != uint32(sharding.clusterId):
      return err(
        "shard of another cluster: " & $shard.clusterId & " vs " & $sharding.clusterId
      )
    if shard.shardId notin sharding.shards:
      return err(
        "shard outside the cluster shards: " & $shard.shardId & " vs " & $sharding.shards
      )
  elif not node.wakuMetadata.isNil():
    if uint32(shard.clusterId) != node.wakuMetadata.clusterId:
      return err(
        "shard of another cluster: " & $shard.clusterId & " vs " &
          $node.wakuMetadata.clusterId
      )

  return ok()

proc subscribe*(
    node: WakuNode, subscription: SubscriptionEvent, handler: WakuRelayHandler
): Result[void, string] =
  ## Subscribes to a PubSub or Content topic. Triggers handler when receiving messages on
  ## this topic. WakuRelayHandler is a method that takes a topic and a Waku message.
  ## If `handler` is nil, the API call will subscribe to the topic in the relay mesh
  ## but no app handler will be registered at this time (it can be registered later with
  ## another call to this proc for the same gossipsub topic).

  if isNil(node.wakuRelay):
    debug "Invalid API call to `subscribe`. WakuRelay not mounted."
    return err("Invalid API call to `subscribe`. WakuRelay not mounted.")

  let (pubsubTopic, contentTopicOp) = getTopicOfSubscriptionEvent(node, subscription).valueOr:
    debug "Failed to decode subscription event", error = error
    return err("Failed to decode subscription event: " & error)

  node.validateShardOfNode(pubsubTopic).isOkOr:
    return err("could not subscribe to: " & pubsubTopic & ": " & error)

  if contentTopicOp.isSome():
    return
      node.subscriptionManager.subscribe(pubsubTopic, contentTopicOp.get(), handler)
  return node.subscriptionManager.subscribeShard(pubsubTopic, handler)

proc unsubscribe*(
    node: WakuNode, subscription: SubscriptionEvent
): Result[void, string] =
  ## Unsubscribes from a specific PubSub or Content topic.
  ## A content topic only drops its own interest: the shard is left, and its app handler
  ## removed, once no other content topic or direct shard subscription wants it.
  ## NOTE: This works because using MAPI and Kernel API at the same time is unsupported.

  if isNil(node.wakuRelay):
    debug "Invalid API call to `unsubscribe`. WakuRelay not mounted."
    return err("Invalid API call to `unsubscribe`. WakuRelay not mounted.")

  let (pubsubTopic, contentTopicOp) = getTopicOfSubscriptionEvent(node, subscription).valueOr:
    debug "Failed to decode unsubscribe event", error = error
    return err("Failed to decode unsubscribe event: " & error)

  if contentTopicOp.isSome():
    return node.subscriptionManager.unsubscribe(pubsubTopic, contentTopicOp.get())
  return node.subscriptionManager.unsubscribeAll(pubsubTopic)

proc isSubscribed*(
    node: WakuNode, subscription: SubscriptionEvent
): Result[bool, string] =
  if node.wakuRelay.isNil():
    debug "Invalid API call to `isSubscribed`. WakuRelay not mounted."
    return err("Invalid API call to `isSubscribed`. WakuRelay not mounted.")

  let (pubsubTopic, contentTopicOp) = getTopicOfSubscriptionEvent(node, subscription).valueOr:
    debug "Failed to decode subscription event", error = error
    return err("Failed to decode subscription event: " & error)

  return ok(node.wakuRelay.isSubscribed(pubsubTopic))

proc publish*(
    node: WakuNode, pubsubTopicOp: Opt[PubsubTopic], message: WakuMessage
): Future[Result[int, string]] {.async, gcsafe.} =
  ## Publish a `WakuMessage`. Pubsub topic contains; none, a named or static shard.
  ## `WakuMessage` should contain a `contentTopic` field for light node functionality.
  ## It is also used to determine the shard.

  if node.wakuRelay.isNil():
    let msg =
      "Invalid API call to `publish`. WakuRelay not mounted. Try `lightpush` instead."
    debug "Publish error", err = msg
    # TODO: Improve error handling
    return err(msg)

  let pubsubTopic = pubsubTopicOp.valueOr:
    if node.wakuAutoSharding.isNone():
      return err("Pubsub topic must be specified when static sharding is enabled.")
    node.wakuAutoSharding.get().getShard(message.contentTopic).valueOr:
      let msg = "Autosharding error: " & error
      return err(msg)

  let numPeers = (await node.wakuRelay.publish(pubsubTopic, message)).valueOr:
    debug "waku.relay did not publish", error = error
    # Todo: If NoPeersToPublish, we might want to return ok(0) instead!!!
    return err("publish failed in relay: " & $error)

  debug "waku.relay published",
    peerId = node.peerId,
    pubsubTopic = pubsubTopic,
    msg_hash = pubsubTopic.computeMessageHash(message).to0xHex(),
    publishTime = getNowInNanosecondTime(),
    numPeers = numPeers

  # TODO: investigate if we can return error in case numPeers is 0
  ok(numPeers)

proc mountRelay*(
    node: WakuNode,
    peerExchangeHandler = Opt.none(RoutingRecordsHandler),
    maxMessageSize = int(DefaultMaxWakuMessageSize),
): Future[Result[void, string]] {.async.} =
  if not node.wakuRelay.isNil():
    debug "wakuRelay already mounted, skipping"
    return err("wakuRelay already mounted, skipping")

  ## The default relay topics is the union of all configured topics plus default PubsubTopic(s)
  info "mounting relay protocol"

  # Relay admits a tenth more peers than the relay peer limit, at least 1. A full node
  # then still takes a new relay peer, and its next pruning pass evicts an older one.
  let maxRelayPeers = node.peerManager.maxRelayPeers
  let headroom = max(1, maxRelayPeers div 10)
  node.wakuRelay = WakuRelay.new(
    node.switch,
    maxMessageSize,
    Opt.some(maxRelayPeers + headroom),
    node.peerManager.colocationLimit,
  ).valueOr:
    error "failed mounting relay protocol", error = error
    return err("failed mounting relay protocol: " & error)

  ## Add peer exchange handler
  if peerExchangeHandler.isSome():
    node.wakuRelay.parameters.enablePX = true
      # Feature flag for peer exchange in nim-libp2p
    node.wakuRelay.routingRecordsHandler.add(peerExchangeHandler.get())

  if node.started:
    await node.wakuRelay.start()
    await node.reconnectRelayPeers()

  node.switch.mount(node.wakuRelay, protocolMatcher(WakuRelayCodec))

  debug "relay mounted successfully"
  return ok()

  ## Waku RLN Relay

proc registerRlnMessageCounter(node: WakuNode) =
  ## Without proof validation the node still counts each message that the RLN
  ## validator would see, and accepts it.
  proc counter(
      topic: string, message: WakuMessage
  ): Future[pubsub.ValidationResult] {.async.} =
    logos_delivery_rln_messages_total.inc()
    return pubsub.ValidationResult.Accept

  node.wakuRelay.addValidator(counter, RlnValidatorErrorMsg)

proc registerRlnValidator(
    node: WakuNode,
    plugin: RlnPlugin,
    commonConf: RlnCommonConf,
    spamHandler = Opt.none(SpamHandler),
) =
  ## Registers the backend-agnostic RLN message validator. Verdicts come from
  ## the mounted backend's `validateProof`; the validator never names a backend.
  info "Setting rln validator"

  if node.wakuRelay.isNil():
    info "WakuRelay not mounted; RLN validator not set"
    return

  if commonConf.disableValidation:
    # Temporary RLN phase-in: published messages still carry proofs, but
    # received messages pass through unchecked.
    info "RLN proof validation is disabled; messages are counted and accepted without a proof check"
    node.registerRlnMessageCounter()
    return

  let validateProof = plugin.validateProof
  if validateProof.isNil():
    info "RLN backend has no proof validation; messages are counted and accepted without a proof check"
    node.registerRlnMessageCounter()
    return

  proc validator(
      topic: string, message: WakuMessage
  ): Future[pubsub.ValidationResult] {.async.} =
    trace "RLN topic validator is called"
    logos_delivery_rln_messages_total.inc()

    logos_delivery_rln_proof_verification_duration_seconds.nanosecondTime:
      let validation = await validateProof(message)

    let res = validation.valueOr:
      # no verdict from the backend — don't score the peer down for our own failure
      trace "RLN validator ignore", error = $error
      logos_delivery_rln_errors_total.inc(labelValues = ["no_verdict"])
      return pubsub.ValidationResult.Ignore

    let proof = byteutils.toHex(message.proof)
    case res.verdict
    of ProofVerdict.Valid:
      trace "Message validity is verified, relaying", proof = proof
      logos_delivery_rln_valid_messages_total.inc(
        labelValues = [node.wakuRelay.metricTopics.shardLabel(topic)]
      )
      return pubsub.ValidationResult.Accept
    of ProofVerdict.Invalid:
      trace "Message validity could not be verified, discarding", proof = proof
      logos_delivery_rln_invalid_messages_total.inc(labelValues = ["invalid_proof"])
      return pubsub.ValidationResult.Reject
    of ProofVerdict.Duplicate:
      trace "Duplicate rln proof, discarding", proof = proof
      logos_delivery_rln_invalid_messages_total.inc(labelValues = ["duplicate"])
      return pubsub.ValidationResult.Reject
    of ProofVerdict.RateLimitViolation:
      trace "Rate limit violation found, discarding", proof = proof
      logos_delivery_rln_spam_messages_total.inc()
      if spamHandler.isSome():
        let handler = spamHandler.get()
        handler(message)
      return pubsub.ValidationResult.Reject

  debug "Registering RLN validator"
  node.wakuRelay.addValidator(validator, RlnValidatorErrorMsg)

proc mountRln*(
    node: WakuNode,
    plugin: RlnPlugin,
    commonConf: RlnCommonConf,
    spamHandler = Opt.none(SpamHandler),
) =
  ## Mounts an RLN backend on `node`: records its plugin and registers the
  ## RLN relay validator.
  node.rlnPlugin = Opt.some(plugin)
  node.registerRlnValidator(plugin, commonConf, spamHandler)
