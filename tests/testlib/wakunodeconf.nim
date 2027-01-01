## Node configuration for tests. The shipped defaults suit a deployed node, not
## a test process: nodes in one process share the working directory, so storage
## stays in memory, and no test node should look for a real NAT gateway, so NAT
## discovery is off. Override the returned configuration for anything else.

import std/net, results
import
  logos_delivery/waku/persistency/persistency,
  apps/logos_delivery_node/[node_app_conf, logos_delivery_from_cli]

export node_app_conf, logos_delivery_from_cli

const TestClusterId* = 3'u16

proc defaultTestWakuNodeConf*(
    mode = LogosDeliveryMode.Core, numShards: uint16 = 1, rest = false
): NodeCliConf =
  var conf = defaultKernelConf().valueOr:
    raiseAssert error
  if mode == LogosDeliveryMode.Edge:
    conf.relay = false
    conf.filter = false
    conf.lightpush = false
  conf.discv5Discovery = Opt.some(true)
  conf.listenAddress = parseIpAddress("0.0.0.0")
  conf.tcpPort = Port(0)
  conf.discv5UdpPort = Port(0)
  conf.websocketPort = Port(0)
  conf.clusterId = Opt.some(TestClusterId)
  conf.numShardsInNetwork = numShards
  conf.nat = "none"
  conf.localStoragePath = InMemoryStoragePath
  conf.rest = rest
  conf.restAddress = parseIpAddress("127.0.0.1")
  conf.restPort = 0'u16 # bind to an ephemeral port
  return conf

proc testNodeConf*(kernel: NodeCliConf, messagingApi = true): NodeAppConf =
  ## The command-line config of a test node around `kernel`.
  return NodeAppConf(messagingApi: messagingApi, kernel: kernel)

proc defaultTestNodeConf*(
    mode = LogosDeliveryMode.Core,
    numShards: uint16 = 1,
    messagingApi = true,
    rest = false,
): NodeAppConf =
  ## The command-line config of a test node.
  return testNodeConf(defaultTestWakuNodeConf(mode, numShards, rest), messagingApi)
