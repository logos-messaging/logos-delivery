import pytest
from src.env_vars import NODE_1
from src.steps.common import StepsCommon
from src.libs.common import to_base64
from src.node.waku_node import WakuNode
from src.node.wrappers_manager import WrapperManager
from src.node.wrapper_helpers import (
    SEND_REFUSED_NOT_CONNECTED,
    EventCollector,
    assert_event_invariants,
    assert_message_hash,
    assert_no_message_events,
    assert_send_refused,
    create_message_bindings,
    get_node_multiaddr,
    send_once_connected,
    wait_for_connected,
    wait_for_propagated,
    wait_for_sent,
    wait_for_error,
)
from src.test_data import DEFAULT_CLUSTER_ID
from tests.c_abi.conftest import build_node_config


PROPAGATED_TIMEOUT_S = 30.0
NO_SENT_OBSERVATION_S = 5.0
SENT_AFTER_STORE_TIMEOUT_S = 60.0
RECOVERY_TIMEOUT_S = 45.0
# A refused send gets no event; how long to watch for one.
NO_EVENT_OBSERVATION_S = 3.0

# Default-cluster shard-0 pubsub topic; used to subscribe the S11 docker store
# peer so it joins the same relay mesh as the wrapper nodes (wrapper config
# uses numShardsInNetwork=1 => shard 0).
STORE_PEER_PUBSUB_TOPIC = f"/waku/2/rs/{DEFAULT_CLUSTER_ID}/0"


class TestS11EdgeSenderLightpushAndStore(StepsCommon):
    """
    S11 — Edge sender with lightpush path and store validation.
    Edge sender has no local relay; it publishes via a wrapper lightpush peer
    and validates delivery via a docker store peer. Reliability enabled.
    Topology:
        [LightpushPeer] wrapper, relay=True, lightpush=True, store=False
        [StorePeer]     docker WakuNode, relay=true, store=true,
                        dials the lightpush peer via add_peers and subscribes
                        to the same shard-0 pubsub topic so it joins the
                        relay mesh and archives propagated messages.
        [Edge]          wrapper, mode="Edge",
                        entryNodes=[lightpush_peer],
                        storenode=store_peer,
                        reliabilityEnabled=True
    Expected: send() returns Ok(messageHash), Propagated arrives, then Sent
    (store validation succeeds), no Error.
    Purpose: edge-mode fully validated success path against a real docker
    store node (cross-implementation check).
    """

    @pytest.mark.docker_required
    def test_s11_edge_lightpush_with_store_validation(self):
        sender_collector = EventCollector()

        common = {
            "filter": False,
            "discv5Discovery": True,
            "numShardsInNetwork": 1,
        }

        lightpush_config = build_node_config(
            relay=True,
            lightpush=True,
            store=False,
            **common,
        )

        lightpush_result = WrapperManager.create_and_start(config=lightpush_config)
        assert lightpush_result.is_ok(), f"Failed to start lightpush peer: {lightpush_result.err()}"

        with lightpush_result.ok_value as lightpush_peer:
            lightpush_multiaddr = get_node_multiaddr(lightpush_peer)

            # Docker store peer — real nwaku node running as the store backend.
            # Dial the lightpush peer via add_peers and subscribe to the same
            # shard-0 pubsub topic so it joins the relay mesh and archives
            # messages propagated by the lightpush peer.
            store_peer = WakuNode(NODE_1, f"s11_store_{self.test_id}")
            store_peer.start(relay="true", store="true")
            self.add_node_peer(store_peer, [lightpush_multiaddr])
            store_peer.set_relay_subscriptions([STORE_PEER_PUBSUB_TOPIC])
            store_multiaddr = store_peer.get_multiaddr_with_id()

            edge_config = build_node_config(
                mode="Edge",
                relay=False,
                store=False,
                # assuming disc5v already happened
                entryNodes=[lightpush_multiaddr, store_multiaddr],
                reliabilityEnabled=True,
                **common,
            )

            edge_result = WrapperManager.create_and_start(
                config=edge_config,
                event_cb=sender_collector.event_callback,
            )
            assert edge_result.is_ok(), f"Failed to start edge sender: {edge_result.err()}"

            with edge_result.ok_value as edge_sender:
                message = create_message_bindings(
                    payload=to_base64("S11 edge lightpush + store test payload"),
                    contentTopic="/test/1/s11-edge-lightpush-store/proto",
                )

                send_result = send_once_connected(edge_sender, message)
                message_hash = assert_message_hash(send_result)

                propagated = wait_for_propagated(
                    collector=sender_collector,
                    message_hash=message_hash,
                    timeout_s=PROPAGATED_TIMEOUT_S,
                )
                assert propagated is not None, (
                    f"No message_propagated event within {PROPAGATED_TIMEOUT_S}s. " f"Collected events: {sender_collector.events}"
                )
                assert propagated["messageHash"] == message_hash

                sent = wait_for_sent(
                    collector=sender_collector,
                    message_hash=message_hash,
                    timeout_s=SENT_AFTER_STORE_TIMEOUT_S,
                )
                assert sent is not None, (
                    f"No message_sent event within {SENT_AFTER_STORE_TIMEOUT_S}s " f"after propagation. Collected events: {sender_collector.events}"
                )
                assert sent["messageHash"] == message_hash

                error = wait_for_error(sender_collector, message_hash, timeout_s=0)
                assert error is None, f"Unexpected message_error event: {error}"

                assert_event_invariants(sender_collector, message_hash)


class TestS16LightpushPeerAppearsLater(StepsCommon):
    """
    S16 — No delivery peers at T0, lightpush peer appears later.
    The edge starts with no peers and calls send(), which is refused with
    NotConnected. A lightpush peer then starts and dials the edge, and a relay
    peer joins it so it has somewhere to publish. Once the edge has a peer, a
    new send() is delivered.
    Topology:
        [Edge]          wrapper, mode="Edge", relay=False, no entry nodes.
        [LightpushPeer] wrapper, relay=True, lightpush=True, entryNodes=[edge].
        [RelayPeer]     wrapper, relay=True, entryNodes=[lightpush_peer].
    Expected: the first send() is refused with no event; the second returns
    Ok(messageHash), then Propagated.
    """

    def test_s16_lightpush_peer_appears_later(self):
        sender_collector = EventCollector()

        common = {
            "store": False,
            "filter": False,
            "discv5Discovery": False,
            "numShardsInNetwork": 1,
        }

        edge_config = build_node_config(mode="Edge", relay=False, **common)
        edge_result = WrapperManager.create_and_start(
            config=edge_config,
            event_cb=sender_collector.event_callback,
        )
        assert edge_result.is_ok(), f"Failed to start edge sender: {edge_result.err()}"

        with edge_result.ok_value as edge_sender:
            # send() is invoked while the edge has no peers.
            msg = create_message_bindings(
                payload=to_base64("S16 lightpush peer appears later"),
                contentTopic="/test/1/s16-late-lightpush/proto",
            )
            refused = edge_sender.send_message(message=msg)
            assert_send_refused(refused, SEND_REFUSED_NOT_CONNECTED)
            assert_no_message_events(sender_collector, NO_EVENT_OBSERVATION_S)

            # The lightpush peer appears.
            service_config = build_node_config(relay=True, lightpush=True, entryNodes=[get_node_multiaddr(edge_sender)], **common)
            service_result = WrapperManager.create_and_start(config=service_config)
            assert service_result.is_ok(), f"Failed to start lightpush peer: {service_result.err()}"

            with service_result.ok_value as service:
                relay_config = build_node_config(relay=True, lightpush=False, entryNodes=[get_node_multiaddr(service)], **common)
                relay_result = WrapperManager.create_and_start(config=relay_config)
                assert relay_result.is_ok(), f"Failed to start relay peer: {relay_result.err()}"

                with relay_result.ok_value:
                    send_result = send_once_connected(edge_sender, msg, timeout_s=RECOVERY_TIMEOUT_S)
                    message_hash = assert_message_hash(send_result)

                    propagated = wait_for_propagated(
                        collector=sender_collector,
                        message_hash=message_hash,
                        timeout_s=PROPAGATED_TIMEOUT_S,
                    )
                    assert propagated is not None, (
                        f"No message_propagated within {PROPAGATED_TIMEOUT_S}s "
                        f"after the lightpush peer joined. "
                        f"Collected events: {sender_collector.events}"
                    )
                    assert propagated["messageHash"] == message_hash

                    error = wait_for_error(sender_collector, message_hash, timeout_s=0)
                    assert error is None, f"Unexpected message_error after recovery: {error}"

                    assert_event_invariants(sender_collector, message_hash)


class TestS18StagedTopologyReformation(StepsCommon):
    """
    S18: relay absent at T0, lightpush absent at T0, both appear in stages.

    The sender has relay and lightpush enabled but starts fully isolated:
    no relay peers and no lightpush peers. send() before any peer exists is
    refused with NotConnected and gets no event. Peers then appear one stage
    at a time, and a send succeeds once the sender is connected again.

    Two orderings are covered, one per test method:
      - lightpush appears first, then relay.
      - relay appears first, then lightpush.

    Both prove the send service recovers from arbitrary staged topology
    reformation.

    Common topology per stage:
      [Sender]        relay=True, lightpush=True, isolated at T0.
      [LightpushPeer] relay=True, lightpush=True, entryNodes=[sender].
      [RelayPeer]     relay=True, entryNodes=[sender].
    """

    # Common config shared by the sender and both staged peers.
    _COMMON = {
        "relay": True,
        "lightpush": True,
        "store": False,
        "filter": False,
        "discv5Discovery": False,
        "numShardsInNetwork": 1,
    }

    def test_s18_lightpush_first_then_relay(self, node_config):
        """Sender isolated at T0; lightpush peer appears, then relay peer."""
        sender_collector = EventCollector()

        node_config.update(self._COMMON)

        sender_result = WrapperManager.create_and_start(
            config=node_config,
            event_cb=sender_collector.event_callback,
        )
        assert sender_result.is_ok(), f"Failed to start sender: {sender_result.err()}"

        with sender_result.ok_value as sender:
            # send() before any peer exists is refused, and the message gets no event.
            message = create_message_bindings(
                payload=to_base64("S18 lightpush-first staged recovery"),
                contentTopic="/test/1/s18-lightpush-first/proto",
            )
            refused = sender.send_message(message=message)
            assert_send_refused(refused, SEND_REFUSED_NOT_CONNECTED)
            assert_no_message_events(sender_collector, NO_EVENT_OBSERVATION_S)

            # Stage 1: lightpush peer appears.
            lightpush_config = {
                **node_config,
                "entryNodes": [get_node_multiaddr(sender)],
            }
            lightpush_result = WrapperManager.create_and_start(config=lightpush_config)
            assert lightpush_result.is_ok(), f"Failed to start lightpush peer: {lightpush_result.err()}"

            with lightpush_result.ok_value:
                # Stage 2: relay peer appears.
                relay_config = {
                    **node_config,
                    "lightpush": False,
                    "entryNodes": [get_node_multiaddr(sender)],
                }
                relay_result = WrapperManager.create_and_start(config=relay_config)
                assert relay_result.is_ok(), f"Failed to start relay peer: {relay_result.err()}"

                with relay_result.ok_value:
                    assert wait_for_connected(sender_collector, timeout_s=RECOVERY_TIMEOUT_S) is not None, (
                        f"Sender did not reach Connected/PartiallyConnected after peers appeared in stages. "
                        f"Collected events: {sender_collector.events}"
                    )

                    # The message must succeed once any valid path is available.
                    send_result = sender.send_message(message=message)
                    message_hash = assert_message_hash(send_result)

                    propagated = wait_for_propagated(
                        collector=sender_collector,
                        message_hash=message_hash,
                        timeout_s=PROPAGATED_TIMEOUT_S,
                    )
                    assert propagated is not None, (
                        f"No message_propagated within {PROPAGATED_TIMEOUT_S}s "
                        f"after peers appeared in stages. "
                        f"Collected events: {sender_collector.events}"
                    )
                    assert propagated["messageHash"] == message_hash

                    error = wait_for_error(sender_collector, message_hash, timeout_s=0)
                    assert error is None, f"Unexpected message_error after staged recovery: {error}"

                    assert_event_invariants(sender_collector, message_hash)

    def test_s18_relay_first_then_lightpush(self, node_config):
        """Sender isolated at T0; relay peer appears, then lightpush peer."""
        sender_collector = EventCollector()

        node_config.update(self._COMMON)

        sender_result = WrapperManager.create_and_start(
            config=node_config,
            event_cb=sender_collector.event_callback,
        )
        assert sender_result.is_ok(), f"Failed to start sender: {sender_result.err()}"

        with sender_result.ok_value as sender:
            # send() before any peer exists is refused, and the message gets no event.
            message = create_message_bindings(
                payload=to_base64("S18 relay-first staged recovery"),
                contentTopic="/test/1/s18-relay-first/proto",
            )
            refused = sender.send_message(message=message)
            assert_send_refused(refused, SEND_REFUSED_NOT_CONNECTED)
            assert_no_message_events(sender_collector, NO_EVENT_OBSERVATION_S)

            # Stage 1: relay peer appears.
            relay_config = {
                **node_config,
                "lightpush": False,
                "entryNodes": [get_node_multiaddr(sender)],
            }
            relay_result = WrapperManager.create_and_start(config=relay_config)
            assert relay_result.is_ok(), f"Failed to start relay peer: {relay_result.err()}"

            with relay_result.ok_value:
                # Stage 2: lightpush peer appears.
                lightpush_config = {
                    **node_config,
                    "entryNodes": [get_node_multiaddr(sender)],
                }
                lightpush_result = WrapperManager.create_and_start(config=lightpush_config)
                assert lightpush_result.is_ok(), f"Failed to start lightpush peer: {lightpush_result.err()}"

                with lightpush_result.ok_value:
                    assert wait_for_connected(sender_collector, timeout_s=RECOVERY_TIMEOUT_S) is not None, (
                        f"Sender did not reach Connected/PartiallyConnected after peers appeared in stages. "
                        f"Collected events: {sender_collector.events}"
                    )

                    # The message must succeed once any valid path is available.
                    send_result = sender.send_message(message=message)
                    message_hash = assert_message_hash(send_result)

                    propagated = wait_for_propagated(
                        collector=sender_collector,
                        message_hash=message_hash,
                        timeout_s=PROPAGATED_TIMEOUT_S,
                    )
                    assert propagated is not None, (
                        f"No message_propagated within {PROPAGATED_TIMEOUT_S}s "
                        f"after peers appeared in stages. "
                        f"Collected events: {sender_collector.events}"
                    )
                    assert propagated["messageHash"] == message_hash

                    error = wait_for_error(sender_collector, message_hash, timeout_s=0)
                    assert error is None, f"Unexpected message_error after staged recovery: {error}"

                    assert_event_invariants(sender_collector, message_hash)


class TestS25EphemeralLightpushWithStore(StepsCommon):
    """
    S25 — Ephemeral message over lightpush with a reachable store peer.

    The sender is an Edge node, so it has no local relay and publishes only
    via lightpush. A docker store peer is reachable and joined to the
    lightpush peer's relay mesh, so the message does reach a store.

    Because ephemeral messages are never store-validated, the expected result
    is Propagated only — no Sent — even though the store peer is reachable.
    This is the lightpush-transport counterpart of S24 and proves the
    ephemeral rule is transport-independent.

    Topology mirrors S11:
      [LightpushPeer] wrapper, relay=True, lightpush=True, store=False
      [StorePeer]     docker WakuNode, relay=true, store=true, joined to
                      the lightpush peer's shard-0 relay mesh
      [Edge]          wrapper, mode="Edge", reliabilityEnabled=True,
                      entryNodes=[lightpush_peer, store_peer]
    """

    @pytest.mark.docker_required
    def test_s25_ephemeral_lightpush_with_store(self):
        sender_collector = EventCollector()

        common = {
            "store": False,
            "numShardsInNetwork": 1,
        }

        lightpush_config = build_node_config(
            relay=True,
            lightpush=True,
            **common,
        )

        lightpush_result = WrapperManager.create_and_start(config=lightpush_config)
        assert lightpush_result.is_ok(), f"Failed to start lightpush peer: {lightpush_result.err()}"

        with lightpush_result.ok_value as lightpush_peer:
            lightpush_multiaddr = get_node_multiaddr(lightpush_peer)

            # Docker store peer joined to the lightpush peer's shard-0 relay
            # mesh, so messages propagated by the lightpush peer are archived.
            store_peer = WakuNode(NODE_1, f"s25_store_{self.test_id}")
            store_peer.start(relay="true", store="true")
            self.add_node_peer(store_peer, [lightpush_multiaddr])
            store_peer.set_relay_subscriptions([STORE_PEER_PUBSUB_TOPIC])
            store_multiaddr = store_peer.get_multiaddr_with_id()

            edge_config = build_node_config(
                mode="Edge",
                relay=False,
                reliabilityEnabled=True,
                entryNodes=[lightpush_multiaddr, store_multiaddr],
                **common,
            )

            edge_result = WrapperManager.create_and_start(
                config=edge_config,
                event_cb=sender_collector.event_callback,
            )
            assert edge_result.is_ok(), f"Failed to start edge sender: {edge_result.err()}"

            with edge_result.ok_value as edge_sender:
                message = create_message_bindings(
                    payload=to_base64("S25 ephemeral lightpush + store payload"),
                    contentTopic="/test/1/s25-ephemeral-lightpush/proto",
                    ephemeral=True,
                )

                send_result = send_once_connected(edge_sender, message)
                message_hash = assert_message_hash(send_result)

                propagated = wait_for_propagated(
                    collector=sender_collector,
                    message_hash=message_hash,
                    timeout_s=PROPAGATED_TIMEOUT_S,
                )
                assert propagated is not None, (
                    f"No message_propagated event within {PROPAGATED_TIMEOUT_S}s. " f"Collected events: {sender_collector.events}"
                )
                assert propagated["messageHash"] == message_hash

                # Ephemeral messages are never store-validated, so no Sent
                # event must arrive even though the store peer is reachable.
                sent = wait_for_sent(
                    collector=sender_collector,
                    message_hash=message_hash,
                    timeout_s=NO_SENT_OBSERVATION_S,
                )
                assert sent is None, (
                    f"Unexpected message_sent event for an ephemeral message. "
                    f"Ephemeral messages must never be store-validated.\n"
                    f"Sent event: {sent}\n"
                    f"Collected events: {sender_collector.events}"
                )

                error = wait_for_error(sender_collector, message_hash, timeout_s=0)
                assert error is None, f"Unexpected message_error event: {error}"

                assert_event_invariants(sender_collector, message_hash)
