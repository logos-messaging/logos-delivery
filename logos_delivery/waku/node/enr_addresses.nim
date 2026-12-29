{.push raises: [].}

## The address fields of the node's ENR.
##
## `ip`, `tcp` and `udp` name one host, decided from the current facts:
## the host discv5 learned from its peers, else the first announced IPv4
## TCP endpoint, else the configured baseline. Placeholders never enter.

import std/[net, sequtils]
import results, chronicles
import eth/common/keys, eth/p2p/discoveryv5/enr
import libp2p/[multiaddress, peerinfo, wire], libp2p/crypto/crypto
import ../net/net_config, ../waku_enr

logScope:
  topics = "waku enr"

type
  DiscoveryEndpoint* = tuple[ip: IpAddress, udp: Port]
  EnrBaseline* = tuple[ip: Opt[IpAddress], tcp: Opt[Port]]
  Scalars = tuple[ip: Opt[IpAddress], tcp: Opt[Port], udp: Opt[Port]]
  TcpEndpoint = tuple[ip: IpAddress, tcp: Port]

const ScalarKeys = ["id", "secp256k1", "ip", "ip6", "tcp", "tcp6", "udp", "udp6"]

const MaxEnrSize* = 300 # EIP-778 limits the RLP-encoded ENR to 300 bytes.

const Discv5SeedMaxSize* = MaxEnrSize - 8
  # Leave up to 7 bytes for the UDP field and 1 for the sequence bump.

proc tcpEndpoints(addrs: openArray[MultiAddress]): seq[TcpEndpoint] =
  ## IPv4 only: nim-eth writes an IPv6 host as `ip6` but its port as `tcp`,
  ## next to whatever `ip` the record has. IPv6 travels in the field instead.
  var endpoints: seq[TcpEndpoint]
  for ma in addrs:
    if ma.isCircuitRelayMA() or not ma.isP2pTcpAddress() or not ma.isConcreteEndpoint():
      continue
    let ip = ma.getIp().valueOr:
      continue
    if ip.family != IpAddressFamily.IPv4:
      continue
    let address = initTAddress(ma).valueOr:
      continue
    endpoints.add((ip: ip, tcp: address.port))
  return endpoints

proc toEnrKey(key: crypto.PrivateKey): Result[keys.PrivateKey, string] =
  let bytes = key.getRawBytes().valueOr:
    return err("failed to read the node key: " & $error)
  let pk = keys.PrivateKey.fromRaw(bytes).valueOr:
    return err("failed to parse the node key: " & $error)
  return ok(pk)

proc rebuild(
    record: var enr.Record,
    pk: keys.PrivateKey,
    scalars: Scalars,
    fields: seq[FieldPair],
): Result[void, string] =
  ## Rebuilt, not updated: `Record.update` cannot remove a field, and an
  ## address that went away has to go away with it.
  if record.publicKey != pk.toPublicKey():
    return err("the node key does not match the record")
  if record.seqNum == high(uint64):
    return err("maximum ENR sequence number reached")
  let kept =
    record.pairs.filterIt(it[0] notin ScalarKeys and it[0] != MultiaddrEnrField)
  let rebuilt = enr.Record.init(
    record.seqNum + 1, pk, scalars.ip, scalars.tcp, scalars.udp, kept & fields
  ).valueOr:
    return err("failed to rebuild the record: " & $error)
  if rebuilt.raw.len > Discv5SeedMaxSize:
    return err("ENR exceeds the address update size limit")
  # The same content and sequence number give the same signature.
  let unchanged = enr.Record.init(
    record.seqNum, pk, scalars.ip, scalars.tcp, scalars.udp, kept & fields
  ).valueOr:
    return err("failed to compare the record: " & $error)
  if unchanged != record:
    record = rebuilt
  return ok()

proc writeAddresses(
    record: var enr.Record,
    pk: keys.PrivateKey,
    scalars: Scalars,
    addrs: openArray[MultiAddress],
    minimum: int,
): Result[void, string] =
  ## Writes entries of `addrs` in order, skipping any that do not fit.
  ## Fails when fewer than `minimum` of them fit.
  var
    selected: seq[MultiAddress]
    candidate = record
    wrote = false
  for address in addrs:
    var next = record
    let fields =
      @[toFieldPair(MultiaddrEnrField, encodeMultiaddrs(selected & @[address]))]
    if next.rebuild(pk, scalars, fields).isOk():
      selected.add(address)
      candidate = next
      wrote = true
  if selected.len < minimum:
    return err("the ENR has no room for the addresses")
  if wrote:
    record = candidate
    debug "ENR addresses updated", retained = selected.len, total = addrs.len
    return ok()
  let fields = @[toFieldPair(MultiaddrEnrField, encodeMultiaddrs(@[]))]
  return record.rebuild(pk, scalars, fields)

proc hasDialableAddress*(record: enr.Record): bool =
  let typed = record.toTyped().valueOr:
    return false
  if typed.ip().isSome() or typed.ip6().isSome():
    return true
  let announced = typed.multiaddrs().valueOr:
    return false
  return announced.len > 0

func directScalars(
    addrs: openArray[MultiAddress],
    baseline: EnrBaseline,
    learnedHost: Opt[IpAddress],
    udp: Opt[Port],
): Scalars =
  let endpoints = tcpEndpoints(addrs)
  if learnedHost.isSome():
    let onHost = endpoints.filterIt(it.ip == learnedHost.get())
    let tcp =
      if onHost.len > 0:
        Opt.some(onHost[0].tcp)
      else:
        baseline.tcp
    return (ip: learnedHost, tcp: tcp, udp: udp)
  if endpoints.len > 0:
    return (ip: Opt.some(endpoints[0].ip), tcp: Opt.some(endpoints[0].tcp), udp: udp)
  return (ip: baseline.ip, tcp: baseline.tcp, udp: udp)

proc updateEnrAddresses*(
    record: var enr.Record,
    key: crypto.PrivateKey,
    addrs: seq[MultiAddress],
    baseline: EnrBaseline,
    learned = Opt.none(DiscoveryEndpoint),
    preferRelayOnly = false,
): Result[void, string] =
  ## Write `addrs` into `record`: the multiaddrs field, and one endpoint in
  ## the scalars. A port is written only next to the host it belongs to.
  ## With `preferRelayOnly`, only relay routes are written, if one of them fits.
  ## An address can end with the peer ID of this node, which is not written.
  ## The key of the record already gives this ID, and `initTAddress` refuses it.
  let pk = ?key.toEnrKey()
  let typed = record.toTyped().valueOr:
    return err("failed to read the record: " & $error)
  let usable =
    addrs.mapIt(it.stripPeerId()).deduplicate().filterIt(it.isConcreteEndpoint())
  let relayed = usable.filterIt(it.isCircuitRelayMA())
  let direct = usable.filterIt(it.isDirectAddress())
  let learnedHost = learned.map(
    proc(endpoint: DiscoveryEndpoint): IpAddress =
      endpoint.ip
  )
  let udp =
    if learned.isSome():
      Opt.some(learned.get().udp)
    elif typed.udp.isSome():
      Opt.some(Port(typed.udp.get()))
    else:
      Opt.none(Port)

  # No `tcp`, because no peer can dial it.
  # The host that discv5 learned stays, because discv5 peers use it over UDP.
  let relayScalars: Scalars = (ip: learnedHost, tcp: Opt.none(Port), udp: udp)
  if preferRelayOnly and
      record.writeAddresses(pk, relayScalars, relayed, minimum = 1).isOk():
    return ok()

  # A route that does not fit alone must not displace the direct addresses.
  let sorted =
    if preferRelayOnly:
      direct
    else:
      relayed & direct
  let scalars = directScalars(direct, baseline, learnedHost, udp)
  if record.writeAddresses(pk, scalars, sorted, minimum = 0).isOk():
    return ok()
  # Even an empty multiaddrs field takes 12 bytes. Omit it if it won't fit.
  return record.rebuild(pk, scalars, @[])
