import chronos, results, confutils, confutils/defs
import logos_delivery

type CliArgs = object
  ethRpcEndpoint* {.
    defaultValue: "", desc: "ETH RPC Endpoint, if passed, RLN is enabled"
  .}: string

proc periodicSender(logos: LogosDelivery): Future[void] {.async.} =
  let sentListener = MessageSentEvent.listen(
    proc(event: MessageSentEvent) {.async: (raises: []).} =
      echo "Message sent with hash: ", event.messageHash
  ).valueOr:
    echo "Failed to listen to message sent event: ", error
    return

  let errorListener = MessageErrorEvent.listen(
    proc(event: MessageErrorEvent) {.async: (raises: []).} =
      echo "Message failed to send with hash: ",
        event.messageHash, " kind: ", event.kind, " error: ", event.error
  ).valueOr:
    echo "Failed to listen to message error event: ", error
    return

  let propagatedListener = MessagePropagatedEvent.listen(
    proc(event: MessagePropagatedEvent) {.async: (raises: []).} =
      echo "Message propagated with hash: ", event.messageHash
  ).valueOr:
    echo "Failed to listen to message propagated event: ", error
    return

  defer:
    await MessageSentEvent.dropListener(sentListener)
    await MessageErrorEvent.dropListener(errorListener)
    await MessagePropagatedEvent.dropListener(propagatedListener)

  ## Periodically sends a Waku message every 30 seconds
  var counter = 0
  while true:
    let envelope = MessageEnvelope.init(
      contentTopic = "example/content/topic",
      payload = "Hello Waku! Message number: " & $counter,
    )

    let msgHash = (await logos.messagingClient.send(envelope)).valueOr:
      # A refused message gets no event; the app decides whether to retry.
      echo "Send refused: ", error
      await sleepAsync(30.seconds)
      continue

    echo "Sending message with hash: ", msgHash.to0xHex(), " counter: ", counter

    counter += 1
    await sleepAsync(30.seconds)

when isMainModule:
  let args = CliArgs.load()

  echo "Starting Waku node..."

  # Without an ETH RPC endpoint, use a network that needs none. With one, connect
  # to TWN, which uses it for RLN.
  let preset = if args.ethRpcEndpoint == "": "logos.dev" else: "twn"
  let network = NetworkConf.init(preset = preset).valueOr:
    echo "Failed to load the network preset: ", error
    quit(QuitFailure)

  var kernel = KernelConf(networkConf: network, protocolsConf: ProtocolsConf.core())
  kernel.protocolsConf.mix.enabled = network.mix.enabled
  # Port 0: the system picks a free one.
  kernel.nodeConf.transport.tcpPort = Port(0)
  kernel.nodeConf.discovery.discv5UdpPort = Port(0)
  kernel.nodeConf.transport.nat = NatStrategy(kind: NatAny)
  if args.ethRpcEndpoint != "":
    kernel.nodeConf.rln.ethClientUrls = @[args.ethRpcEndpoint]

  # Reliability makes the node confirm each send, so `MessageSentEvent` fires.
  var messaging = MessagingConf()
  messaging.reliability = true

  # Create the Logos Messaging stack (Waku + messaging)
  let conf = LogosDeliveryConf(kernelConf: kernel, messagingConf: Opt.some(messaging))
  let node = (waitFor LogosDelivery.new(conf)).valueOr:
    echo "Failed to create node: ", error
    quit(QuitFailure)

  echo("Logos Messaging node created successfully!")

  # Start the node
  (waitFor node.start()).isOkOr:
    echo "Failed to start node: ", error
    quit(QuitFailure)

  echo "Node started successfully!"

  asyncSpawn periodicSender(node)

  runForever()
