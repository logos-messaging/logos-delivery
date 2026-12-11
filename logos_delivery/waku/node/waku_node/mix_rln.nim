{.push raises: [].}
import chronos, chronicles, results
import mix_rln_spam_protection/module_api
import logos_delivery/api/events/kernel_events
import
  logos_delivery/waku/
    [waku_core, node/waku_node, node/subscription_manager, rln/rln_plugin]
import ./relay

proc publishMetadata(
    node: WakuNode, topic: string, data: seq[byte]
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  var message = WakuMessage(
    payload: data,
    contentTopic: topic,
    timestamp: getNowInNanosecondTime(),
    ephemeral: true,
  )
  # Coordination messages use the node's mounted Relay RLN backend. Mix per-hop
  # proofs use wakuMixRln's separate scope.
  if node.rlnPlugin.isSome():
    try:
      message = (await attachProof(node.rlnPlugin, message)).valueOr:
        return err("Failed to attach Relay RLN proof: " & $error)
    except CancelledError as exc:
      raise exc
    except CatchableError as exc:
      return err("Relay RLN proof generation failed: " & exc.msg)
  # Only a node that relays publishes coordination: `startMixRln` gives a node
  # without Relay a publisher that drops it.
  try:
    let peers = (await node.publish(Opt.none(PubsubTopic), message)).valueOr:
      return err("Mix coordination publish failed: " & error)
    if peers == 0:
      return err("No Relay peers for Mix coordination")
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    return err("Mix coordination publish failed: " & exc.msg)
  return ok()

proc watchMixMembership*(node: WakuNode) =
  ## Mix follows the membership with its cover traffic; the node follows it
  ## with its record, which changes only when the node becomes able or unable
  ## to prove.
  let plugin = node.wakuMixRln
  if plugin.isNil() or node.mixMembershipWatched == plugin:
    return
  node.mixMembershipWatched = plugin
  let ready = new bool
  ready[] = plugin.membership().state == MixMembershipState.Ready
  plugin.registerOnMembershipChange(
    proc(membership: MixMembership) {.gcsafe, raises: [].} =
      let nowReady = membership.state == MixMembershipState.Ready
      if nowReady == ready[]:
        return
      ready[] = nowReady
      if node.mixRlnStopping:
        return
      if nowReady:
        info "Mix RLN membership is usable", rateLimit = membership.rateLimit
      else:
        notice "No usable Mix RLN membership; this node cannot prove a Mix hop",
          membership = membership.state
      MixMembershipChangedEvent.emit(
        node.brokerCtx, MixMembershipChangedEvent(usable: nowReady)
      )
      node.mixAdvertChanged("mix membership")
  )

proc stopMixRln*(node: WakuNode) {.async: (raises: []).} =
  if node.wakuMixRln.isNil():
    return
  if node.wakuMixRlnListener.isSome():
    await MessageSeenEvent.dropListener(node.brokerCtx, node.wakuMixRlnListener.get())
  node.wakuMixRlnListener = Opt.none(MessageSeenEventListener)
  node.mixRlnStopping = true
  try:
    await node.wakuMixRln.stop()
  finally:
    node.mixRlnStopping = false

proc startMixRln*(
    node: WakuNode
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  ## A node that relays (Core) also coordinates: it publishes
  ## the metadata of the proofs it verifies over Relay, and applies what other
  ## nodes publish. With Relay RLN mounted that publish carries a Relay RLN
  ## proof; without it the metadata goes out unproven, as any message on a
  ## network without Relay RLN does. A node without Relay (Edge) is no hop for
  ## others and takes no part in coordination: it publishes nothing and does
  ## not subscribe to the metadata topic. It still checks the proofs it
  ## verifies against its own nullifier log.
  ##
  ## Coordination is only as trustworthy as Relay RLN validation on the
  ## receiving nodes: the plugin checks nothing but the epoch of the metadata
  ## it applies. Without Relay RLN, or with `rln-disable-validation`, any relay
  ## peer can publish forged "nullifier seen" metadata, so that honest mix
  ## packets are refused, or flood the metadata topic. Mix RLN without Relay
  ## RLN is accepted for testing.
  if node.wakuMixRln.isNil():
    return err("Mix RLN is not configured")
  let coordinates = not node.wakuRelay.isNil()
  let plugin = node.wakuMixRln
  if coordinates:
    plugin.setPublishCallback(
      proc(topic: string, data: seq[byte]): Future[Result[void, string]] {.async.} =
        return await node.publishMetadata(topic, data)
    )
  else:
    # The plugin refuses to start without a publisher.
    plugin.setPublishCallback(
      proc(topic: string, data: seq[byte]): Future[Result[void, string]] {.async.} =
        return ok()
    )
    info "Mix RLN without coordination: this node does not relay"
  # A node without a usable Mix membership cannot prove a hop. That does not
  # stop startup: the plugin keeps reading the membership, which can arrive later.
  node.watchMixMembership()
  (await plugin.start()).isOkOr:
    return err("Failed to start Mix RLN plugin: " & $error)
  if plugin.membership().state != MixMembershipState.Ready:
    notice "No usable Mix RLN membership yet; this node cannot prove a Mix hop until it has one",
      membership = plugin.membership().state
  if not coordinates or node.wakuMixRlnListener.isSome():
    return ok()
  let handler = proc(event: MessageSeenEvent): Future[void] {.async: (raises: []).} =
    if event.message.contentTopic == plugin.config.metadataTopic:
      plugin.handleProofMetadata(event.message.payload).isOkOr:
        debug "Rejected Mix coordination metadata", error
  let listener = MessageSeenEvent.listen(node.brokerCtx, handler).valueOr:
    await node.stopMixRln()
    return err(error)
  node.wakuMixRlnListener = Opt.some(listener)
  node.subscriptionManager.subscribe(plugin.config.metadataTopic).isOkOr:
    await node.stopMixRln()
    return err(error)
  return ok()
