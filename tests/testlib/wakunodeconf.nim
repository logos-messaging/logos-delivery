## Node configuration for tests. The shipped defaults suit a deployed node, not
## a test process: nodes in one process share the working directory, so storage
## stays in memory, and no test node should look for a real NAT gateway, so NAT
## discovery is off. Override the returned configuration for anything else.

import std/net, results
import
  logos_delivery/api/conf/logos_delivery_conf_from_flat,
  logos_delivery/waku/persistency/persistency,
  tools/confutils/[node_app_conf, logos_delivery_from_cli]

export node_app_conf, logos_delivery_from_cli, logos_delivery_conf_from_flat

const TestClusterId* = 3'u16

proc defaultTestWakuNodeConf*(
    mode = LogosDeliveryMode.Core, numShards: uint16 = 1, rest = false
): FlatKernelConf =
  var conf = defaultApiFlatKernelConf().valueOr:
    raiseAssert error
  applyMode(conf, mode)
  applyModeFlags(conf, DefaultKernelModeFlags)
  conf.listenAddress = parseIpAddress("0.0.0.0")
  conf.tcpPort = Port(0)
  conf.discv5UdpPort = Port(0)
  conf.clusterId = Opt.some(TestClusterId)
  conf.numShardsInNetwork = numShards
  conf.nat = "none"
  conf.localStoragePath = InMemoryStoragePath
  conf.rest = rest
  conf.restAddress = parseIpAddress("127.0.0.1")
  conf.restPort = 0'u16 # bind to an ephemeral port
  return conf

proc testNodeConf*(kernel: FlatKernelConf, messagingApi = true): NodeAppConf =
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
