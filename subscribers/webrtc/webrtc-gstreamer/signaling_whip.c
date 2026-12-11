// WHIP (WebRTC-HTTP Ingestion Protocol, RFC 9725) endpoint for publishers that
// speak HTTP signaling instead of the WebSocket broker, such as FFmpeg's whip muxer.

#include "receiver.h"
#include <gst/webrtc/webrtc.h>
#include <stdio.h>
#include <string.h>

#define WHIP_DEFAULT_PORT 8080
#define WHIP_DEFAULT_PATH "/whip"

typedef struct {
    AppContext *ctx;
    gchar      *sdp;
} AnswerDelivery;

static guint whip_listen_port(void) {
    const char *port = g_getenv("WHIP_LISTEN_PORT");
    return port ? (guint)g_ascii_strtoull(port, NULL, 10) : WHIP_DEFAULT_PORT;
}

static const char *whip_path(void) {
    const char *path = g_getenv("WHIP_PATH");
    return path ? path : WHIP_DEFAULT_PATH;
}

static gboolean deliver_answer(gpointer user_data) {
    AnswerDelivery *delivery = user_data;
    AppContext *ctx = delivery->ctx;
    SoupServerMessage *msg = ctx->whip_request;

    if (msg) {
        gchar *location = g_strdup_printf("%s/session", whip_path());
        soup_message_headers_replace(soup_server_message_get_response_headers(msg),
                                     "Location", location);
        soup_server_message_set_response(msg, "application/sdp", SOUP_MEMORY_COPY,
                                         delivery->sdp, strlen(delivery->sdp));
        soup_server_message_set_status(msg, SOUP_STATUS_CREATED, NULL);
        soup_server_message_unpause(msg);
        g_print("[WHIP] Answer sent (%lu bytes)\n", strlen(delivery->sdp));
        g_free(location);
        g_object_unref(msg);
        ctx->whip_request = NULL;
    }

    g_free(delivery->sdp);
    g_free(delivery);
    return G_SOURCE_REMOVE;
}

// Called from a GStreamer streaming thread; the response must be written on the
// thread running the SoupServer, so it is handed over to the main context.
static void whip_send_answer(AppContext *ctx, const gchar *sdp) {
    AnswerDelivery *delivery = g_new0(AnswerDelivery, 1);
    delivery->ctx = ctx;
    delivery->sdp = g_strdup(sdp);
    g_idle_add(deliver_answer, delivery);
}

static void on_whip_request(SoupServer *server, SoupServerMessage *msg,
                            const char *path, GHashTable *query, gpointer user_data) {
    (void)server; (void)path; (void)query;
    AppContext *ctx = user_data;
    const char *method = soup_server_message_get_method(msg);

    if (g_strcmp0(method, SOUP_METHOD_DELETE) == 0) {
        g_print("[WHIP] Session deleted by publisher\n");
        soup_server_message_set_status(msg, SOUP_STATUS_OK, NULL);
        return;
    }

    if (g_strcmp0(method, SOUP_METHOD_POST) != 0) {
        soup_server_message_set_status(msg, SOUP_STATUS_METHOD_NOT_ALLOWED, NULL);
        return;
    }

    if (ctx->whip_request) {
        soup_server_message_set_status(msg, SOUP_STATUS_CONFLICT, NULL);
        return;
    }

    SoupMessageBody *body = soup_server_message_get_request_body(msg);
    if (!body || body->length == 0) {
        soup_server_message_set_status(msg, SOUP_STATUS_BAD_REQUEST, NULL);
        return;
    }

    gchar *offer = g_strndup(body->data, body->length);
    g_print("[WHIP] Offer received (%lu bytes)\n", strlen(offer));

    ctx->whip_request = g_object_ref(msg);
    soup_server_message_pause(msg);

    receiver_apply_offer(ctx, offer);
    g_free(offer);
}

// FFmpeg's whip muxer takes the first "typ host" candidate of the answer and
// fails if it is not UDP, so ICE-TCP candidates must not be gathered.
static void disable_ice_tcp(GstElement *webrtcbin) {
    if (g_object_class_find_property(G_OBJECT_GET_CLASS(webrtcbin), "ice-tcp")) {
        g_object_set(webrtcbin, "ice-tcp", FALSE, NULL);
        return;
    }

    GObject *ice_agent = NULL;
    g_object_get(webrtcbin, "ice-agent", &ice_agent, NULL);
    if (ice_agent && g_object_class_find_property(G_OBJECT_GET_CLASS(ice_agent), "ice-tcp")) {
        g_object_set(ice_agent, "ice-tcp", FALSE, NULL);
    } else {
        g_printerr("[WHIP] No ice-tcp property found; the answer may offer a TCP candidate first\n");
    }
    if (ice_agent)
        g_object_unref(ice_agent);
}

static void whip_start(AppContext *ctx) {
    disable_ice_tcp(ctx->webrtcbin);

    receiver_play_pipeline(ctx);

    guint port = whip_listen_port();
    ctx->whip_server = soup_server_new("server-header", "moq-benchmark-whip", NULL);
    soup_server_add_handler(ctx->whip_server, whip_path(), on_whip_request, ctx, NULL);

    GError *error = NULL;
    if (!soup_server_listen_all(ctx->whip_server, port, 0, &error)) {
        g_printerr("[ERROR] WHIP listen on %u failed: %s\n", port, error->message);
        g_error_free(error);
        g_main_loop_quit(ctx->loop);
        return;
    }

    g_print("[WHIP] Listening on http://0.0.0.0:%u%s\n", port, whip_path());
}

static void whip_stop(AppContext *ctx) {
    if (ctx->whip_request) {
        g_object_unref(ctx->whip_request);
        ctx->whip_request = NULL;
    }
    if (ctx->whip_server) {
        soup_server_disconnect(ctx->whip_server);
        g_object_unref(ctx->whip_server);
        ctx->whip_server = NULL;
    }
}

const SignalingTransport signaling_whip_transport = {
    .start       = whip_start,
    .stop        = whip_stop,
    .send_answer = whip_send_answer,
};
