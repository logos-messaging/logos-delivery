# Configure circuit relay

A node behind a NAT or a firewall cannot accept connections from the Internet. A public node can relay connections to it with the libp2p circuit-relay v2 protocol.

* **Hop server**: the public node that relays connections. It serves the protocol `/libp2p/circuit/relay/0.2.0/hop`.
* **Reservation**: the permission from a hop server to get relayed connections through it. A node behind NAT asks for it.
* **Circuit**: one relayed connection between two peers.

## Common setups

### Public node

Set the public address of the node. The hop server then starts with the node, and no other flag is necessary.

For a fixed IP address:

```shell
logosdeliverynode --nat=extip:<public IP address>
```

For a domain name:

```shell
logosdeliverynode --dns4-domain-name=<domain name>
```

### Node behind NAT

A relay node, a service node or a Mix node needs no flag. The node must be connected to public nodes that run the hop server. When AutoNAT reports that the node is not reachable, the node gets a reservation on a maximum of two of these servers.

An Edge node that only sends requests opens all its connections itself, so it needs no reservation. To get reservations for such a node, set this flag:

```shell
logosdeliverynode --relay=false --filter=false --lightpush=false --circuit-relay-client=true
```

## Verify the setup

1. Find the log message `Reachability changed` (level `INFO`). Its field `now` is the result of AutoNAT, which is `Reachable` or `NotReachable`. The first result can take more than one minute.
2. On a public node, find the log message `Circuit-relay hop server enabled`. If the log has `Circuit-relay hop server stays off` one minute later, set the public address of the node.
3. On a node behind NAT, get the addresses of the node with `--rest=true`:

   ```shell
   curl -s http://localhost:8645/info | jq .listenAddresses
   ```

   While the node has a reservation, one or more of these addresses contain `/p2p-circuit`.
4. With `--metrics-server=true`, read these metrics:
   * `logos_delivery_node_reachability{reachability="Reachable"}` is `1` while the node is reachable.
   * `logos_delivery_circuit_relay_client_reservations` is the number of relays that this node has a reservation on.
   * `libp2p_relay_reservations_active` is the number of reservations that peers have on this node.
   * `logos_delivery_dcutr_punch_results_total` counts the results of the attempts to get a [direct connection](#direct-connections).

To examine a hop server from a different host, use [`wakucanary`](../../../apps/wakucanary/README.md) with `--protocol=circuit-relay`.

## Hop server

### When the hop server runs

The hop server runs on core nodes (`--relay=true`, Core mode) when `--circuit-relay-hop` is enabled (the default) and the node is publicly reachable:

* If the node has an explicit external endpoint (`--nat=extip:...`, `--dns4-domain-name`, or a non-relay `--ext-multiaddr`), the hop server starts with the node. It stays enabled when AutoNAT reports that the node is not reachable. The node then logs the notice `Configured external address reported unreachable by AutoNAT`, and a Mix node withdraws its Mix advert until AutoNAT reports that the node is reachable. If you see the notice, check your firewall and your port mapping. A healthy node with more than one public address can also log it, because AutoNAT v1 tests only the address that the outbound connections use.
* Otherwise, the hop server runs while AutoNAT reports that the node is reachable and the node announces a public IP address or a domain name. A node that announces only private addresses, for example `192.168.1.5`, does not run it, because a peer in a different network cannot use such a reservation. After one minute in this state, the node logs `Circuit-relay hop server stays off until this node announces a public address or a DNS name`.
* Edge nodes (`--relay=false`, Edge mode) never run the hop server.

A node with an explicit external endpoint does not wait for AutoNAT. It also announces its configured addresses when AutoNAT reports that they are not reachable. Thus, set the public address on each public node of a fleet.

### How AutoNAT tests a node

AutoNAT asks connected peers to dial the node back. Each node runs an AutoNAT v1 server and an AutoNAT v2 server, which answer these requests from its peers.

Each 30 seconds, a node asks peers that it dialed and that did not dial the node. It asks no peer while it has fewer than two free connections (three for AutoNAT v2). It uses the two versions of AutoNAT as follows:

* **AutoNAT v2** starts when two peers that support it are connected at public IP addresses. The peers on one public IPv4 address, or in one public IPv6 `/56` network, count as one peer. It asks up to three peers at the same time, and two of them must give the same answer. Thus, one peer cannot change the result.
* **AutoNAT v1** always runs. The node uses its result while AutoNAT v2 has none, and again when fewer than two peers with AutoNAT v2 stay connected. If AutoNAT v1 has no result at that time, the last result of AutoNAT v2 stays. AutoNAT v1 reports a result only when its last three answers are equal. While they are different, the last result stays. In each check, it takes a maximum of three answers, and one answer from each public IP address (for IPv6, from each `/56` network). If all the peers of the node are on one or two public IP addresses, the three answers come from more than one check. Then one IP address can cause the result. Thus, connect the node to peers on three or more public IP addresses.

After AutoNAT v2 confirms an address of the node, two checks in a row must fail before it reports the address as unreachable. One failed check does not stop the hop server.

Both AutoNAT v1 and AutoNAT v2 ignore a peer that the node dialed at a private IP address, for example a peer in the local network (LAN). Such a peer is on the same side of the NAT, so its answer can be false. Thus, a node that has only peers with private IP addresses gets no result. Both versions also ignore a peer that has a relayed connection to the node.

AutoNAT v1 also ignores a peer with a QUIC connection or with a TCP connection from the listen port of the node. So AutoNAT v1 needs peers that are connected over TCP to a public IP address. QUIC is enabled by default, and a node that has only QUIC connections gets no result from AutoNAT v1.

AutoNAT v2 tests each address separately. A QUIC connection excludes a peer only from the test of a QUIC address. A TCP connection from the listen port excludes a peer only from the test of a TCP address.

If you do not configure an external address, the node learns its public address from its peers. AutoNAT v2 tests this address only after at least four peers with different IP addresses report it.

A node that has outbound peers and no result 90 seconds after its start logs one notice, `AutoNAT has no result yet`. Until AutoNAT has a result, a node without an external endpoint does not run the hop server. To run the hop server, connect the node to more peers, or set its external endpoint.

### Hop server options

| Flag | Default | Description |
| --- | --- | --- |
| `--circuit-relay-hop` | `true` (Core) | Enable or disable the v2 hop server on reachable core nodes |
| `--circuit-relay-reservation-ttl` | `3600` (1 h) | Reservation lifetime in seconds (`90` to `86400`) |
| `--circuit-relay-limit-duration` | `120` (2 min) | Maximum lifetime of a circuit in seconds |
| `--circuit-relay-limit-data` | `262144` (256 KiB) | Maximum bytes forwarded in each direction during the life of a circuit |
| `--circuit-relay-max-circuits` | `128` | Maximum concurrent reservations. The open circuits of the peer that asks also count |
| `--circuit-relay-max-circuits-per-peer` | `16` | Maximum concurrent circuits of one peer. If `--circuit-relay-max-circuits` is less than `16`, the default is that value |

With the default options, a relay gives a maximum of 16 circuits to each peer. With the default `--max-connections` (`150`), approximately 50 peers can have a reservation before the node starts to close its other inbound relay peers. Refer to [Capacity](#capacity) before you change `--circuit-relay-max-circuits`.

To disable the hop server on a public core node:

```shell
logosdeliverynode --circuit-relay-hop=false
```

### Capacity

* By default, each node behind NAT gets a reservation on two relays. The hop servers of a network must thus accept two reservations for each of these nodes.
* A reservation ends when its peer disconnects. The relay thus needs one open connection for each reservation, and `--max-connections` (default `150`) also limits the reservations. If you increase `--circuit-relay-max-circuits`, also increase `--max-connections`.
* The node keeps the connection of a peer that has a reservation when it closes idle or excess relay peers.
* `--circuit-relay-max-circuits` limits both concurrent reservations and concurrent open circuits. The hop server also caps reservations at half of its inbound connection budget (60 at the default `--max-connections=150`) and refuses new reservations when fewer than four connection slots remain free. The relay checks the reservation limit on each reservation and on each renewal, so set `--circuit-relay-max-circuits` above the number of reservations that you expect.
* Each circuit uses one hop stream. The maximum number of open hop streams is two times `--circuit-relay-max-circuits`, or `64` if that is more.
* A peer that has a reservation and uses GossipSub is also an inbound relay peer. With the default `--relay-service-ratio`, the target for inbound relay peers is one third of `--max-connections` (`50` of `150`). When the peers with reservations fill this target, the node closes its other inbound relay peers. Thus, set `--max-connections` to more than three times the number of reservations that you expect.
* `--ip-colocation-limit` (default `5`) also applies to the peers that have a reservation. When more peers have the same IP address, the relay closes the oldest connections, and their reservations end. Increase this limit if many nodes share one public IP address.
* A circuit counts against `--circuit-relay-max-circuits-per-peer` for both of its peers.
* A node behind NAT accepts up to 32 open circuits from each of its relays, lowered to `128` divided by `--circuit-relay-max-relays` when more than four relays are configured. With the default `--circuit-relay-max-relays=2`, the maximum is 64 in total. With four or more relays, the total maximum is up to 128. A relay with the default options has a lower limit, which is 16 circuits for each peer.
* When a circuit reaches its duration or data limit, the relay resets it, and the peers must open a new one.

### Limits for relays that carry Mix traffic

A Mix Sphinx packet is 4608 bytes, and approximately 5 KiB on the wire with the framing and an optional RLN proof. With the default limits, a circuit carries approximately 50 packets in each direction. That is sufficient for short request and response exchanges (Lightpush, Store), but not for continuous Mix traffic.

A long subscription, for example a Filter subscription, ends when its circuit reaches a limit. The client must then connect and subscribe again. This does not occur when the two peers changed to a [direct connection](#direct-connections) before that.

On public core nodes that relay Mix traffic for nodes behind NAT, set higher limits:

```shell
logosdeliverynode \
  --max-connections=900 \
  --circuit-relay-limit-duration=600 \
  --circuit-relay-limit-data=2097152 \
  --circuit-relay-max-circuits=256 \
  --circuit-relay-max-circuits-per-peer=32
```

With 2 MiB (`2097152` bytes) in each direction, a circuit carries approximately 400 packets each way. With 900 connections, the target for inbound relay peers is 300, which is more than the 256 reservations. Make sure that the process can open more files than this number of connections (`ulimit -n`).

## Relay client

### When a node uses relays

A node with the relay client looks for relays when AutoNAT reports that the node is not reachable. It gets reservations on connected peers that run the hop server. When it loses a relay, it looks for a different one.

A relay gives its addresses with the reservation. The node uses only the addresses that contain the peer ID of this relay and no other relay. If the relay has a public IP address, the node uses only its public IP addresses and its domain names.

The default of `--circuit-relay-client` is different for each role:

* `true` for a node that serves relay, store, filter or lightpush. Other peers connect to this node.
* `true` for a node with `--mix`. Other nodes send the Mix replies to this node.
* `false` for all other nodes, for example an Edge node that only sends requests. Such a node opens all its connections itself.

A node with an explicit external endpoint does not use relays, also when AutoNAT reports that the node is not reachable.

### Relay client options

| Flag | Default | Description |
| --- | --- | --- |
| `--circuit-relay-client` | See above | Get reservations on relays when AutoNAT reports that the node is not reachable |
| `--circuit-relay-max-relays` | `2` | Maximum relays that the node has a reservation on at the same time |

### Published addresses

A node that is not reachable publishes only the routes over its relays, when it has a reservation. It does this in its ENR, in its Kademlia service records and in its Rendezvous record. Thus, other peers do not dial a direct address that does not work.

* The records have a maximum of two routes for each relay (up to four in total at the default `--circuit-relay-max-relays=2`), within a 512-byte limit. These limits do not apply to relay routes that you set with `--ext-multiaddr`.
* An ENR has a maximum of 300 bytes under EIP-778, and dynamic address updates cap the rebuilt record at 292 bytes to leave room for the UDP field and sequence bump. If there is not sufficient space for all the routes, the ENR packs the routes that fit in order. If there is no space for one route, the ENR keeps the direct addresses.
* An ENR with only relay routes has no `tcp` port. It has an `ip` only if discv5 found the external address of the node, which `--discv5-enr-auto-update` permits. That `ip` is for discv5 (UDP) only. A TCP connection to it does not work.
* `nim-libp2p` also publishes a Kademlia record under the peer ID of the node. After the node advertises itself, this is its service record, with the same addresses. Before that, and on a node that serves no protocol (for example an Edge node with `--mix`), the record has all the announced addresses. These can include direct addresses that do not work.
* A Kademlia registrar keeps a record until it expires. Thus, a lookup can return the old addresses of a node for up to 30 minutes after they change.

## Direct connections

Two peers that are connected over a relay can change to a direct connection with the libp2p DCUtR protocol (`/libp2p/dcutr`). The limits of the circuit do not apply to a direct connection, and the relay has less work.

The peer that accepted the relayed connection starts the change:

1. It dials the public IP addresses that it knows for the other peer. It never dials a domain name.
2. If that does not work, the two peers exchange addresses over the relay. Then they dial each other at the same time (a hole punch).

A node dials only globally routable IP addresses. With `--quic-support=false`, it dials no QUIC address. Both peers also send only globally routable IP addresses during DCUtR.

When the direct connection works, new requests use it, and the relayed connection closes after its open Store requests end. When the change does not work, the relayed connection stays.

A node behind NAT learns its public address from its peers. At least four of the peers with a direct connection must report the same IP address and port. Peers with the same IPv4 address, or in the same IPv6 `/56` network, count as one peer. Before that, the node has no address for a hole punch.

A hole punch over TCP needs connections that the node dialed from its listen port. The node uses that port only after AutoNAT reports that the node is not reachable. The connections from before that do not help. Until the node has enough new connections, its hole punches normally have the result `skipped`.

| Flag | Default | Description |
| --- | --- | --- |
| `--dcutr` | `true` | Enable or disable direct connection upgrades with DCUtR |

While AutoNAT reports that the node is not reachable and the node has no explicit external endpoint, a node with DCUtR opens its outbound TCP connections from its listen port. A hole punch needs that port. If the operating system refuses it, the dial fails, because the node does not try a free port. This can occur when the node dials an address immediately after a connection to it closed. With `--dcutr=false`, the operating system selects the port.

AutoNAT cannot test a TCP address with a peer that the node dialed from its listen port. So a node with `--quic-support=false` and `--dcutr=true` that is not reachable can keep this result, because AutoNAT has no peer that it can ask. The same can occur on a node with QUIC when fewer than two of its peers support AutoNAT v2. If you open a port in the router or the firewall for such a node, restart the node. AutoNAT then tests it again.

## Limits of relayed connections

* GossipSub sends messages continuously, so it quickly uses all the data of a circuit. Thus, a node does not dial relay routes to find GossipSub peers. For GossipSub, a node behind NAT needs direct connections: the connections that it opens itself, or the connections that DCUtR makes.
* DCUtR uses only public IP addresses. Two nodes behind the same NAT frequently cannot connect to their own public address, and then they stay on circuits.
* A public node with `--dns4-domain-name` announces only its domain name. Thus, its connection to a node behind NAT can stay on a circuit. To permit a direct connection, also announce the IP address of the node: `--ext-multiaddr=/ip4/<public IP address>/tcp/<port>`.

## Mix replies

A node that sends a request with Mix also sends the address for the replies. While AutoNAT reports that the node is not reachable, this address is a route over one of its relays.

* The node uses only relays on which it holds an active reservation, because a relay only delivers inbound STOP circuits for reserved peers. Configured routes over a reserved relay keep their operator order after the relay's dialed routes.
* Mix supports only IPv4 addresses with TCP or QUIC-v1. Without `--mix-allow-all-addresses`, non-public relay routes are dropped rather than placed into reply blocks. If a relay announces a domain name, the node uses the IPv4 address of its connection to that relay. If the relay has a TCP address, the node uses TCP, because a Mix node can run without QUIC.
* Mix supports only relays with a secp256k1 peer ID, which starts with `16Uiu2`. Each `logos-delivery` node has such an ID. A different libp2p relay can have an Ed25519 ID, which starts with `12D3KooW`. Mix cannot use that relay.
* While the node has no relay route, the replies go to a direct address and can fail. A node with the relay client then looks for a relay. If it has no relay route for one minute, it logs the warning `Mix has no relay route for its replies`. With `--circuit-relay-client=false`, the node logs this warning immediately. If you see it, enable the relay client, and connect the node to a public node that runs the hop server.
* If Mix can use none of the relay routes, the replies also go to a direct address and can fail. The node then immediately logs the warning `Mix cannot use a relay route for its replies`. If you see it, connect the node to a relay that has an IPv4 address with TCP or QUIC-v1 and a secp256k1 peer ID.
* The node logs each of these warnings one time. After Mix uses a relay route again, a new loss of the route can cause a new warning.
* The last Mix node of the reply route opens a circuit to the node. Thus, the limits of the relay also apply to the replies. See [Limits for relays that carry Mix traffic](#limits-for-relays-that-carry-mix-traffic).

## Privacy

* A relay sees which peers connect over it, when they connect, and how much data they send. It cannot read the data, because the two peers encrypt it.
* A peer that connects over a relay can find the public address of the node. DCUtR sends this address before the hole punch, so the peer has it also when the hole punch does not work. With `--dcutr=false`, the node does not use DCUtR on its relayed connections.
* `--dcutr=false` does not hide the public address of the node. Each peer that the node dials directly sees this address, for example a GossipSub peer or a relay.
* Identify also sends the addresses of a node to each connected peer.
* A public Mix node also runs the hop server by default. Thus, the relay of a node can also be a hop on the Mix paths of that node. The operator of the relay then sees more of the traffic. To keep the two functions on different nodes, set `--circuit-relay-hop=false` on the Mix nodes.
* For Mix replies, the relay sees the last Mix node of the reply route. It does not see the node that sends the reply.
* The last Mix node of a reply route is also a peer that connects over the relay. With DCUtR, it can find the public address of the node that gets the reply.

## Upgrade a network

Nodes of older releases can dial a relay route only if they are relay clients. Upgrade the nodes in this sequence:

1. Upgrade the public nodes. These nodes then run the hop server and can dial relay routes.
2. Upgrade the nodes behind NAT. These nodes then publish their relay routes.

In older releases, each node that is not a relay client runs the hop server. After the upgrade, an Edge node does not run it. A core node runs it only under the conditions in [When the hop server runs](#when-the-hop-server-runs). A peer that used such a node as its relay must use a different relay.

## Monitoring

`logos_delivery_node_reachability` is a gauge that shows the reachability that the node uses. It has the label `reachability` (`Unknown`, `NotReachable` or `Reachable`). The value is `1` for the present reachability, and `0` for the others.

The Grafana dashboards of this project show `libp2p_autonat_reachability_confidence`. This gauge has only the result of AutoNAT v1, which can be different from the reachability that the node uses.

`nim-libp2p` exports these Prometheus metrics for the hop server:

| Metric | Type | Description |
| --- | --- | --- |
| `libp2p_relay_reservations_active` | gauge | Reservations that peers have now |
| `libp2p_relay_reservation_attempts_total` | counter | Reservation requests, by `result` |
| `libp2p_relay_circuits_active` | gauge | Circuits that are open now |
| `libp2p_relay_connections_total` | counter | Circuit requests, by `result` |
| `libp2p_relay_bytes_total` | counter | Bytes that the hop server forwarded, by `direction` |

A `result` of `limit` shows that the hop server refused a request because of its limits.

`logos-delivery` exports these Prometheus metrics for the relay client and for direct connections:

| Metric | Type | Description |
| --- | --- | --- |
| `logos_delivery_circuit_relay_client_reservations` | gauge | Relays that this node has a reservation on now |
| `logos_delivery_dcutr_punch_attempts_total` | counter | Attempts to get a direct connection, by `role` and `method` |
| `logos_delivery_dcutr_punch_results_total` | counter | Results of these attempts, by `role`, `method` and `result` |

* `role`: `initiator` or `receiver`.
* `method`: `direct` for a dial, `dcutr` for a hole punch.
* `result`: `ok`, `failed` or `skipped`.

Only a hole punch can be `skipped`. This occurs when one of the two peers has no public address to dial. The debug log message `DCUtR attempt finished` gives the cause in its field `skipCause`. An attempt that the node cancels has no result, for example when the node stops.

The node does not show if the connection to a peer is relayed or direct. These counters are the only sign of it.

`nim-libp2p` logs these warnings for the relay client, with the topic `libp2p auto-relay`:

| Message | Meaning |
| --- | --- |
| `Relay reservation lifetime too short` | The relay gave a reservation of 60 seconds or less, and the node does not use it. |
| `Relay reservation task failed` | The node did not get or renew a reservation. For example, the relay accepts no more reservations, or it gave no address that the node can use. The node tries again after 5 seconds. |
| `Last usable relay reservation lost` | The node has no reservation on a relay. Other peers cannot connect to it until it gets a new reservation. |
