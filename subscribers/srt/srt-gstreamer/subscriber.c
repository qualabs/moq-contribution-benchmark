#include "decoder.h"
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *DEFAULT_LISTEN_URI = "srt://0.0.0.0:10080?mode=listener";

// With keep-listening, srtsrc binds again in its own streaming thread when the
// caller goes away, so a dropped caller needs nothing from the receiver. The
// pipeline reset is only the fallback for when srtsrc cannot bind again: it then
// posts an ERROR and ends the stream. A reset follows each EOS or ERROR, the
// first one at once and the next ones RESET_RETRY_DELAY_MS apart; after
// MAX_RESETS_WITHOUT_CALLER resets with no caller connecting in between, the
// receiver gives up and exits with EXIT_RELISTEN_GAVE_UP.
#define RESET_RETRY_DELAY_MS        500u
#define MAX_RESETS_WITHOUT_CALLER   10
#define CONNECTION_REMOVED_MESSAGE  "connection-removed"

enum {
    EXIT_START_FAILED     = 1,
    EXIT_RELISTEN_GAVE_UP = 2,
};

typedef struct {
    DecoderContext      decoder;
    AudioDecoderContext audio;
    GstElement         *pipeline;
    GMainLoop          *loop;
    GSList             *draining_sinks;
    guint               reset_source_id;
    guint               relisten_count;
    guint               reset_count;
    gint                resets_without_caller; // atomic: cleared from srtsrc's accept thread
    int                 exit_code;
} AppContext;

static GMainLoop *signal_loop = NULL;
static volatile sig_atomic_t shutting_down = 0;

static void on_shutdown_signal(int sig) {
    (void)sig;
    shutting_down = 1;
    if (signal_loop)
        g_main_loop_quit(signal_loop);
}

static void quit_with_exit_code(AppContext *ctx, int exit_code) {
    ctx->exit_code = exit_code;
    g_main_loop_quit(ctx->loop);
}

static void log_error_message(GstMessage *msg) {
    GError *err = NULL;
    gchar  *dbg = NULL;
    gst_message_parse_error(msg, &err, &dbg);
    fprintf(stderr, "[error] %s (debug: %s)\n", err->message, dbg ? dbg : "none");
    g_error_free(err);
    g_free(dbg);
}

// READY -> NULL flushes the pipeline's bus, so an ERROR still queued there,
// such as srtsrc's "Failed to open SRT" from a failed state change, would be
// dropped before the bus watch logs it.
static void log_queued_errors(AppContext *ctx) {
    GstBus     *bus = gst_element_get_bus(ctx->pipeline);
    GstMessage *msg;
    while ((msg = gst_bus_pop_filtered(bus, GST_MESSAGE_ERROR))) {
        log_error_message(msg);
        gst_message_unref(msg);
    }
    gst_object_unref(bus);
}

static void stop_pipeline(AppContext *ctx) {
    log_queued_errors(ctx);
    gst_element_set_state(ctx->pipeline, GST_STATE_NULL);
}

static void link_pad_to_draining_sink(AppContext *ctx, GstPad *pad, const char *label) {
    GstElement *sink = gst_element_factory_make("fakesink", NULL);
    g_object_set(sink, "sync", FALSE, "async", FALSE, NULL);
    gst_bin_add(GST_BIN(ctx->pipeline), sink);
    ctx->draining_sinks = g_slist_prepend(ctx->draining_sinks, sink);

    GstPad *sink_pad = gst_element_get_static_pad(sink, "sink");
    if (gst_pad_link(pad, sink_pad) != GST_PAD_LINK_OK)
        fprintf(stderr, "[error] %s pad link failed\n", label);
    gst_object_unref(sink_pad);

    gst_element_sync_state_with_parent(sink);
}

// srtsrc marks DISCONT the first buffer after a packet it never got
// (gstsrtsrc.c:224-229 in GStreamer 1.24.2, the one in Ubuntu 24.04). On a
// DISCONT buffer, tsdemux first drains every stream (mpegtsbase.c:1514-1517,
// tsdemux.c:3786-3805): it pushes the PES it was gathering, cut short by the
// loss and with no flag of its own, before it reads the buffer's packets.
// srtsrc and tsdemux are linked without a queue, so that push runs inside
// this buffer's chain: the access unit the video probe sees while input_cut
// is set was cut by the loss. The buffer holds one SRT payload, 1316 bytes,
// less than any access unit at 4 Mbit/s, so no other access unit can complete
// in the same chain. A loss that falls right after an access unit that was
// whole still marks it, so the count of cut access units errs high.
static GstPadProbeReturn mark_cut_on_discont(GstPad *pad, GstPadProbeInfo *info, gpointer user_data) {
    (void)pad;
    DecoderContext *decoder = user_data;
    GstBuffer *buf = GST_PAD_PROBE_INFO_BUFFER(info);
    decoder->input_cut = buf && GST_BUFFER_IS_DISCONT(buf);
    return GST_PAD_PROBE_OK;
}

static void connect_video_pad(AppContext *ctx, GstPad *pad) {
    gst_pad_add_probe(pad, GST_PAD_PROBE_TYPE_BUFFER,
                      sei_latency_probe, &ctx->decoder, NULL);
    link_pad_to_draining_sink(ctx, pad, "video");
}

static void connect_audio_pad(AppContext *ctx, GstPad *pad) {
    gst_pad_add_probe(pad, GST_PAD_PROBE_TYPE_BUFFER, audio_counter_probe, &ctx->audio, NULL);
    link_pad_to_draining_sink(ctx, pad, "audio");
}

static void on_pad_added(GstElement *src, GstPad *new_pad, gpointer user_data) {
    (void)src;
    AppContext *ctx  = user_data;
    gchar     *name  = gst_pad_get_name(new_pad);

    if (g_str_has_prefix(name, "video_"))
        connect_video_pad(ctx, new_pad);
    else if (g_str_has_prefix(name, "audio_"))
        connect_audio_pad(ctx, new_pad);

    g_free(name);
}

// tsdemux drops its pads when the pipeline goes to NULL and adds new ones for
// the next connection, so the sinks of the ended session are left unlinked.
static void remove_unlinked_draining_sinks(AppContext *ctx) {
    GSList *kept = NULL;
    for (GSList *node = ctx->draining_sinks; node; node = node->next) {
        GstElement *sink     = node->data;
        GstPad     *sink_pad = gst_element_get_static_pad(sink, "sink");
        gboolean    linked   = gst_pad_is_linked(sink_pad);
        gst_object_unref(sink_pad);

        if (linked)
            kept = g_slist_prepend(kept, sink);
        else
            gst_bin_remove(GST_BIN(ctx->pipeline), sink);
    }
    g_slist_free(ctx->draining_sinks);
    ctx->draining_sinks = kept;
}

// Runs in srtsrc's accept thread, so it only touches what is safe from there.
static void on_caller_added(GstElement *src, gint unused, gpointer caller_address, gpointer user_data) {
    (void)src;
    (void)unused;
    (void)caller_address;
    AppContext *ctx = user_data;
    g_atomic_int_set(&ctx->resets_without_caller, 0);
    fprintf(stderr, "[info] caller connected at %" PRIu64 "\n", realtime_now_ns());
}

// Runs in srtsrc's streaming thread when the session ends, before it binds again.
static void on_caller_removed(GstElement *src, gint unused, gpointer caller_address, gpointer user_data) {
    (void)src;
    (void)unused;
    (void)caller_address;
    (void)user_data;
    fprintf(stderr, "[info] caller removed at %" PRIu64 "\n", realtime_now_ns());
}

// srtsrc posts connection-removed once it listens again. The message carries
// no timestamp, so the time logged is when the bus watch handles it.
static void log_relisten(AppContext *ctx) {
    ctx->relisten_count++;
    fprintf(stderr, "[info] relisten at %" PRIu64 " (relisten %u)\n",
            realtime_now_ns(), ctx->relisten_count);
}

static gboolean reset_pipeline(gpointer user_data);

static void schedule_reset(AppContext *ctx) {
    guint delay_ms = g_atomic_int_get(&ctx->resets_without_caller) == 0 ? 0 : RESET_RETRY_DELAY_MS;
    ctx->reset_source_id = g_timeout_add(delay_ms, reset_pipeline, ctx);
}

// The pipeline is reset rather than the process restarted, so the metrics CSV
// opened at startup keeps the rows written before the outage. Frame counters
// and the dumps carry over; only the per-session elements and the stats window
// start again.
static gboolean reset_pipeline(gpointer user_data) {
    AppContext *ctx = user_data;
    ctx->reset_source_id = 0;
    if (shutting_down)
        return G_SOURCE_REMOVE;

    if (g_atomic_int_add(&ctx->resets_without_caller, 1) >= MAX_RESETS_WITHOUT_CALLER) {
        fprintf(stderr, "[error] giving up at %" PRIu64 " after %d pipeline resets with no caller\n",
                realtime_now_ns(), MAX_RESETS_WITHOUT_CALLER);
        quit_with_exit_code(ctx, EXIT_RELISTEN_GAVE_UP);
        return G_SOURCE_REMOVE;
    }

    stop_pipeline(ctx);
    remove_unlinked_draining_sinks(ctx);
    latency_window_reset(&ctx->decoder.window);

    ctx->reset_count++;
    if (gst_element_set_state(ctx->pipeline, GST_STATE_PLAYING) == GST_STATE_CHANGE_FAILURE) {
        log_queued_errors(ctx);
        fprintf(stderr, "[error] pipeline reset failed at %" PRIu64 " (reset %u), retrying in %u ms\n",
                realtime_now_ns(), ctx->reset_count, RESET_RETRY_DELAY_MS);
        stop_pipeline(ctx);
        schedule_reset(ctx);
        return G_SOURCE_REMOVE;
    }

    fprintf(stderr, "[info] pipeline reset at %" PRIu64 " (reset %u)\n",
            realtime_now_ns(), ctx->reset_count);
    return G_SOURCE_REMOVE;
}

static void on_session_ended(AppContext *ctx) {
    if (shutting_down) {
        g_main_loop_quit(ctx->loop);
        return;
    }
    if (ctx->reset_source_id == 0)
        schedule_reset(ctx);
}

static void on_element_message(AppContext *ctx, GstMessage *msg) {
    if (gst_message_has_name(msg, CONNECTION_REMOVED_MESSAGE))
        log_relisten(ctx);
}

static gboolean on_bus_message(GstBus *bus, GstMessage *msg, gpointer user_data) {
    (void)bus;
    AppContext *ctx = user_data;
    switch (GST_MESSAGE_TYPE(msg)) {
        case GST_MESSAGE_EOS:
            fprintf(stderr, "[info] end of stream\n");
            on_session_ended(ctx);
            break;
        case GST_MESSAGE_ERROR:
            log_error_message(msg);
            on_session_ended(ctx);
            break;
        case GST_MESSAGE_ELEMENT:
            on_element_message(ctx, msg);
            break;
        case GST_MESSAGE_WARNING: {
            GError *err = NULL;
            gchar  *dbg = NULL;
            gst_message_parse_warning(msg, &err, &dbg);
            fprintf(stderr, "[warning] %s (debug: %s)\n", err->message, dbg ? dbg : "none");
            g_error_free(err);
            g_free(dbg);
            break;
        }
        case GST_MESSAGE_INFO: {
            GError *err = NULL;
            gchar  *dbg = NULL;
            gst_message_parse_info(msg, &err, &dbg);
            fprintf(stderr, "[info] %s (debug: %s)\n", err->message, dbg ? dbg : "none");
            g_error_free(err);
            g_free(dbg);
            break;
        }
        case GST_MESSAGE_STATE_CHANGED:
            if (GST_MESSAGE_SRC(msg) == GST_OBJECT(ctx->pipeline)) {
                GstState old_state, new_state, pending;
                gst_message_parse_state_changed(msg, &old_state, &new_state, &pending);
                fprintf(stderr, "[state] %s -> %s\n",
                        gst_element_state_get_name(old_state),
                        gst_element_state_get_name(new_state));
            }
            break;
        case GST_MESSAGE_QOS: {
            guint64 processed, dropped;
            gst_message_parse_qos_stats(msg, NULL, &processed, &dropped);
            fprintf(stderr, "[qos] processed=%" G_GUINT64_FORMAT " dropped=%" G_GUINT64_FORMAT "\n",
                    processed, dropped);
            break;
        }
        default:
            break;
    }
    return TRUE;
}

int main(int argc, char *argv[]) {
    gst_init(&argc, &argv);

    const char *uri = getenv("SRT_LISTEN_URI");
    if (!uri) uri = DEFAULT_LISTEN_URI;

    fprintf(stderr, "[info] listening on %s\n", uri);

    AppContext ctx = {0};
    latency_window_reset(&ctx.decoder.window);
    ctx.decoder.format       = SEI_FORMAT_ANNEXB;
    ctx.decoder.metrics_file = open_metrics_file(VIDEO_METRICS_HEADER);

    GstElement *src   = gst_element_factory_make("srtsrc",  "srtsrc");
    GstElement *demux = gst_element_factory_make("tsdemux", "tsdemux");

    if (!src || !demux) {
        fprintf(stderr, "[error] failed to create srtsrc or tsdemux\n");
        return EXIT_START_FAILED;
    }

    const char *latency_env = getenv("SRT_LATENCY_MS");
    g_object_set(src, "uri", uri, "keep-listening", TRUE, NULL);
    if (latency_env) {
        guint latency_ms = (guint)atoi(latency_env);
        fprintf(stderr, "[info] SRT rcv-latency %ums\n", latency_ms);
        g_object_set(src, "latency", latency_ms, NULL);
    }

    ctx.pipeline = gst_pipeline_new("srt-subscriber");
    gst_bin_add_many(GST_BIN(ctx.pipeline), src, demux, NULL);
    gst_element_link(src, demux);

    GstPad *demux_sink = gst_element_get_static_pad(demux, "sink");
    gst_pad_add_probe(demux_sink, GST_PAD_PROBE_TYPE_BUFFER, mark_cut_on_discont, &ctx.decoder, NULL);
    gst_object_unref(demux_sink);

    g_signal_connect(demux, "pad-added", G_CALLBACK(on_pad_added), &ctx);
    g_signal_connect(src, "caller-added", G_CALLBACK(on_caller_added), &ctx);
    g_signal_connect(src, "caller-removed", G_CALLBACK(on_caller_removed), &ctx);

    ctx.loop   = g_main_loop_new(NULL, FALSE);
    signal_loop = ctx.loop;
    signal(SIGTERM, on_shutdown_signal);
    signal(SIGINT,  on_shutdown_signal);

    GstBus *bus = gst_element_get_bus(ctx.pipeline);
    gst_bus_add_watch(bus, on_bus_message, &ctx);
    gst_object_unref(bus);

    video_dump_open(&ctx.decoder.dump);
    audio_dump_open(&ctx.audio.dump);

    if (gst_element_set_state(ctx.pipeline, GST_STATE_PLAYING) == GST_STATE_CHANGE_FAILURE) {
        log_queued_errors(&ctx);
        fprintf(stderr, "[error] failed to start listening\n");
        ctx.exit_code = EXIT_START_FAILED;
    } else {
        g_main_loop_run(ctx.loop);
    }

    if (ctx.reset_source_id)
        g_source_remove(ctx.reset_source_id);
    stop_pipeline(&ctx);
    video_dump_close(&ctx.decoder.dump);
    audio_dump_close(&ctx.audio.dump);
    g_slist_free(ctx.draining_sinks);
    gst_object_unref(ctx.pipeline);
    g_main_loop_unref(ctx.loop);

    return ctx.exit_code;
}
