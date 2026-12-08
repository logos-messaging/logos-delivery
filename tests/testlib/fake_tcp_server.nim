{.used.}

import chronos

type FakeTcpServer* = ref object
  ## A TCP server that is no libp2p node, so no dial to it gives a connection.
  server*: StreamServer
  accepted*: int ## the count of the TCP connections that it accepted
  openConnections: seq[StreamTransport] ## the connections that it did not close
  closeAtOnce: bool ## it closes each connection when it accepts it

proc newFakeTcpServer*(closeAtOnce: bool): FakeTcpServer =
  let fake = FakeTcpServer(closeAtOnce: closeAtOnce)
  proc onAccept(server: StreamServer, transp: StreamTransport) {.async: (raises: []).} =
    inc fake.accepted
    if fake.closeAtOnce:
      await transp.closeWait()
    else:
      fake.openConnections.add(transp)

  fake.server = createStreamServer(initTAddress("127.0.0.1:0"), onAccept, {ReuseAddr})
  fake.server.start()
  return fake

proc port*(fake: FakeTcpServer): int =
  ## The TCP port that the server listens on.
  return int(fake.server.localAddress().port)

proc closeOpenConnections*(fake: FakeTcpServer) {.async.} =
  for transp in fake.openConnections:
    await transp.closeWait()
  fake.openConnections.setLen(0)

proc stop*(fake: FakeTcpServer) {.async.} =
  await fake.closeOpenConnections()
  fake.server.stop()
  await fake.server.closeWait()
