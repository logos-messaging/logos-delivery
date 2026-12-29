{.push raises: [].}

import
  chronicles,
  chronos,
  metrics,
  stew/byteutils,
  stew/endians2,
  libp2p/protocols/pubsub/gossipsub,
  libp2p/protocols/pubsub/errors,
  nimcrypto/sha2,
  secp256k1

const MessageWindowInSec = 5 * 60 # +- 5 minutes

import ../waku_relay/protocol, ../waku_core

type ProtectedShard* {.requiresInit.} = object
  shard*: uint16
  key*: secp256k1.SkPublicKey

declarePublicCounter logos_delivery_msg_validator_signed_outcome,
  "number of messages for each validation outcome", ["result"]

# Application level message hash
proc msgHash*(pubSubTopic: string, msg: WakuMessage): array[32, byte] =
  var ctx: sha256
  ctx.init()
  defer:
    ctx.clear()

  ctx.update(pubsubTopic.toBytes())
  ctx.update(msg.payload)
  ctx.update(msg.contentTopic.toBytes())
  ctx.update(msg.timestamp.uint64.toBytes(Endianness.littleEndian))
  # ctx.update(msg.meta) meta is not included in the message hash, as the signature goes in the meta field
  ctx.update(
    if msg.ephemeral:
      @[1.byte]
    else:
      @[0.byte]
  )

  return ctx.finish()

proc withinTimeWindow*(msg: WakuMessage): bool =
  # Returns true if the message timestamp is:
  # abs(now - msg.timestamp) < MessageWindowInSec
  let ts = msg.timestamp
  let now = getNowInNanosecondTime()
  let window = getNanosecondTime(MessageWindowInSec)

  return ts > now - window and ts < now + window

proc addSignedShardsValidator*(
    w: WakuRelay, protectedShards: seq[ProtectedShard], clusterId: uint16
) =
  debug "Adding validator to signed shards", protectedShards, clusterId

  proc validator(
      topic: string, msg: WakuMessage
  ): Future[errors.ValidationResult] {.async.} =
    var outcome = errors.ValidationResult.Reject

    for protectedShard in protectedShards:
      let topicString =
        $RelayShard(clusterId: clusterId, shardId: uint16(protectedShard.shard))
      if (topicString == topic):
        if msg.timestamp != 0:
          if msg.withinTimeWindow():
            let msgHash = SkMessage(topic.msgHash(msg))
            SkSignature.fromRaw(msg.meta).isErrOr:
              if value.verify(msgHash, protectedShard.key):
                outcome = errors.ValidationResult.Accept

        if outcome != errors.ValidationResult.Accept:
          debug "Signed topic validation failed",
            topic = topic, publicShardKey = protectedShard.key
        logos_delivery_msg_validator_signed_outcome.inc(
          labelValues = [enumLabel(outcome)]
        )
        return outcome

    return errors.ValidationResult.Accept

  w.addValidator(validator, "signed shard validation failed")
