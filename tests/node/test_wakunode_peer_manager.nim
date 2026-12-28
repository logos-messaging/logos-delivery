{.used.}

import
  results,
  os,
  std/[importutils, sequtils, tables],
  testutils/unittests,
  chronos,
  # chronos/timer,
  times,
  libp2p/[peerstore, crypto/crypto, multiaddress],
  libp2p/protocols/identify,
  libp2p/protocols/connectivity/relay/[relay, utils]

from times import getTime, toUnix

import
  logos_delivery/waku/[
    waku,
    waku_core,
    api/peer_manager as waku_api_peer_manager,
    node/peer_manager,
    waku_node,
    discovery/waku_discv5,
    waku_filter_v2/common,
    waku_metadata,
    waku_relay/protocol,
  ],
  ../testlib/[wakucore, wakunode, testasync, testutils, comparisons, stub_relay],
  ../waku_enr/utils,
  ../waku_archive/archive_utils,
  ../waku_discv5/utils,
  ./peer_manager/peer_store/utils

const DEFAULT_PRE_START_PROTOCOLS: seq[string] = @[
  "/ipfs/id/1.0.0", "/libp2p/autonat/2/dial-request", "/libp2p/autonat/1.0.0",
  "/libp2p/circuit/relay/0.2.0/stop",
]

const DEFAULT_PROTOCOLS: seq[string] =
  DEFAULT_PRE_START_PROTOCOLS & @[IdentifyPushCodec]

let
  listenIp = parseIpAddress("0.0.0.0")
  listenPort = Port(0)

suite "Peer Manager":
  var
    pubsubTopic {.threadvar.}: PubsubTopic
    contentTopic {.threadvar.}: ContentTopic

  var
    server {.threadvar.}: WakuNode
    serverPeerStore {.threadvar.}: PeerStore
    client {.threadvar.}: WakuNode
    clientPeerStore {.threadvar.}: PeerStore

  var
    serverRemotePeerInfo {.threadvar.}: RemotePeerInfo
    serverPeerId {.threadvar.}: PeerId
    clientRemotePeerInfo {.threadvar.}: RemotePeerInfo
    clientPeerId {.threadvar.}: PeerId

  asyncSetup:
    pubsubTopic = DefaultPubsubTopic
    contentTopic = DefaultContentTopic

    let
      serverKey = generateSecp256k1Key()
      clientKey = generateSecp256k1Key()

    server = newTestWakuNode(serverKey, listenIp, Port(0))
    serverPeerStore = server.peerManager.switch.peerStore
    client = newTestWakuNode(clientKey, listenIp, Port(0))
    clientPeerStore = client.peerManager.switch.peerStore

    await allFutures(server.start(), client.start())

    serverRemotePeerInfo = server.switch.peerInfo.toRemotePeerInfo()
    serverPeerId = serverRemotePeerInfo.peerId
    clientRemotePeerInfo = client.switch.peerInfo.toRemotePeerInfo()
    clientPeerId = clientRemotePeerInfo.peerId

  asyncTeardown:
    await allFutures(server.stop(), client.stop())

  suite "Peer Connectivity, Management, and Store":
    asyncTest "Peer Connection Validation":
      # When a client connects to a server
      await client.connectToNodes(@[serverRemotePeerInfo])

      # Then the server should have the client in its peer store
      check:
        clientPeerStore.peerExists(serverRemotePeerInfo.peerId)
        clientPeerStore.getPeer(serverPeerId).connectedness == Connectedness.Connected
        serverPeerStore.getPeer(clientPeerId).connectedness == Connectedness.Connected

    asyncTest "Static redial ignores maxFailedAttempts":
      ## Given a static peer that already failed more often than the limit
      client.peerManager.maxFailedAttempts = 1
      client.peerManager.initialBackoffInSec = 1
      let staticAddr = $serverRemotePeerInfo.addrs[0] & "/p2p/" & $serverPeerId
      clientPeerStore[NumberFailedConnBook].book[serverPeerId] = 5
      clientPeerStore[ConnectionBook].book[serverPeerId] = CannotConnect
      check not client.peerManager.canBeConnected(serverPeerId)

      ## When the redial loop runs
      client.peerManager.startStaticPeersRedial(@[staticAddr])

      ## Then the client still dials it
      checkUntilTimeout:
        client.switch.isConnected(serverPeerId)

    asyncTest "Graceful Handling of Non-Existent Peers":
      # Given a non existent RemotePeerInfo
      let
        privKey = generateSecp256k1Key()
        extIp = "127.0.0.1"
        tcpPort = 61500u16
        udpPort = 9000u16
        nonExistentRecord = newTestEnrRecord(
          privKey = privKey, extIp = extIp, tcpPort = tcpPort, udpPort = udpPort
        )
        nonExistentRemotePeerInfo = nonExistentRecord.toRemotePeerInfo().value()

      # When a client connects to the non existent peer
      await client.connectToNodes(@[nonExistentRemotePeerInfo])

      # Then the client exists in the peer store but is marked as a failed connection
      let parsedRemotePeerInfo =
        clientPeerStore.getPeer(nonExistentRemotePeerInfo.peerId)
      check:
        clientPeerStore.peerExists(nonExistentRemotePeerInfo.peerId)
        parsedRemotePeerInfo.connectedness == CannotConnect
        parsedRemotePeerInfo.lastFailedConn <= Moment.init(getTime().toUnix, Second)
        parsedRemotePeerInfo.numberFailedConn == 1

    suite "Peer Store Pruning":
      asyncTest "Capacity is not exceeded":
        # Given the client's peer store has a capacity of 1
        clientPeerStore.setCapacity(1)

        # And the client connects to the server
        await client.connectToNodes(@[serverRemotePeerInfo])
        check:
          clientPeerStore.peers().len == 1

        # When pruning the client's store
        client.peerManager.prunePeerStore()

        # Then no peers are removed
        check:
          clientPeerStore.peers().len == 1

      asyncTest "Capacity is not exceeded but some peers are unhealthy":
        # Given the client's peer store has a capacity of 1
        clientPeerStore.setCapacity(1)

        # And the client connects to the server
        await client.connectToNodes(@[serverRemotePeerInfo])
        check:
          clientPeerStore.peers().len == 1

        # Given the server is marked as CannotConnect
        client.peerManager.switch.peerStore[ConnectionBook].book[serverPeerId] =
          CannotConnect

        # When pruning the client's store
        client.peerManager.prunePeerStore()

        # Then no peers are removed
        check:
          clientPeerStore.peers().len == 1

      asyncTest "Capacity is exceeded but all peers are healthy":
        # Given the client's peer store has a capacity of 0
        clientPeerStore.setCapacity(0)

        # And the client connects to the server
        await client.connectToNodes(@[serverRemotePeerInfo])
        check:
          clientPeerStore.peers().len == 1

        # When pruning the client's store
        client.peerManager.prunePeerStore()

        # Then no peers are removed
        check:
          clientPeerStore.peers().len == 1

      asyncTest "Failed connections":
        # Given the client's peer store has a capacity of 0 and maxFailedAttempts of 1
        clientPeerStore.setCapacity(0)
        client.peerManager.maxFailedAttempts = 1

        # And the client connects to the server
        await client.connectToNodes(@[serverRemotePeerInfo])
        check:
          clientPeerStore.peers().len == 1

        # Given the server is marked as having 1 failed connection
        client.peerManager.switch.peerStore[NumberFailedConnBook].book[serverPeerId] = 1

        # When pruning the client's store
        client.peerManager.prunePeerStore()

        # Then the server is removed from the client's peer store
        check:
          clientPeerStore.peers().len == 0

      asyncTest "Shardless":
        # Given the client's peer store has a capacity of 0
        clientPeerStore.setCapacity(0)

        # And the client connects to the server
        await client.connectToNodes(@[serverRemotePeerInfo])
        check:
          clientPeerStore.peers().len == 1

        # Given the server is marked as not connected
        client.peerManager.switch.peerStore[ConnectionBook].book[serverPeerId] =
          CannotConnect

        # When pruning the client's store
        client.peerManager.prunePeerStore()

        # Then the server is removed from the client's peer store
        check:
          clientPeerStore.peers().len == 0

      asyncTest "Higher than avg shard count":
        # Given the client's peer store has a capacity of 0
        clientPeerStore.setCapacity(0)

        # And the server's remote peer info contains the node's ENR
        serverRemotePeerInfo.enr = Opt.some(server.enr)

        # And the client connects to the server
        await client.connectToNodes(@[serverRemotePeerInfo])
        check:
          clientPeerStore.peers().len == 1

        # Given the server is marked as not connected
        # (There's only one shard in the ENR so avg shards will be the same as the shard count; hence it will be purged.)
        client.peerManager.switch.peerStore[ConnectionBook].book[serverPeerId] =
          CannotConnect

        # When pruning the client's store
        client.peerManager.prunePeerStore()

        # Then the server is removed from the client's peer store
        check:
          clientPeerStore.peers().len == 0

    suite "Enforcing Colocation Limits":
      asyncTest "Without colocation limits":
        # Given two extra clients
        let
          client2Key = generateSecp256k1Key()
          client3Key = generateSecp256k1Key()
          client2 = newTestWakuNode(client2Key, listenIp, listenPort)
          client3 = newTestWakuNode(client3Key, listenIp, listenPort)

        await allFutures(client2.start(), client3.start())

        # And the server's peer manager has no colocation limit
        server.peerManager.colocationLimit = 0

        # When all clients connect to the server
        await client.connectToNodes(@[serverRemotePeerInfo])
        await client2.connectToNodes(@[serverRemotePeerInfo])
        await client3.connectToNodes(@[serverRemotePeerInfo])

        # Then the server should have all clients in its peer store
        check:
          serverPeerStore.peers().len == 3

        # Teardown
        await allFutures(client2.stop(), client3.stop())

      asyncTest "With colocation limits":
        # Given two extra clients
        let
          client2Key = generateSecp256k1Key()
          client3Key = generateSecp256k1Key()
          client2 = newTestWakuNode(client2Key, listenIp, listenPort)
          client3 = newTestWakuNode(client3Key, listenIp, listenPort)

        await allFutures(client2.start(), client3.start())

        # And the server's peer manager has a colocation limit of 1
        server.peerManager.colocationLimit = 1

        # When all clients connect to the server
        await client.connectToNodes(@[serverRemotePeerInfo])
        await client2.connectToNodes(@[serverRemotePeerInfo])
        await client3.connectToNodes(@[serverRemotePeerInfo])

        # Then the server should have only 1 client in its peer store
        check:
          serverPeerStore.peers().len == 1

        # Teardown
        await allFutures(client2.stop(), client3.stop())

    suite "In-memory Data Structure Verification":
      asyncTest "Cannot add self":
        # When trying to add self to the peer store
        client.peerManager.addPeer(clientRemotePeerInfo)

        # Then the peer store should not contain the peer
        check:
          not clientPeerStore.peerExists(clientPeerId)

      asyncTest "Peer stored in peer store":
        # When adding a peer other than self to the peer store
        client.peerManager.addPeer(serverRemotePeerInfo)

        # Then the peer store should contain the peer
        check:
          clientPeerStore.peerExists(serverPeerId)
          clientPeerStore[AddressBook][serverPeerId] == serverRemotePeerInfo.addrs

    suite "Protocol-Specific Peer Handling":
      asyncTest "Peer Protocol Support Verification - No waku protocols":
        # When connecting to a server with no Waku protocols
        await client.connectToNodes(@[serverRemotePeerInfo])

        # Then the stored protocols should be the default (libp2p) ones
        check:
          clientPeerStore.peerExists(serverPeerId)
          clientPeerStore.getPeer(serverPeerId).protocols == DEFAULT_PROTOCOLS

      asyncTest "Peer Protocol Support Verification (Before Connection)":
        # Given the server has mounted some Waku protocols
        (await server.mountRelay()).isOkOr:
          assert false, "Failed to mount relay"
        await server.mountFilter()

        # When connecting to the server
        await client.connectToNodes(@[serverRemotePeerInfo])

        # Then the stored protocols should include the Waku protocols
        check:
          clientPeerStore.peerExists(serverPeerId)
          clientPeerStore.getPeer(serverPeerId).protocols ==
            DEFAULT_PROTOCOLS & @[WakuRelayCodec, WakuFilterSubscribeCodec]

      asyncTest "Service-Specific Peer Addition":
        # Given a server mounts some Waku protocols
        await server.mountFilter()

        # And another server that mounts different Waku protocols
        let
          server2Key = generateSecp256k1Key()
          server2 = newTestWakuNode(server2Key, listenIp, listenPort)

        await server2.start()

        let
          server2RemotePeerInfo = server2.switch.peerInfo.toRemotePeerInfo()
          server2PeerId = server2RemotePeerInfo.peerId

        (await server2.mountRelay()).isOkOr:
          assert false, "Failed to mount relay"

        # When connecting to both servers
        await client.connectToNodes(@[serverRemotePeerInfo, server2RemotePeerInfo])

        # Then the peer store should contain both peers with the correct protocols
        check:
          clientPeerStore.peerExists(serverPeerId)
          clientPeerStore.getPeer(serverPeerId).protocols ==
            DEFAULT_PROTOCOLS & @[WakuFilterSubscribeCodec]
          clientPeerStore.peerExists(server2PeerId)
          clientPeerStore.getPeer(server2PeerId).protocols ==
            DEFAULT_PROTOCOLS & @[WakuRelayCodec]

        # Cleanup
        await server2.stop()

    suite "Tracked Peer Metadata":
      asyncTest "Metadata Recording":
        # When adding a peer other than self to the peer store
        serverRemotePeerInfo.enr = Opt.some(server.enr)
        client.peerManager.addPeer(serverRemotePeerInfo)

        # Then the peer store should contain the peer
        check clientPeerStore.peerExists(serverPeerId)

        # And all the peer's information should be stored
        check:
          clientPeerStore[AddressBook][serverPeerId] == serverRemotePeerInfo.addrs
          clientPeerStore[ENRBook][serverPeerId].raw ==
            serverRemotePeerInfo.enr.get().raw
          chainedComparison(
            clientPeerStore[ProtoBook][serverPeerId],
            serverRemotePeerInfo.protocols,
            DEFAULT_PROTOCOLS,
          )
          chainedComparison(
            clientPeerStore[AgentBook][serverPeerId], # FIXME: Not assigned
            serverRemotePeerInfo.agent,
            "nim-libp2p",
          )
          chainedComparison(
            clientPeerStore[ProtoVersionBook][serverPeerId], # FIXME: Not assigned
            serverRemotePeerInfo.protoVersion,
            identify.ProtoVersion,
          )
          clientPeerStore[KeyBook][serverPeerId] == serverRemotePeerInfo.publicKey
          chainedComparison(
            clientPeerStore[ConnectionBook][serverPeerId],
            serverRemotePeerInfo.connectedness,
            NOT_CONNECTED,
          )
          chainedComparison(
            clientPeerStore[DisconnectBook][serverPeerId],
            serverRemotePeerInfo.disconnectTime,
            0,
          )
          chainedComparison(
            clientPeerStore[SourceBook][serverPeerId],
            serverRemotePeerInfo.origin,
            UnknownOrigin,
          )
          chainedComparison(
            clientPeerStore[DirectionBook][serverPeerId],
            serverRemotePeerInfo.direction,
            UnknownDirection,
          )
          chainedComparison(
            clientPeerStore[LastFailedConnBook][serverPeerId],
            serverRemotePeerInfo.lastFailedConn,
            Moment.init(0, Second),
          )
          chainedComparison(
            clientPeerStore[NumberFailedConnBook][serverPeerId],
            serverRemotePeerInfo.numberFailedConn,
            0,
          )

      xasyncTest "Metadata Accuracy":
        # Given a second server
        let
          server2Key = generateSecp256k1Key()
          server2 = newTestWakuNode(server2Key, listenIp, listenPort)
          server2RemotePeerInfo = server2.switch.peerInfo.toRemotePeerInfo()
          server2PeerId = server2RemotePeerInfo.peerId

        await server2.start()

        # When the client connects to both servers
        await client.connectToNodes(@[serverRemotePeerInfo, server2RemotePeerInfo])

        # Then the peer store should contain both peers with the correct metadata
        check:
          # Server
          clientPeerStore[AddressBook][serverPeerId] == serverRemotePeerInfo.addrs
          clientPeerStore[ENRBook][serverPeerId].raw ==
            serverRemotePeerInfo.enr.get().raw
          chainedComparison(
            clientPeerStore[ProtoBook][serverPeerId],
            serverRemotePeerInfo.protocols,
            DEFAULT_PROTOCOLS,
          )
          chainedComparison(
            clientPeerStore[AgentBook][serverPeerId], # FIXME: Not assigned
            serverRemotePeerInfo.agent,
            "nim-libp2p",
          )
          chainedComparison(
            clientPeerStore[ProtoVersionBook][serverPeerId], # FIXME: Not assigned
            serverRemotePeerInfo.protoVersion,
            identify.ProtoVersion,
          )
          clientPeerStore[KeyBook][serverPeerId] == serverRemotePeerInfo.publicKey
          chainedComparison(
            clientPeerStore[ConnectionBook][serverPeerId],
            serverRemotePeerInfo.connectedness,
            NOT_CONNECTED,
          )
          chainedComparison(
            clientPeerStore[DisconnectBook][serverPeerId],
            serverRemotePeerInfo.disconnectTime,
            0,
          )
          chainedComparison(
            clientPeerStore[SourceBook][serverPeerId],
            serverRemotePeerInfo.origin,
            UnknownOrigin,
          )
          chainedComparison(
            clientPeerStore[DirectionBook][serverPeerId],
            serverRemotePeerInfo.direction,
            UnknownDirection,
          )
          chainedComparison(
            clientPeerStore[LastFailedConnBook][serverPeerId],
            serverRemotePeerInfo.lastFailedConn,
            Moment.init(0, Second),
          )
          chainedComparison(
            clientPeerStore[NumberFailedConnBook][serverPeerId],
            serverRemotePeerInfo.numberFailedConn,
            0,
          )

          # Server 2
          clientPeerStore[AddressBook][server2PeerId] == server2RemotePeerInfo.addrs
          clientPeerStore[ENRBook][server2PeerId].raw ==
            server2RemotePeerInfo.enr.get().raw
          chainedComparison(
            clientPeerStore[ProtoBook][server2PeerId],
            server2RemotePeerInfo.protocols,
            DEFAULT_PRE_START_PROTOCOLS,
          )
          chainedComparison(
            clientPeerStore[AgentBook][server2PeerId], # FIXME: Not assigned
            server2RemotePeerInfo.agent,
            "nim-libp2p",
          )
          chainedComparison(
            clientPeerStore[ProtoVersionBook][server2PeerId], # FIXME: Not assigned
            server2RemotePeerInfo.protoVersion,
            identify.ProtoVersion,
          )
          clientPeerStore[KeyBook][serverPeerId] == server2RemotePeerInfo.publicKey
          chainedComparison(
            clientPeerStore[ConnectionBook][server2PeerId],
            server2RemotePeerInfo.connectedness,
            NOT_CONNECTED,
          )
          chainedComparison(
            clientPeerStore[DisconnectBook][server2PeerId],
            server2RemotePeerInfo.disconnectTime,
            0,
          )
          chainedComparison(
            clientPeerStore[SourceBook][server2PeerId],
            server2RemotePeerInfo.origin,
            UnknownOrigin,
          )
          chainedComparison(
            clientPeerStore[DirectionBook][server2PeerId],
            server2RemotePeerInfo.direction,
            UnknownDirection,
          )
          chainedComparison(
            clientPeerStore[LastFailedConnBook][server2PeerId],
            server2RemotePeerInfo.lastFailedConn,
            Moment.init(0, Second),
          )
          chainedComparison(
            clientPeerStore[NumberFailedConnBook][server2PeerId],
            server2RemotePeerInfo.numberFailedConn,
            0,
          )

      suite "Peer Connectivity States":
        asyncTest "State Tracking & Transition":
          # Given two correctly initialised nodes, but not connected
          (await server.mountRelay()).isOkOr:
            assert false, "Failed to mount relay"
          (await client.mountRelay()).isOkOr:
            assert false, "Failed to mount relay"

          # Then their connectedness should be NotConnected
          check:
            clientPeerStore.getPeer(serverPeerId).connectedness ==
              Connectedness.NotConnected
            serverPeerStore.getPeer(clientPeerId).connectedness ==
              Connectedness.NotConnected

          # When connecting the client to the server
          await client.connectToNodes(@[serverRemotePeerInfo])

          # Then both peers' connectedness should be Connected
          check:
            clientPeerStore.getPeer(serverPeerId).connectedness ==
              Connectedness.Connected
            serverPeerStore.getPeer(clientPeerId).connectedness ==
              Connectedness.Connected

          # When stopping the switches of either of the peers
          # (Running just one stop is enough to change the states in both peers, but I'll leave both calls as an example)
          await server.switch.stop()
          await client.switch.stop()

          # Then both peers are gracefully disconnected, and turned to CanConnect
          check:
            clientPeerStore.getPeer(serverPeerId).connectedness ==
              Connectedness.CanConnect
            serverPeerStore.getPeer(clientPeerId).connectedness ==
              Connectedness.CanConnect

          # When trying to connect those peers to a non-existent peer
          # Generate an invalid multiaddress, and patching both peerInfos with it so dialing fails
          let multiaddress = MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet()
          serverRemotePeerInfo.addrs = @[multiaddress]
          clientRemotePeerInfo.addrs = @[multiaddress]
          await client.connectToNodes(@[serverRemotePeerInfo])
          await server.connectToNodes(@[clientRemotePeerInfo])

          # Then both peers should be marked as CannotConnect
          check:
            clientPeerStore.getPeer(serverPeerId).connectedness ==
              Connectedness.CannotConnect
            serverPeerStore.getPeer(clientPeerId).connectedness ==
              Connectedness.CannotConnect

      suite "Automatic Reconnection":
        asyncTest "Automatic Reconnection Implementation":
          # Given two correctly initialised nodes, that are available for reconnection
          (await server.mountRelay()).isOkOr:
            assert false, "Failed to mount relay"
          (await client.mountRelay()).isOkOr:
            assert false, "Failed to mount relay"
          await client.connectToNodes(@[serverRemotePeerInfo])

          waitActive:
            clientPeerStore.getPeer(serverPeerId).connectedness ==
              Connectedness.Connected and
              serverPeerStore.getPeer(clientPeerId).connectedness ==
              Connectedness.Connected

          await client.disconnectNode(serverRemotePeerInfo)

          waitActive:
            clientPeerStore.getPeer(serverPeerId).connectedness ==
              Connectedness.CanConnect and
              serverPeerStore.getPeer(clientPeerId).connectedness ==
              Connectedness.CanConnect

          # reconnectPeers only acts on peers restored from persistent storage,
          # so tag the server as such. Peers coming from live discovery are
          # deliberately left out of the reconnect (and its backoff) path.
          client.peerManager.addPeer(serverRemotePeerInfo, origin = Cache)

          # When triggering the reconnection
          await client.peerManager.reconnectPeers(WakuRelayCodec)

          # Then both peers should be marked as Connected
          waitActive:
            clientPeerStore.getPeer(serverPeerId).connectedness ==
              Connectedness.Connected and
              serverPeerStore.getPeer(clientPeerId).connectedness ==
              Connectedness.Connected

          ## Now let's do the same but with backoff period
          await client.disconnectNode(serverRemotePeerInfo)

          waitActive:
            clientPeerStore.getPeer(serverPeerId).connectedness ==
              Connectedness.CanConnect and
              serverPeerStore.getPeer(clientPeerId).connectedness ==
              Connectedness.CanConnect

          # When triggering a reconnection with a backoff period
          let backoffPeriod = chronos.seconds(1)
          let beforeReconnect = getTime().toUnixFloat()
          await client.peerManager.reconnectPeers(WakuRelayCodec, backoffPeriod)
          let reconnectDurationWithBackoffPeriod =
            getTime().toUnixFloat() - beforeReconnect

          # Then both peers should be marked as Connected
          check:
            clientPeerStore.getPeer(serverPeerId).connectedness ==
              Connectedness.Connected
            serverPeerStore.getPeer(clientPeerId).connectedness ==
              Connectedness.Connected
            reconnectDurationWithBackoffPeriod > backoffPeriod.seconds.float

suite "Handling Connections on Different Networks":
  # TODO: Implement after discv5 and peer manager's interaction is understood
  proc buildNode(
      tcpPort: uint16,
      udpPort: uint16,
      bindIp: string = "0.0.0.0",
      extIp: string = "127.0.0.1",
      indices: seq[uint64] = @[],
      recordFlags: Opt[CapabilitiesBitfield] = Opt.none(CapabilitiesBitfield),
      bootstrapRecords: seq[waku_enr.Record] = @[],
  ): (WakuDiscoveryV5, Record) =
    let
      privKey = generateSecp256k1Key()
      record = newTestEnrRecord(
        privKey = privKey,
        extIp = extIp,
        tcpPort = tcpPort,
        udpPort = udpPort,
        indices = indices,
        flags = recordFlags,
      )
      node = newTestDiscv5(
        privKey = privKey,
        bindIp = bindIp,
        tcpPort = tcpPort,
        udpPort = udpPort,
        record = record,
        bootstrapRecords = bootstrapRecords,
      )

    (node, record)

  asyncTest "Same cluster but different shard":
    # peer 1 is on cluster x - shard a  ; peer 2 is on cluster x - shard b
    # todo: Implement after discv5 and peer manager's interaction is understood
    discard

  xasyncTest "Different cluster but same shard":
    # peer 1 is on cluster x - shard a  ; peer 2 is on cluster y - shard a
    # todo: Implement after discv5 and peer manager's interaction is understood
    discard

  xasyncTest "Different cluster and different shard":
    # peer 1 is on cluster x - shard a  ; peer 2 is on cluster y - shard b
    # todo: Implement after discv5 and peer manager's interaction is understood
    discard

  xasyncTest "Same cluster with multiple shards (one shared)":
    # peer 1 is on cluster x - shard [a,b,c]  ; peer 2 is on cluster x - shard [c, d, e]
    # todo: Implement after discv5 and peer manager's interaction is understood
    discard

const baseDbPath = "./peers.test.db"
proc cleanupDb() =
  os.removeFile(baseDbPath)
  os.removeFile(baseDbPath & "-shm")
  os.removeFile(baseDbPath & "-wal")

suite "Persistence Check":
  asyncTest "PeerStorage exists":
    # Cleanup previous existing db
    cleanupDb()

    # Given an on-disk peer db exists, with a peer in it; and two connected nodes
    let
      clientPeerStorage = newTestWakuPeerStorage(Opt.some(baseDbPath))
      serverKey = generateSecp256k1Key()
      clientKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)
      client = newTestWakuNode(
        clientKey, listenIp, listenPort, peerStorage = clientPeerStorage
      )
      serverPeerStore = server.peerManager.switch.peerStore
      clientPeerStore = client.peerManager.switch.peerStore

    await allFutures(server.start(), client.start())

    await client.connectToNodes(@[server.switch.peerInfo.toRemotePeerInfo()])
    check:
      clientPeerStore.peers().len == 1

    await allFutures(server.stop(), client.stop())

    # When initializing a new client using the prepopulated on-disk storage
    let
      newClientPeerStorage = newTestWakuPeerStorage(Opt.some(baseDbPath))
      newClient = newTestWakuNode(
        clientKey, listenIp, listenPort, peerStorage = newClientPeerStorage
      )
      newClientPeerStore = newClient.peerManager.switch.peerStore

    await newClient.start()

    # Then the new client should have the same peer in its peer store
    check:
      newClientPeerStore.peers().len == 1

    # Cleanup
    await newClient.stop()
    cleanupDb()

  asyncTest "PeerStorage exists but no data":
    # Cleanup previous existing db
    cleanupDb()

    # When creating a new server with memory storage, and a client with on-disk peer storage
    let
      clientPeerStorage = newTestWakuPeerStorage(Opt.some(baseDbPath))
      serverKey = generateSecp256k1Key()
      clientKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)
      client = newTestWakuNode(
        clientKey, listenIp, listenPort, peerStorage = clientPeerStorage
      )
      serverPeerStore = server.peerManager.switch.peerStore
      clientPeerStore = client.peerManager.switch.peerStore

    await allFutures(server.start(), client.start())

    # Then the client's peer store should be empty
    check:
      clientPeerStore.peers().len == 0

    # Cleanup
    await allFutures(server.stop(), client.stop())
    cleanupDb()

  asyncTest "PeerStorage not exists":
    # When creating a new server and client, both without peer storage
    let
      serverKey = generateSecp256k1Key()
      clientKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)
      client = newTestWakuNode(clientKey, listenIp, listenPort)
      serverPeerStore = server.peerManager.switch.peerStore
      clientPeerStore = client.peerManager.switch.peerStore

    await allFutures(server.start(), client.start())

    # Then the client's peer store should be empty
    check:
      clientPeerStore.peers().len == 0

    # Cleanup
    await allFutures(server.stop(), client.stop())

suite "Mount Order":
  var
    client {.threadvar.}: WakuNode
    clientRemotePeerInfo {.threadvar.}: RemotePeerInfo
    clientPeerStore {.threadvar.}: PeerStore

  asyncSetup:
    let clientKey = generateSecp256k1Key()

    client = newTestWakuNode(clientKey, listenIp, listenPort)
    clientPeerStore = client.peerManager.switch.peerStore

    await client.start()

    clientRemotePeerInfo = client.switch.peerInfo.toRemotePeerInfo()

  asyncTeardown:
    await client.stop()

  asyncTest "protocol-start-info":
    # Given a server that is initiaalised in the order defined in the title
    let
      serverKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)

    (await server.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    await server.start()
    let
      serverRemotePeerInfo = server.switch.peerInfo.toRemotePeerInfo()
      serverPeerId = serverRemotePeerInfo.peerId

    # When connecting to the server
    await client.connectToNodes(@[serverRemotePeerInfo])

    # Then the peer store should contain the peer with the mounted protocol
    check:
      clientPeerStore.peerExists(serverPeerId)
      clientPeerStore.getPeer(serverPeerId).protocols ==
        DEFAULT_PRE_START_PROTOCOLS & @[WakuRelayCodec, IdentifyPushCodec]

    # Cleanup
    await server.stop()

  asyncTest "protocol-info-start":
    # Given a server that is initialised in the order defined in the title
    let
      serverKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)

    (await server.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    let
      serverRemotePeerInfo = server.switch.peerInfo.toRemotePeerInfo()
      serverPeerId = serverRemotePeerInfo.peerId
    await server.start()

    # When connecting to the server
    await client.connectToNodes(@[serverRemotePeerInfo])

    # Then the peer store should contain the peer with the mounted protocol
    check:
      clientPeerStore.peerExists(serverPeerId)
      clientPeerStore.getPeer(serverPeerId).protocols ==
        DEFAULT_PRE_START_PROTOCOLS & @[WakuRelayCodec]

    # Cleanup
    await server.stop()

  asyncTest "start-protocol-info":
    # Given a server that is initialised in the order defined in the title
    let
      serverKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)

    await server.start()
    (await server.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    let
      serverRemotePeerInfo = server.switch.peerInfo.toRemotePeerInfo()
      serverPeerId = serverRemotePeerInfo.peerId

    # When connecting to the server
    await client.connectToNodes(@[serverRemotePeerInfo])

    # Then the peer store should contain the peer with the mounted protocol
    check:
      clientPeerStore.peerExists(serverPeerId)
      clientPeerStore.getPeer(serverPeerId).protocols ==
        DEFAULT_PROTOCOLS & @[WakuRelayCodec]

    # Cleanup
    await server.stop()

  asyncTest "start-info-protocol":
    # Given a server that is initialised in the order defined in the title
    let
      serverKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)

    await server.start()
    let
      serverRemotePeerInfo = server.switch.peerInfo.toRemotePeerInfo()
      serverPeerId = serverRemotePeerInfo.peerId
    (await server.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    # When connecting to the server
    await client.connectToNodes(@[serverRemotePeerInfo])

    # Then the peer store should contain the peer with the mounted protocol
    check:
      clientPeerStore.peerExists(serverPeerId)
      clientPeerStore.getPeer(serverPeerId).protocols ==
        DEFAULT_PROTOCOLS & @[WakuRelayCodec]

    # Cleanup
    await server.stop()

  asyncTest "info-start-protocol":
    # Given a server that is initialised in the order defined in the title
    let
      serverKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)

    let
      serverRemotePeerInfo = server.switch.peerInfo.toRemotePeerInfo()
      serverPeerId = serverRemotePeerInfo.peerId
    await server.start()
    (await server.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"

    # When connecting to the server
    await client.connectToNodes(@[serverRemotePeerInfo])

    # Then the peer store should contain the peer but not the mounted protocol
    check:
      clientPeerStore.peerExists(serverPeerId)
      clientPeerStore.getPeer(serverPeerId).protocols == DEFAULT_PRE_START_PROTOCOLS

    # Cleanup
    await server.stop()

  asyncTest "info-protocol-start":
    # Given a server that is initialised in the order defined in the title
    let
      serverKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)

    let
      serverRemotePeerInfo = server.switch.peerInfo.toRemotePeerInfo()
      serverPeerId = serverRemotePeerInfo.peerId
    (await server.mountRelay()).isOkOr:
      assert false, "Failed to mount relay"
    await server.start()

    # When connecting to the server
    await client.connectToNodes(@[serverRemotePeerInfo])

    # Then the peer store should contain the peer but not the mounted protocol
    check:
      clientPeerStore.peerExists(serverPeerId)
      clientPeerStore.getPeer(serverPeerId).protocols == DEFAULT_PRE_START_PROTOCOLS

    # Cleanup
    await server.stop()

proc shardZero(): seq[uint16] {.gcsafe, raises: [].} =
  return @[DefaultShardId]

type MetadataPeer = ref object
  ## A switch that has Waku metadata and records which connection each request uses.
  ## The local address of a stream identifies its connection.
  switch: Switch
  metadataOn: seq[Opt[MultiAddress]]
  identifyOn: seq[Opt[MultiAddress]]
  silentOn: Opt[MultiAddress] ## The connection that gets no answer.
  closesSecond: bool ## The second connection closes when a metadata request arrives.

proc start(
    T: type MetadataPeer, address = Opt.none(MultiAddress)
): Future[MetadataPeer] {.async.} =
  let
    peer = MetadataPeer(switch: newTestSwitch(address = address))
    metadata = WakuMetadata.new(DefaultClusterId, shardZero)
    identify = peer.switch.peerStore.identify
    answerMetadata = metadata.handler
    answerIdentify = identify.handler

  metadata.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    peer.metadataOn.add(stream.localAddr)
    if peer.silentOn.isSome() and stream.localAddr == peer.silentOn:
      await stream.join()
    elif peer.closesSecond and peer.metadataOn.len == 2:
      await stream.getUnderlying().close()
    else:
      await answerMetadata(stream, proto)
  identify.handler = proc(
      stream: Stream, proto: string
  ) {.async: (raises: [CancelledError]).} =
    peer.identifyOn.add(stream.localAddr)
    if peer.silentOn.isSome() and stream.localAddr == peer.silentOn:
      await stream.join()
    else:
      await answerIdentify(stream, proto)

  peer.switch.mount(metadata)
  await peer.switch.start()
  return peer

proc openConnection(peer: MetadataPeer, server: WakuNode) {.async.} =
  let info = server.switch.peerInfo
  await peer.switch.connect(info.peerId, info.listenAddrs, reuseConnection = false)

proc startMetadataServer(): Future[WakuNode] {.async.} =
  let server =
    newTestWakuNode(generateSecp256k1Key(), listenIp, listenPort, quicEnabled = false)
  server.mountMetadata(DefaultClusterId, shardZero()).expect("metadata mounted")
  server.peerManager.connProbeTimeout = chronos.milliseconds(200)
  await server.start()
  return server

procSuite "Dual Connections":
  asyncTest "a second connection of a peer replaces a first one that is dead":
    let server = await startMetadataServer()
    let peer = await MetadataPeer.start()
    defer:
      await allFutures(server.stop(), peer.switch.stop())

    await peer.openConnection(server)
    checkUntilTimeout:
      peer.metadataOn.len == 1
    peer.silentOn = peer.metadataOn[0]

    await peer.openConnection(server)
    checkUntilTimeout:
      peer.metadataOn.len == 2
      server.switch.connManager.connCount(peer.switch.peerInfo.peerId) == 1
    check peer.metadataOn[1] != peer.silentOn

  asyncTest "an open store request does not keep a direct connection that is dead":
    let server = await startMetadataServer()
    let peer = await MetadataPeer.start()
    defer:
      await allFutures(server.stop(), peer.switch.stop())
    let peerId = peer.switch.peerInfo.peerId

    await peer.openConnection(server)
    checkUntilTimeout:
      peer.metadataOn.len == 1
    peer.silentOn = peer.metadataOn[0]
    server.peerManager.addActiveStoreRequest(peerId)

    await peer.openConnection(server)
    checkUntilTimeout:
      peer.metadataOn.len == 2
      server.switch.connManager.connCount(peerId) == 1

  asyncTest "a second connection of a peer leaves a first one that answers":
    let server = await startMetadataServer()
    let peer = await MetadataPeer.start()
    defer:
      await allFutures(server.stop(), peer.switch.stop())

    await peer.openConnection(server)
    await peer.openConnection(server)
    checkUntilTimeout:
      peer.identifyOn.count(peer.identifyOn[0]) == 2

    # The server closes a silent connection after the probe time.
    await sleepAsync(server.peerManager.connProbeTimeout * 2)
    check server.switch.connManager.connCount(peer.switch.peerInfo.peerId) == 2

  asyncTest "a check of the older connection keeps the address of the last dial":
    let server = await startMetadataServer()
    let anyHost = MultiAddress.init("/ip4/0.0.0.0/tcp/0").get()
    let peer = await MetadataPeer.start(address = Opt.some(anyHost))
    defer:
      await allFutures(server.stop(), peer.switch.stop())
    let peerInfo = peer.switch.peerInfo
    let port = peerInfo.listenAddrs[0][1].get()
    let first = MultiAddress.init("/ip4/127.0.0.1").get() & port
    let last = MultiAddress.init("/ip4/127.0.0.2").get() & port

    for address in [first, last]:
      await server.switch.connect(peerInfo.peerId, @[address], reuseConnection = false)
    checkUntilTimeout:
      peer.identifyOn.count(Opt.some(first)) == 2

    # The answer comes after the request.
    await sleepAsync(server.peerManager.connProbeTimeout)
    check server.switch.peerStore[LastSeenOutboundBook][peerInfo.peerId] ==
      Opt.some(last)

  asyncTest "a second connection of a peer that closes at once leaves the first one":
    let server = await startMetadataServer()
    let peer = await MetadataPeer.start()
    defer:
      await allFutures(server.stop(), peer.switch.stop())
    let peerId = peer.switch.peerInfo.peerId

    await peer.openConnection(server)
    checkUntilTimeout:
      peer.metadataOn.len == 1
    # An AutoNAT server closes its dial-back connection in the same way.
    peer.closesSecond = true

    await peer.openConnection(server)
    checkUntilTimeout:
      peer.metadataOn.len == 3
      server.switch.connManager.connCount(peerId) == 1
    check:
      peer.metadataOn[1] != peer.metadataOn[0]
      peer.metadataOn[2] == peer.metadataOn[0]
      server.switch.peerStore.peerExists(peerId)

  asyncTest "a silent first connection stays when the second one closes at once":
    let server = await startMetadataServer()
    let peer = await MetadataPeer.start()
    defer:
      await allFutures(server.stop(), peer.switch.stop())

    await peer.openConnection(server)
    checkUntilTimeout:
      peer.metadataOn.len == 1
    peer.silentOn = peer.metadataOn[0]
    peer.closesSecond = true

    await peer.openConnection(server)
    checkUntilTimeout:
      peer.identifyOn.count(peer.silentOn) == 2

    # The server closes a silent connection after the probe time.
    await sleepAsync(server.peerManager.connProbeTimeout * 2)
    check server.switch.connManager.connCount(peer.switch.peerInfo.peerId) == 1

  asyncTest "stopping peer manager while a dead connection probe runs does not crash":
    privateAccess(PeerManager)
    let server = await startMetadataServer()
    server.peerManager.connProbeTimeout = chronos.seconds(30)
    let peer = await MetadataPeer.start()
    defer:
      await allFutures(server.stop(), peer.switch.stop())
    let peerId = peer.switch.peerInfo.peerId

    await peer.openConnection(server)
    checkUntilTimeout:
      peer.metadataOn.len == 1
    peer.silentOn = peer.metadataOn[0]

    await peer.openConnection(server)
    checkUntilTimeout:
      peerId in server.peerManager.connProbes

    server.peerManager.stop()
    await sleepAsync(chronos.milliseconds(50))
    check server.peerManager.connProbes.len == 0

  asyncTest "inbound headroom rejects excess newcomers and second inbound conns without evicting established peers":
    const inboundLimit = 16
    var joinedPeers: seq[PeerId]
    let node = newTestWakuNode(
      generateSecp256k1Key(),
      listenIp,
      listenPort,
      quicEnabled = true,
      maxConnections = 20,
    )
    node.peerManager.colocationLimit = inboundLimit
    node.peerManager.onConnectionChange = proc(
        peerId: PeerId, event: PeerEventKind
    ): Future[void] {.async, gcsafe.} =
      if event == PeerEventKind.Joined:
        joinedPeers.add(peerId)
    await node.start()
    defer:
      node.peerManager.onConnectionChange = nil
      await node.stop()
    let
      nodeId = node.switch.peerInfo.peerId
      nodeAddrs = node.switch.peerInfo.listenAddrs
      nodeQuicAddrs = nodeAddrs.filterIt(it.hasProtocol("quic-v1"))
    check nodeQuicAddrs.len > 0

    var peers: seq[Switch]
    for _ in 0 ..< inboundLimit:
      let p = newTestSwitch()
      await p.start()
      peers.add(p)
    let
      extraTcp = newTestSwitch()
      extraQuic = newTestWakuNode(
        generateSecp256k1Key(), listenIp, listenPort, quicEnabled = true
      )
      outboundTarget = newTestSwitch()
    await allFutures(extraTcp.start(), extraQuic.start(), outboundTarget.start())
    defer:
      var stops: seq[Future[void]]
      for p in peers:
        stops.add(p.stop())
      stops.add(extraTcp.stop())
      stops.add(extraQuic.stop())
      stops.add(outboundTarget.stop())
      await allFutures(stops)

    for p in peers:
      await p.connect(nodeId, nodeAddrs)
    checkUntilTimeout:
      peers.allIt(node.switch.isConnected(it.peerInfo.peerId)) and
        peers.allIt(node.switch.peerStore.peerExists(it.peerInfo.peerId)) and
        joinedPeers.len == inboundLimit

    let outboundId = outboundTarget.peerInfo.peerId
    node.switch.peerStore[AddressBook][outboundId] = outboundTarget.peerInfo.listenAddrs
    node.switch.peerStore.cleanup(outboundId)
    node.switch.peerStore.setCapacity(2)

    for isQuic in [false, true]:
      let extraId =
        if isQuic: extraQuic.switch.peerInfo.peerId else: extraTcp.peerInfo.peerId
      try:
        if isQuic:
          await extraQuic.switch.connect(nodeId, nodeQuicAddrs)
        else:
          await extraTcp.connect(nodeId, nodeAddrs)
      except DialFailedError:
        discard
      checkUntilTimeout:
        not node.switch.isConnected(extraId)
      check:
        extraId notin joinedPeers
        not node.switch.peerStore.peerExists(extraId)
        node.switch.peerStore.peerExists(outboundId)
        peers.allIt(node.switch.isConnected(it.peerInfo.peerId))
        peers.allIt(node.switch.peerStore.peerExists(it.peerInfo.peerId))

    let extraTcpId = extraTcp.peerInfo.peerId
    node.switch.peerStore[AddressBook][extraTcpId] = extraTcp.peerInfo.listenAddrs
    try:
      await extraTcp.connect(nodeId, nodeAddrs)
    except DialFailedError:
      discard
    checkUntilTimeout:
      not node.switch.isConnected(extraTcpId)
    check node.switch.peerStore.peerExists(extraTcpId)
    node.switch.peerStore.setCapacity(100)

    try:
      await peers[0].connect(nodeId, nodeAddrs, reuseConnection = false)
    except DialFailedError:
      discard
    checkUntilTimeout:
      node.switch.connManager.connCount(peers[0].peerInfo.peerId) == 1
    check peers.allIt(node.switch.isConnected(it.peerInfo.peerId))

    node.peerManager.colocationLimit = inboundLimit + 1
    await node.switch.connect(
      outboundTarget.peerInfo.peerId, outboundTarget.peerInfo.listenAddrs
    )
    check node.switch.isConnected(outboundTarget.peerInfo.peerId)

    # An outbound peer dialing back (AutoNAT) is admitted even at inboundLimit.
    await outboundTarget.connect(nodeId, nodeAddrs, reuseConnection = false)
    checkUntilTimeout:
      node.switch.connManager.connCount(outboundTarget.peerInfo.peerId) == 2

  asyncTest "active Store requests on one IP cannot bypass colocationLimit":
    let node =
      newTestWakuNode(generateSecp256k1Key(), listenIp, listenPort, quicEnabled = false)
    node.peerManager.colocationLimit = 1
    await node.start()
    defer:
      await node.stop()
    let
      peerA = newTestSwitch()
      peerB = newTestSwitch()
    await allFutures(peerA.start(), peerB.start())
    defer:
      await allFutures(peerA.stop(), peerB.stop())
    let
      nodeId = node.switch.peerInfo.peerId
      nodeAddrs = node.switch.peerInfo.listenAddrs

    await peerA.connect(nodeId, nodeAddrs)
    checkUntilTimeout:
      node.switch.isConnected(peerA.peerInfo.peerId)
    node.peerManager.addActiveStoreRequest(peerA.peerInfo.peerId)
    node.peerManager.addActiveStoreRequest(peerB.peerInfo.peerId)

    try:
      await peerB.connect(nodeId, nodeAddrs)
    except DialFailedError:
      discard
    checkUntilTimeout:
      not node.switch.isConnected(peerB.peerInfo.peerId)
    check node.switch.isConnected(peerA.peerInfo.peerId)

  asyncTest "dual connections to one peer are deduplicated and reconcile ip colocation":
    let
      serverKey = generateSecp256k1Key()
      server = newTestWakuNode(serverKey, listenIp, listenPort)
    await server.start()
    defer:
      await server.stop()

    let
      peerA = newTestWakuNode(generateSecp256k1Key(), listenIp, listenPort)
      peerB = newTestWakuNode(generateSecp256k1Key(), listenIp, listenPort)
    await allFutures(peerA.start(), peerB.start())
    defer:
      await allFutures(peerA.stop(), peerB.stop())

    # Track Identified events so both dual connections identify before ipTable clear.
    let peerAPid = peerA.switch.peerInfo.peerId
    var identifiedCount = 0
    let onId: PeerEventHandler = proc(
        peerId: PeerId, event: PeerEvent
    ) {.async: (raises: [CancelledError]).} =
      if peerId == peerAPid:
        identifiedCount.inc()
    server.switch.connManager.addPeerEventHandler(onId, PeerEventKind.Identified)
    defer:
      server.switch.connManager.removePeerEventHandler(onId, PeerEventKind.Identified)

    # Open two connections from peerA to server to exercise MaxConnectionsPerPeer = 2.
    await peerA.switch.connect(
      server.switch.peerInfo.peerId, server.switch.peerInfo.listenAddrs
    )
    await peerA.switch.connect(
      server.switch.peerInfo.peerId,
      server.switch.peerInfo.listenAddrs,
      reuseConnection = false,
    )
    checkUntilTimeout:
      server.switch.connManager.connCount(peerAPid) == 2
      identifiedCount >= 2

    let (inPeers, outPeers) = server.peerManager.connectedPeers()
    check:
      inPeers == @[peerAPid]
      outPeers.len == 0

    # Simulate a peer that joined without an observed IP and gained one on Identified.
    server.peerManager.ipTable.clear()
    server.peerManager.colocationLimit = 1
    await peerB.switch.connect(
      server.switch.peerInfo.peerId, server.switch.peerInfo.listenAddrs
    )
    checkUntilTimeout:
      server.peerManager.ipTable.len == 1
    await server.switch.connManager.triggerPeerEvents(
      peerAPid, PeerEvent(kind: PeerEventKind.Identified, initiator: false)
    )
    checkUntilTimeout:
      not server.switch.isConnected(peerB.switch.peerInfo.peerId)

    # Closing one of two connections reconciles a stale recorded IP onto the live one.
    server.peerManager.colocationLimit = 0
    server.peerManager.ipTable.clear()
    server.peerManager.ipTable["198.51.100.9"] = @[peerAPid]
    let conns = server.switch.connManager.getConnections(peerAPid).valueOr(@[])
    check conns.len == 2
    await conns[0].connection.close()
    checkUntilTimeout:
      "198.51.100.9" notin server.peerManager.ipTable
      server.peerManager.ipTable.len == 1

  asyncTest "the API lists a peer with an inbound and an outbound connection once":
    let waku = (await Waku.new(defaultTestKernelConf())).expect("Waku.new")
    (await waku.start()).expect("Waku.start")
    let peer = newTestSwitch()
    await peer.start()
    defer:
      (await waku.stop()).expect("Waku.stop")
      await peer.stop()

    let (node, peerId) = (waku.node.switch, peer.peerInfo.peerId)
    await node.connect(peerId, peer.peerInfo.addrs, reuseConnection = false)
    await peer.connect(
      node.peerInfo.peerId, node.peerInfo.listenAddrs, reuseConnection = false
    )
    checkUntilTimeout:
      waku.node.peerManager.connectedPeers() == (@[peerId], @[peerId])

    let peerIds = await waku.connectedPeers()

    check peerIds.get(@[]) == @[$peerId]

  asyncTest "an open circuit relay hop stream spares a peer from idle pruning":
    let (server, client) = (newRelayStubSwitch(), newRelayStubSwitch())
    server.mount(Relay.new())
    let pm = PeerManager.new(server)
    pm.idleConnTimeout = ZeroDuration
    await allFutures(server.start(), client.start())
    defer:
      await allFutures(server.stop(), client.stop())

    let clientId = client.peerInfo.peerId
    let hopStream =
      await client.dial(server.peerInfo.peerId, server.peerInfo.addrs, RelayV2HopCodec)
    checkUntilTimeout:
      WakuRelayCodec in server.peerStore[ProtoBook][clientId]
      pm.connectedSince(clientId).isSome()
      pm.hasStreamOtherThan(clientId, WakuRelayCodec)

    await pm.pruneIdleConns(WakuRelayCodec)
    check server.isConnected(clientId)

    await hopStream.close()
    checkUntilTimeout:
      not pm.hasStreamOtherThan(clientId, WakuRelayCodec)
    await pm.pruneIdleConns(WakuRelayCodec)
    checkUntilTimeout:
      not server.isConnected(clientId)

suite "Cross Dialed Relay Peers":
  var
    node {.threadvar.}: Switch
    crossDialed {.threadvar.}: Switch
    other {.threadvar.}: Switch
    pm {.threadvar.}: PeerManager

  asyncSetup:
    node = newRelayStubSwitch()
    crossDialed = newRelayStubSwitch()
    other = newRelayStubSwitch()
    pm = PeerManager.new(node, WakuMetadata.new(DefaultClusterId, shardZero))
    pm.setShardGetter(shardZero)
    await allFutures(node.start(), crossDialed.start(), other.start())

    await crossDialed.openRelayStream(node)
    await node.openRelayStream(crossDialed)
    let crossDialedId = crossDialed.peerInfo.peerId
    checkUntilTimeout:
      pm.connectedPeers(WakuRelayCodec) == (@[crossDialedId], @[crossDialedId])
      pm.connectedSince(crossDialedId).isSome()

  asyncTeardown:
    await allFutures(node.stop(), crossDialed.stop(), other.stop())

  asyncTest "a cross dialed peer takes one slot under the relay peer limit":
    pm.maxRelayPeers = 2
    pm.addPeer(other.peerInfo.toRemotePeerInfo())

    await pm.connectToRelayPeers()

    check node.isConnected(other.peerInfo.peerId)

  proc addShardedPeer(peer: Switch) =
    ## Adds a peer whose ENR has the relay capability and the shard of the node.
    let candidate = peer.peerInfo.toRemotePeerInfo()
    candidate.enr = Opt.some(
      newTestEnrRecord(
        privKey = generateSecp256k1Key(),
        extIp = "127.0.0.1",
        tcpPort = 0,
        udpPort = 0,
        indices = @[0'u64, 0, 1, 0, 0],
        flags = Opt.some(CapabilitiesBitfield.init(@[Capabilities.Relay])),
      )
    )
    pm.addPeer(candidate)

  asyncTest "a cross dialed peer takes one slot under the sharded relay peer limit":
    pm.maxRelayPeers = 2
    addShardedPeer(other)

    await pm.manageRelayPeers()

    check node.isConnected(other.peerInfo.peerId)

  asyncTest "a cross dialed peer takes one slot when a second batch of dials starts":
    privateAccess(PeerManager)
    # A batch has a maximum of ten dials, so the last peer waits for the second one.
    let peers = newSeqWith(11, newRelayStubSwitch())
    await allFutures(peers.mapIt(it.start()))
    defer:
      await allFutures(peers.mapIt(it.stop()))
    # GossipSub opens a relay stream to each new peer.
    let openStream = proc(
        peerId: PeerId, event: PeerEvent
    ) {.async: (raises: [CancelledError]).} =
      try:
        discard await node.dial(peerId, WakuRelayCodec)
      except DialFailedError:
        discard
    node.addPeerEventHandler(openStream, PeerEventKind.Identified)
    # All these peers have the same IP address.
    pm.colocationLimit = 0
    pm.outRelayPeersTarget = peers.len + 1
    pm.maxRelayPeers = peers.len + 1
    for peer in peers:
      addShardedPeer(peer)

    await pm.manageRelayPeers()

    check peers.countIt(node.isConnected(it.peerInfo.peerId)) == peers.len

  asyncTest "a new peer joins before the IP colocation limit drops an older one":
    pm.colocationLimit = 1
    var events: seq[(PeerId, PeerEventKind)]
    pm.onConnectionChange = proc(
        peerId: PeerId, event: PeerEventKind
    ): Future[void] {.async, gcsafe.} =
      events.add((peerId, event))

    await other.connect(node.peerInfo.peerId, node.peerInfo.addrs)

    checkUntilTimeout:
      events.len == 2
    check events ==
      @[
        (other.peerInfo.peerId, PeerEventKind.Joined),
        (crossDialed.peerInfo.peerId, PeerEventKind.Left),
      ]

  asyncTest "disconnecting all peers drops a cross dialed peer":
    await pm.disconnectAllPeers()

    check not node.isConnected(crossDialed.peerInfo.peerId)

  asyncTest "a cross dialed peer counts once for its shard":
    node.peerStore.setShardInfo(crossDialed.peerInfo.peerId, shardZero())

    check pm.getPeersForShard(WakuRelayCodec, DefaultPubsubTopic) == 1

  asyncTest "inbound pruning spares a cross dialed peer":
    privateAccess(PeerManager)
    pm.inRelayPeersTarget = 0
    pm.evictionGrace = ZeroDuration
    await other.openRelayStream(node)
    checkUntilTimeout:
      pm.connectedPeers(WakuRelayCodec)[0].len == 2
      pm.connectedSince(other.peerInfo.peerId).isSome()

    await pm.connectToRelayPeers()

    checkUntilTimeout:
      not node.isConnected(other.peerInfo.peerId)
    check node.isConnected(crossDialed.peerInfo.peerId)

suite "Protected Circuit Relays":
  var
    node {.threadvar.}: Switch
    relay {.threadvar.}: Switch
    other {.threadvar.}: Switch
    pm {.threadvar.}: PeerManager
    relayId {.threadvar.}: PeerId
    otherId {.threadvar.}: PeerId

  asyncSetup:
    node = newRelayStubSwitch()
    relay = newRelayStubSwitch()
    other = newRelayStubSwitch()
    pm = PeerManager.new(node)
    relayId = relay.peerInfo.peerId
    otherId = other.peerInfo.peerId
    await allFutures(node.start(), relay.start(), other.start())
    pm.protect(relayId, CircuitRelayProtectionTag)

  asyncTeardown:
    await allFutures(node.stop(), relay.stop(), other.stop())

  asyncTest "the IP colocation limit closes the connection to a relay last":
    let newest = newRelayStubSwitch()
    await newest.start()
    defer:
      await newest.stop()
    pm.colocationLimit = 2

    await node.connect(relayId, relay.peerInfo.addrs)
    await node.connect(otherId, other.peerInfo.addrs)
    await node.connect(newest.peerInfo.peerId, newest.peerInfo.addrs)
    checkUntilTimeout:
      not node.isConnected(otherId)
    check:
      node.isConnected(relayId)
      node.isConnected(newest.peerInfo.peerId)

  asyncTest "the IP colocation limit applies to the relays too":
    pm.colocationLimit = 1
    pm.protect(otherId, CircuitRelayProtectionTag)

    await node.connect(relayId, relay.peerInfo.addrs)
    await node.connect(otherId, other.peerInfo.addrs)
    checkUntilTimeout:
      not node.isConnected(relayId)
    check node.isConnected(otherId)

  asyncTest "a peer that the IP colocation limit closes at once is not connected":
    pm.colocationLimit = 1
    var events: seq[PeerEventKind]
    pm.onConnectionChange = proc(
        peerId: PeerId, event: PeerEventKind
    ): Future[void] {.async, gcsafe.} =
      if peerId == otherId:
        events.add(event)

    await node.connect(relayId, relay.peerInfo.addrs)
    try:
      await other.connect(node.peerInfo.peerId, node.peerInfo.addrs)
    except DialFailedError:
      discard # The node can close the connection before the dial ends.

    checkUntilTimeout:
      events.len == 2
    check:
      events == @[PeerEventKind.Joined, PeerEventKind.Left]
      node.isConnected(relayId)
      not node.isConnected(otherId)
      not node.peerStore.isConnected(otherId)

  asyncTest "idle pruning spares a relay until its protection ends":
    pm.idleConnTimeout = ZeroDuration
    pm.protect(relayId, "another-tag")
    await node.connect(relayId, relay.peerInfo.addrs)
    await node.connect(otherId, other.peerInfo.addrs)
    checkUntilTimeout:
      [relayId, otherId].allIt(node.peerStore.hasPeer(it, WakuRelayCodec))
      [relayId, otherId].allIt(pm.connectedSince(it).isSome())

    await pm.pruneIdleConns(WakuRelayCodec)
    checkUntilTimeout:
      not node.isConnected(otherId)
    check node.isConnected(relayId)

    pm.unprotect(relayId, CircuitRelayProtectionTag)
    await pm.pruneIdleConns(WakuRelayCodec)
    checkUntilTimeout:
      not node.isConnected(relayId)

  asyncTest "inbound pruning spares a relay":
    privateAccess(PeerManager)
    pm.inRelayPeersTarget = 0
    pm.evictionGrace = ZeroDuration
    await relay.openRelayStream(node)
    await other.openRelayStream(node)
    checkUntilTimeout:
      pm.connectedPeers(WakuRelayCodec)[0].len == 2
      [relayId, otherId].allIt(pm.connectedSince(it).isSome())

    await pm.connectToRelayPeers()

    checkUntilTimeout:
      not node.isConnected(otherId)
    check node.isConnected(relayId)
