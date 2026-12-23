# Run a Messaging API node

A node started with `--messaging-api=true` runs the Messaging API. With `--rest=true`, it serves the API at `/messaging/v1`. A client sends a message with `POST /messaging/v1/messages`. Then it reads the events of the send, such as `propagated`, `sent` and `error`, as JSON from `GET /messaging/v1/events/send/{messageHash}`, about once per second. [REST API](../../api/rest-api.md#messaging-api) describes the API.

By default the node runs as a Core node. To run an Edge node, add `--relay=false --filter=false --lightpush=false`; store is already off and peer exchange on by default.

## Network

- Set a network preset (`--preset=twn`, `--preset=logos.dev`, `--preset=logos.test`, `--preset=status.prod` or `--preset=status.staging`), or set `--cluster-id` and `--num-shards-in-network`.

## Messaging API flags

| Flag | What it sets | Default |
|---|---|---|
| `--reliability` | Confirm each send with a Store node | off |
| `--anonymity-level` | Mix anonymity level: `None`, `Preferred` or `Required`. A level above `None` needs mix: set `--mix=true`, or leave `--mix` unset on a preset that runs mix (`logos.dev`, `logos.test`). Without mix the node is not created. | `None` |

On a Messaging API node, the `logos.dev` and `logos.test` presets mount mix at each anonymity level, `None` included. To turn mix off, set `--mix=false`. A level above `None` with `--mix=false` is an error.

By default, a mix path uses a mix node only at a public address. On a local simulation or a private network, set `--mix-allow-all-addresses` on each node.

To rotate the mix key on a timer, set `--mix-key-rotation` on every node of the network. Mix keys then come from discovery only.

## Store nodes

With `--reliability=true`, the `sent` event of a send confirms that a Store node has the message. Run Store nodes with `--store=true`.

- A Store node does not confirm its own sends, so give each sender another Store node as a peer.
- Without a Store peer, each send gets an `error` event about a minute after it goes out.

## Readiness

Before the first send, wait until the `connectionStatus` field of `GET /health` is `Connected` or `PartiallyConnected`.

## Service limits

All Edge clients of a service node share its lightpush limit, `lightpush:5/1s` by default. For many Edge nodes, raise it with `--rate-limit`, for example `--rate-limit=lightpush:100/1s` (100 messages per second). `--rate-limit` entries are merged over the defaults (`filter:100/1s`, `lightpush:5/1s`, `px:5/1s`), so protocols you do not name keep their default. A global entry without a protocol, e.g. `--rate-limit=100/1s`, instead applies to every protocol you do not name. A volume of 0, e.g. `lightpush:0/1s`, turns that limit off.

## Received messages

- The REST API keeps the newest `--rest-messaging-cache-capacity` received messages until a client reads them with `GET /messaging/v1/events/received`. Set it to more than the number of messages that the node receives between two reads.
