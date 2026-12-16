#include "liblogosdelivery.h"
#include "json_utils.h"
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <stdlib.h>

// Set by on_created, polled by the main thread.
static volatile int create_node_done = 0;
static LogosDeliveryCtx *node_ctx = NULL;

// Flags set by event callback, polled by main thread
static volatile int got_message_sent = 0;
static volatile int got_message_error = 0;
static volatile int got_message_received = 0;

// Event callback that handles message events
void event_callback(int ret, const char *msg, size_t len, void *userData) {
    if (ret != RET_OK || msg == NULL || len == 0) {
        return;
    }

    // Create null-terminated string for easier parsing
    char *eventJson = malloc(len + 1);
    if (!eventJson) {
        return;
    }
    memcpy(eventJson, msg, len);
    eventJson[len] = '\0';

    // Extract eventType
    char eventType[64];
    if (!extract_json_field(eventJson, "eventType", eventType, sizeof(eventType))) {
        free(eventJson);
        return;
    }

    // Handle different event types
    if (strcmp(eventType, "message_sent") == 0) {
        char messageHash[128];
        extract_json_field(eventJson, "messageHash", messageHash, sizeof(messageHash));
        printf("[EVENT] Message sent - Hash: %s\n", messageHash);
        got_message_sent = 1;

    } else if (strcmp(eventType, "message_error") == 0) {
        char messageHash[128];
        char kind[64];
        char error[256];
        extract_json_field(eventJson, "messageHash", messageHash, sizeof(messageHash));
        extract_json_field(eventJson, "kind", kind, sizeof(kind));
        extract_json_field(eventJson, "error", error, sizeof(error));
        printf("[EVENT] Message error - Hash: %s, Kind: %s, Error: %s\n",
               messageHash, kind, error);
        got_message_error = 1;

    } else if (strcmp(eventType, "message_propagated") == 0) {
        char messageHash[128];
        extract_json_field(eventJson, "messageHash", messageHash, sizeof(messageHash));
        printf("[EVENT] Message propagated - Hash: %s\n", messageHash);

    } else if (strcmp(eventType, "connection_status_change") == 0) {
        char connectionStatus[256];
        extract_json_field(eventJson, "connectionStatus", connectionStatus, sizeof(connectionStatus));
        printf("[EVENT] Connection status change - Status: %s\n", connectionStatus);

    } else if (strcmp(eventType, "message_received") == 0) {
        char messageHash[128];
        char source[32]; // "live" from the network, "history" from Store
        extract_json_field(eventJson, "messageHash", messageHash, sizeof(messageHash));
        extract_json_field(eventJson, "source", source, sizeof(source));

        // Extract the nested "message" object
        size_t msgObjLen = 0;
        const char *msgObj = extract_json_object(eventJson, "message", &msgObjLen);
        if (msgObj) {
            // Make a null-terminated copy of the message object
            char *msgJson = malloc(msgObjLen + 1);
            if (msgJson) {
                memcpy(msgJson, msgObj, msgObjLen);
                msgJson[msgObjLen] = '\0';

                char contentTopic[256];
                extract_json_field(msgJson, "contentTopic", contentTopic, sizeof(contentTopic));

                // The payload arrives base64-encoded; decode it for display
                char payload[4096];
                int payloadLen = decode_json_base64_field(msgJson, "payload", payload, sizeof(payload));

                printf("[EVENT] Message received - Hash: %s, ContentTopic: %s, Source: %s\n",
                       messageHash, contentTopic, source);
                if (payloadLen > 0) {
                    printf("        Payload (%d bytes): %.*s\n", payloadLen, payloadLen, payload);
                } else {
                    printf("        Payload: (empty or could not decode)\n");
                }

                free(msgJson);
            }
        } else {
            printf("[EVENT] Message received - Hash: %s, Source: %s (could not parse message)\n",
                   messageHash, source);
        }
        got_message_received = 1;

    } else {
        printf("[EVENT] Unknown event type: %s\n", eventType);
    }

    free(eventJson);
}

// Constructor callback (LogosDeliveryCreateFn). On success `ctx` is a handle
// the caller owns and releases with logosdelivery_ctx_destroy.
void on_created(int ret, LogosDeliveryCtx *ctx, const char *errMsg, void *userData) {
    if (ret == RET_OK) {
        node_ctx = ctx;
    } else {
        printf("[create_node] Error: %s\n", errMsg ? errMsg : "unknown error");
    }
    create_node_done = 1;
}

// Reply callback shared by every logosdelivery_ctx_* call. `reply` is valid
// only during the call.
void on_reply(int ret, const char *const *reply, const char *errMsg, void *userData) {
    const char *operation = (const char *)userData;
    if (ret == RET_OK) {
        printf("[%s] Success: %s\n", operation, reply && *reply ? *reply : "");
    } else {
        printf("[%s] Error: %s\n", operation, errMsg ? errMsg : "unknown error");
    }
}

int main() {
    printf("=== Logos Messaging API (LMAPI) Example ===\n\n");

    // Layered messaging config: {mode, preset, messagingOverrides}.
    // Override keys are MessagingClientConf field or CLI switch names.
    const char *config = "{"
        "\"mode\": \"Core\","
        "\"preset\": \"logos.dev\","
        "\"messagingOverrides\": {"
            "\"log-level\": \"INFO\""
        "}"
    "}";

    printf("1. Creating node...\n");
    logosdelivery_ctx_create(config, on_created, NULL);

    // Creation is asynchronous: the context arrives in on_created.
    for (int i = 0; i < 100 && !create_node_done; i++) {
        usleep(100000); // 100ms
    }
    if (node_ctx == NULL) {
        printf("Create node failed, stopping example early.\n");
        return 1;
    }
    LogosDeliveryCtx *ctx = node_ctx;

    printf("\n2. Setting up event listeners...\n");
    // The listener registry takes the raw context pointer.
    logosdelivery_add_event_listener(ctx->ptr, "onMessageSent", event_callback, NULL);
    logosdelivery_add_event_listener(ctx->ptr, "onMessagePropagated", event_callback, NULL);
    logosdelivery_add_event_listener(ctx->ptr, "onMessageError", event_callback, NULL);
    printf("Event listeners registered for message events\n");

    printf("\n3. Starting node...\n");
    logosdelivery_ctx_start_node(ctx, on_reply, (void *)"start_node");

    // Wait for node to start
    sleep(5);

    printf("\n4. Subscribing to content topic...\n");
    const char *contentTopic = "/example/1/chat/proto";
    logosdelivery_ctx_subscribe(ctx, contentTopic, on_reply, (void *)"subscribe");

    // Wait for subscription
    sleep(1);

    printf("\n5. Retrieving all possible node info ids...\n");
    logosdelivery_ctx_get_available_node_info_ids(ctx, on_reply, (void *)"get_available_node_info_ids");

    printf("\nRetrieving node info for a specific invalid ID...\n");
    logosdelivery_ctx_get_node_info(ctx, "WrongNodeInfoId", on_reply, (void *)"get_node_info");

    printf("\nRetrieving several node info for specific correct IDs...\n");
    const char *nodeInfoIds[] = {"Version", "Multiaddrs", "ENR", "PeerId"};
    for (size_t i = 0; i < sizeof(nodeInfoIds) / sizeof(nodeInfoIds[0]); i++) {
        logosdelivery_ctx_get_node_info(ctx, nodeInfoIds[i], on_reply, (void *)"get_node_info");
    }

    printf("\nRetrieving available configs...\n");
    logosdelivery_ctx_get_available_configs(ctx, on_reply, (void *)"get_available_configs");

    printf("\n6. Sending a message...\n");
    printf("Watch for message events (sent, propagated, or error):\n");
    // Create base64-encoded payload: "Hello, Logos Messaging!"
    const char *message = "{"
        "\"contentTopic\": \"/example/1/chat/proto\","
        "\"payload\": \"SGVsbG8sIExvZ29zIE1lc3NhZ2luZyE=\","
        "\"ephemeral\": false"
    "}";
    logosdelivery_ctx_send(ctx, message, on_reply, (void *)"send");

    // Poll for terminal message events (sent, error, or received) with timeout
    printf("Waiting for message delivery events...\n");
    int timeout_sec = 60;
    int elapsed = 0;
    while (!(got_message_sent || got_message_error || got_message_received)
           && elapsed < timeout_sec) {
        usleep(100000); // 100ms
        elapsed++;
    }
    if (elapsed >= timeout_sec) {
        printf("Timed out waiting for message events after %d seconds\n", timeout_sec);
    }

    printf("\n7. Unsubscribing from content topic...\n");
    logosdelivery_ctx_unsubscribe(ctx, contentTopic, on_reply, (void *)"unsubscribe");

    sleep(1);

    printf("\n8. Stopping node...\n");
    logosdelivery_ctx_stop_node(ctx, on_reply, (void *)"stop_node");

    sleep(1);

    printf("\n9. Destroying context...\n");
    logosdelivery_ctx_destroy(ctx);

    printf("\n=== Example completed ===\n");
    return 0;
}
