#include "receiver.h"
#include <gst/sdp/sdp.h>
#include <gst/webrtc/webrtc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static gboolean bus_call(GstBus *bus, GstMessage *msg, gpointer user_data) {
    (void)bus;
    AppContext *ctx = user_data;
    if (GST_MESSAGE_TYPE(msg) == GST_MESSAGE_ERROR) {
        GError *err;
        gchar  *dbg;
        gst_message_parse_error(msg, &err, &dbg);
        g_printerr("[ERROR] %s (%s)\n", err->message, dbg ? dbg : "");
        g_error_free(err);
        g_free(dbg);
        g_main_loop_quit(ctx->loop);
    }
    return TRUE;
}

static gboolean media_has_attribute(const GstSDPMedia *media, const gchar *key) {
    for (guint i = 0; i < gst_sdp_media_attributes_len(media); i++) {
        if (g_strcmp0(gst_sdp_media_get_attribute(media, i)->key, key) == 0)
            return TRUE;
    }
    return FALSE;
}

static gboolean media_has_rtcp_fb_nack(const GstSDPMedia *media) {
    for (guint i = 0; i < gst_sdp_media_attributes_len(media); i++) {
        const GstSDPAttribute *attr = gst_sdp_media_get_attribute(media, i);
        // "<pt> nack" is generic NACK; "<pt> nack pli" is a picture loss request.
        if (g_strcmp0(attr->key, "rtcp-fb") == 0 && attr->value && g_str_has_suffix(attr->value, " nack"))
            return TRUE;
    }
    return FALSE;
}

static gboolean media_has_rtx(const GstSDPMedia *media) {
    for (guint i = 0; i < gst_sdp_media_attributes_len(media); i++) {
        const GstSDPAttribute *attr = gst_sdp_media_get_attribute(media, i);
        if (g_strcmp0(attr->key, "rtpmap") != 0 || !attr->value)
            continue;
        gchar *lower = g_ascii_strdown(attr->value, -1);
        gboolean rtx = strstr(lower, " rtx/") != NULL;
        g_free(lower);
        if (rtx)
            return TRUE;
    }
    return FALSE;
}

// What each side agreed to for loss repair, so a run's log proves it.
static void log_sdp_feedback(const gchar *label, const GstSDPMessage *sdp) {
    for (guint i = 0; i < gst_sdp_message_medias_len(sdp); i++) {
        const GstSDPMedia *media = gst_sdp_message_get_media(sdp, i);
        g_print("[SDP] %s m=%s: nack=%s rtx=%s rtcp-rsize=%s\n", label,
                gst_sdp_media_get_media(media),
                media_has_rtcp_fb_nack(media) ? "yes" : "no",
                media_has_rtx(media) ? "yes" : "no",
                media_has_attribute(media, "rtcp-rsize") ? "yes" : "no");
    }
}

// webrtcbin never puts a=rtcp-rsize in an answer, so its RTCP stays compound:
// a NACK always travels after an RR and an SDES. FFmpeg's whip muxer only reads
// a NACK that is the first and only packet of its SRTCP datagram, so it ignores
// those. Agreeing to reduced-size RTCP (RFC 5506) on each m-line whose offer
// asks for it lets an early NACK go out alone.
static void accept_rtcp_rsize(GstElement *webrtcbin, GstSDPMessage *answer) {
    GstWebRTCSessionDescription *offer = NULL;
    g_object_get(webrtcbin, "remote-description", &offer, NULL);
    if (!offer)
        return;

    guint medias = MIN(gst_sdp_message_medias_len(offer->sdp), gst_sdp_message_medias_len(answer));
    for (guint i = 0; i < medias; i++) {
        GstSDPMedia *answer_media = (GstSDPMedia *)gst_sdp_message_get_media(answer, i);
        if (media_has_attribute(gst_sdp_message_get_media(offer->sdp, i), "rtcp-rsize")
                && !media_has_attribute(answer_media, "rtcp-rsize"))
            // "" and not NULL: webrtcbin maps the local answer to caps and
            // g_utf8_validate()s every attribute value, which a NULL value crashes
            // (gstsdpmessage.c:4260 in GStreamer 1.24.2).
            gst_sdp_media_add_attribute(answer_media, "rtcp-rsize", "");
    }
    gst_webrtc_session_description_free(offer);
}

static void on_answer_created(GstPromise *promise, gpointer user_data) {
    AppContext *ctx = user_data;
    const GstStructure *reply = gst_promise_get_reply(promise);
    GstWebRTCSessionDescription *answer = NULL;
    gst_structure_get(reply, "answer", GST_TYPE_WEBRTC_SESSION_DESCRIPTION, &answer, NULL);
    gst_promise_unref(promise);

    if (ctx->config.rtcp_rsize)
        accept_rtcp_rsize(ctx->webrtcbin, answer->sdp);
    log_sdp_feedback("answer", answer->sdp);

    GstPromise *p = gst_promise_new();
    g_signal_emit_by_name(ctx->webrtcbin, "set-local-description", answer, p);
    gst_promise_interrupt(p);
    gst_promise_unref(p);

    gst_webrtc_session_description_free(answer);
}

static void on_ice_gathering_complete(GstElement *webrtcbin, GParamSpec *pspec, gpointer user_data) {
    (void)pspec;
    AppContext *ctx = user_data;

    GstWebRTCICEGatheringState state;
    g_object_get(webrtcbin, "ice-gathering-state", &state, NULL);
    if (state != GST_WEBRTC_ICE_GATHERING_STATE_COMPLETE)
        return;

    g_print("[ICE] Gathering complete\n");

    GstWebRTCSessionDescription *local = NULL;
    g_object_get(webrtcbin, "local-description", &local, NULL);
    if (!local) return;
    gchar *sdp = gst_sdp_message_as_text(local->sdp);

    ctx->transport->send_answer(ctx, sdp);

    g_free(sdp);
    gst_webrtc_session_description_free(local);
}

static void on_ice_state(GstElement *webrtcbin, GParamSpec *pspec, gpointer user_data) {
    (void)pspec; (void)user_data;
    GstWebRTCICEConnectionState state;
    g_object_get(webrtcbin, "ice-connection-state", &state, NULL);
    const char *names[] = {"new","checking","connected","completed","failed","disconnected","closed"};
    g_print("[ICE] %s\n", (guint)state < G_N_ELEMENTS(names) ? names[state] : "unknown");
}

static void on_connection_state(GstElement *webrtcbin, GParamSpec *pspec, gpointer user_data) {
    (void)pspec; (void)user_data;
    GstWebRTCPeerConnectionState state;
    g_object_get(webrtcbin, "connection-state", &state, NULL);
    const char *names[] = {"new","connecting","connected","disconnected","failed","closed"};
    g_print("[CONN] %s\n", (guint)state < G_N_ELEMENTS(names) ? names[state] : "unknown");
}

static void on_pad_added(GstElement *webrtcbin, GstPad *new_pad, gpointer user_data) {
    (void)webrtcbin;
    AppContext *ctx = user_data;

    if (GST_PAD_DIRECTION(new_pad) != GST_PAD_SRC)
        return;

    GstCaps *caps = gst_pad_get_current_caps(new_pad);
    if (!caps) caps = gst_pad_query_caps(new_pad, NULL);
    const gchar *media = gst_structure_get_string(gst_caps_get_structure(caps, 0), "media");

    if (g_strcmp0(media, "video") == 0) {
        g_print("[TRACK] Video received\n");
        GstBin *bin = GST_BIN(ctx->pipeline);
        if (ctx->demo)
            connect_video_track_demo(bin, new_pad);
        else
            connect_video_track_benchmark(bin, new_pad, ctx);
    } else if (g_strcmp0(media, "audio") == 0) {
        g_print("[TRACK] Audio received\n");
        GstBin *bin = GST_BIN(ctx->pipeline);
        if (ctx->demo) {
            connect_audio_track_demo(bin, new_pad);
        } else {
            connect_audio_track_benchmark(bin, new_pad, &ctx->audio);
        }
    } else {
        g_print("[TRACK] %s received (ignored)\n", media);
        GstElement *fakesink = gst_element_factory_make("fakesink", NULL);
        gst_bin_add(GST_BIN(ctx->pipeline), fakesink);

        GstPad *sink_pad = gst_element_get_static_pad(fakesink, "sink");
        gst_pad_link(new_pad, sink_pad);
        gst_object_unref(sink_pad);

        gst_element_sync_state_with_parent(fakesink);
    }

    gst_caps_unref(caps);
}

// webrtcbin creates a transceiver for each m-line of the offer, with do-nack
// off. Turning it on before the answer is built makes the answer keep the
// offer's "nack" and accept its RTX payload, and makes webrtcbin set
// do-retransmission on that stream's jitter buffer. Video only, as a browser
// does: the measured stream is video.
static void on_new_transceiver(GstElement *webrtcbin, GstWebRTCRTPTransceiver *trans, gpointer user_data) {
    (void)webrtcbin;
    AppContext *ctx = user_data;
    GstWebRTCKind kind = GST_WEBRTC_KIND_UNKNOWN;
    g_object_get(trans, "kind", &kind, NULL);

    if (ctx->config.nack && kind == GST_WEBRTC_KIND_VIDEO)
        g_object_set(trans, "do-nack", TRUE, NULL);

    gboolean do_nack = FALSE;
    guint mline = 0;
    g_object_get(trans, "do-nack", &do_nack, "mlineindex", &mline, NULL);
    g_print("[TRANSCEIVER] m-line %u (%s): do-nack=%s\n", mline,
            kind == GST_WEBRTC_KIND_VIDEO ? "video" : kind == GST_WEBRTC_KIND_AUDIO ? "audio" : "unknown",
            do_nack ? "true" : "false");
}

// Records which m-line kind each SSRC of the publisher's offer belongs to (its
// a=ssrc lines). Done on the offer before webrtcbin gets it, so the streaming
// thread that announces a jitter buffer only reads this table.
static void index_offer_ssrcs(AppContext *ctx, const GstSDPMessage *sdp) {
    g_mutex_lock(&ctx->jitterbuffers_lock);
    g_hash_table_remove_all(ctx->ssrc_media);
    for (guint i = 0; i < gst_sdp_message_medias_len(sdp); i++) {
        const GstSDPMedia *media = gst_sdp_message_get_media(sdp, i);
        const gchar *kind = g_intern_string(gst_sdp_media_get_media(media));
        for (guint j = 0; j < gst_sdp_media_attributes_len(media); j++) {
            const GstSDPAttribute *attr = gst_sdp_media_get_attribute(media, j);
            if (g_strcmp0(attr->key, "ssrc") != 0 || !attr->value)
                continue;
            guint64 ssrc = g_ascii_strtoull(attr->value, NULL, 10);
            g_hash_table_insert(ctx->ssrc_media, GUINT_TO_POINTER((guint)ssrc), (gpointer)kind);
        }
    }
    g_mutex_unlock(&ctx->jitterbuffers_lock);
}

// "unknown" when the offer listed no a=ssrc for it. Called with the lock held.
static const gchar *media_of_ssrc(AppContext *ctx, guint ssrc) {
    const gchar *kind = g_hash_table_lookup(ctx->ssrc_media, GUINT_TO_POINTER(ssrc));
    return kind ? kind : "unknown";
}

// Runs after webrtcbin's own handler has set do-retransmission, so this is
// what each jitter buffer actually does.
static void on_new_jitterbuffer(GstElement *rtpbin, GstElement *jitterbuffer,
                                guint session_id, guint ssrc, gpointer user_data) {
    (void)rtpbin;
    AppContext *ctx = user_data;
    guint latency_ms = 0;
    gboolean do_retransmission = FALSE;
    g_object_get(jitterbuffer, "latency", &latency_ms, "do-retransmission", &do_retransmission, NULL);
    g_mutex_lock(&ctx->jitterbuffers_lock);
    const gchar *media = media_of_ssrc(ctx, ssrc);
    g_mutex_unlock(&ctx->jitterbuffers_lock);
    g_print("[JITTERBUFFER] session %u ssrc %u media=%s: latency=%u ms do-retransmission=%s\n",
            session_id, ssrc, media, latency_ms, do_retransmission ? "true" : "false");

    // Interned or a literal, so it outlives the jitter buffer without a free.
    g_object_set_data(G_OBJECT(jitterbuffer), "jbstats-media", (gpointer)media);
    g_object_set_data(G_OBJECT(jitterbuffer), "jbstats-session", GUINT_TO_POINTER(session_id));
    g_object_set_data(G_OBJECT(jitterbuffer), "jbstats-ssrc", GUINT_TO_POINTER(ssrc));
    g_mutex_lock(&ctx->jitterbuffers_lock);
    g_ptr_array_add(ctx->jitterbuffers, gst_object_ref(jitterbuffer));
    g_mutex_unlock(&ctx->jitterbuffers_lock);
}

static guint64 stats_uint64(const GstStructure *stats, const gchar *field) {
    guint64 value = 0;
    gst_structure_get_uint64(stats, field, &value);
    return value;
}

// One line per jitter buffer with rtpjitterbuffer's own counters (GStreamer
// 1.24 gst_rtp_jitter_buffer_create_stats): what ARQ asked for and got back.
static void log_jitterbuffer_stats(GstElement *jitterbuffer) {
    GstStructure *stats = NULL;
    g_object_get(jitterbuffer, "stats", &stats, NULL);
    if (!stats)
        return;
    gdouble rtx_per_packet = 0.0;
    gst_structure_get_double(stats, "rtx-per-packet", &rtx_per_packet);
    g_print("[JBSTATS] t_ns=%" G_GINT64_FORMAT " session=%u ssrc=%u media=%s"
            " pushed=%" G_GUINT64_FORMAT " lost=%" G_GUINT64_FORMAT " late=%" G_GUINT64_FORMAT
            " dup=%" G_GUINT64_FORMAT " rtx=%" G_GUINT64_FORMAT " rtx_ok=%" G_GUINT64_FORMAT
            " rtx_per_pkt=%.3f rtx_rtt_ns=%" G_GUINT64_FORMAT "\n",
            g_get_real_time() * 1000,
            GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(jitterbuffer), "jbstats-session")),
            GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(jitterbuffer), "jbstats-ssrc")),
            (const gchar *)g_object_get_data(G_OBJECT(jitterbuffer), "jbstats-media"),
            stats_uint64(stats, "num-pushed"), stats_uint64(stats, "num-lost"),
            stats_uint64(stats, "num-late"), stats_uint64(stats, "num-duplicates"),
            stats_uint64(stats, "rtx-count"), stats_uint64(stats, "rtx-success-count"),
            rtx_per_packet, stats_uint64(stats, "rtx-rtt"));
    gst_structure_free(stats);
}

static void log_all_jitterbuffer_stats(AppContext *ctx) {
    g_mutex_lock(&ctx->jitterbuffers_lock);
    GPtrArray *snapshot = g_ptr_array_new_with_free_func(gst_object_unref);
    for (guint i = 0; i < ctx->jitterbuffers->len; i++)
        g_ptr_array_add(snapshot, gst_object_ref(g_ptr_array_index(ctx->jitterbuffers, i)));
    g_mutex_unlock(&ctx->jitterbuffers_lock);

    for (guint i = 0; i < snapshot->len; i++)
        log_jitterbuffer_stats(g_ptr_array_index(snapshot, i));
    g_ptr_array_unref(snapshot);
    // stdout is a pipe under docker: flush so a killed container keeps the last line.
    fflush(stdout);
}

static gboolean on_jbstats_tick(gpointer user_data) {
    log_all_jitterbuffer_stats(user_data);
    return G_SOURCE_CONTINUE;
}

static void forget_jitterbuffers(AppContext *ctx) {
    g_mutex_lock(&ctx->jitterbuffers_lock);
    g_ptr_array_set_size(ctx->jitterbuffers, 0);
    g_mutex_unlock(&ctx->jitterbuffers_lock);
}

static void watch_jitterbuffers(GstElement *webrtcbin, AppContext *ctx) {
    GstElement *rtpbin = gst_bin_get_by_name(GST_BIN(webrtcbin), "rtpbin");
    if (!rtpbin) {
        g_printerr("[RECEIVER] webrtcbin has no rtpbin; jitter buffer settings will not be logged\n");
        return;
    }
    g_signal_connect_after(rtpbin, "new-jitterbuffer", G_CALLBACK(on_new_jitterbuffer), ctx);
    gst_object_unref(rtpbin);
}

static void setup_receiver_pipeline(AppContext *ctx) {
    ctx->pipeline  = gst_pipeline_new("receiver");
    ctx->webrtcbin = gst_element_factory_make("webrtcbin", "recvonly");
    g_object_set(ctx->webrtcbin, "bundle-policy", 3, NULL);
    g_object_set(ctx->webrtcbin, "latency", ctx->config.jitter_buffer_ms, NULL);

    guint latency_ms = 0;
    g_object_get(ctx->webrtcbin, "latency", &latency_ms, NULL);
    g_print("[RECEIVER] webrtcbin latency=%u ms, nack=%s, rtcp-rsize=%s\n", latency_ms,
            ctx->config.nack ? "on (video)" : "off",
            ctx->config.rtcp_rsize ? "accepted when offered" : "not answered");

    gst_bin_add(GST_BIN(ctx->pipeline), ctx->webrtcbin);
    watch_jitterbuffers(ctx->webrtcbin, ctx);

    g_signal_connect(ctx->webrtcbin, "on-new-transceiver",           G_CALLBACK(on_new_transceiver),        ctx);
    g_signal_connect(ctx->webrtcbin, "pad-added",                    G_CALLBACK(on_pad_added),              ctx);
    g_signal_connect(ctx->webrtcbin, "notify::ice-gathering-state",  G_CALLBACK(on_ice_gathering_complete), ctx);
    g_signal_connect(ctx->webrtcbin, "notify::ice-connection-state", G_CALLBACK(on_ice_state),              ctx);
    g_signal_connect(ctx->webrtcbin, "notify::connection-state",     G_CALLBACK(on_connection_state),       ctx);

    GstBus *bus = gst_element_get_bus(ctx->pipeline);
    gst_bus_add_watch(bus, bus_call, ctx);
    gst_object_unref(bus);
}

void receiver_rebuild_pipeline(AppContext *ctx) {
    g_print("[PIPELINE] Rebuilding for fresh DTLS\n");

    GstBus *old_bus = gst_element_get_bus(ctx->pipeline);
    gst_bus_remove_watch(old_bus);
    gst_object_unref(old_bus);

    gst_element_set_state(ctx->pipeline, GST_STATE_NULL);
    forget_jitterbuffers(ctx);
    gst_object_unref(ctx->pipeline);

    setup_receiver_pipeline(ctx);
    gst_element_set_state(ctx->pipeline, GST_STATE_PLAYING);
}

void receiver_play_pipeline(AppContext *ctx) {
    gst_element_set_state(ctx->pipeline, GST_STATE_PLAYING);
    g_print("[PIPELINE] Playing\n");
}

void receiver_apply_offer(AppContext *ctx, const gchar *sdp_text) {
    GstSDPMessage *sdp;
    gst_sdp_message_new(&sdp);
    gst_sdp_message_parse_buffer((guint8 *)sdp_text, strlen(sdp_text), sdp);
    log_sdp_feedback("offer", sdp);
    index_offer_ssrcs(ctx, sdp);

    GstWebRTCSessionDescription *offer =
        gst_webrtc_session_description_new(GST_WEBRTC_SDP_TYPE_OFFER, sdp);

    GstPromise *p = gst_promise_new();
    g_signal_emit_by_name(ctx->webrtcbin, "set-remote-description", offer, p);
    gst_promise_interrupt(p);
    gst_promise_unref(p);
    gst_webrtc_session_description_free(offer);

    GstPromise *answer_promise = gst_promise_new_with_change_func(on_answer_created, ctx, NULL);
    g_signal_emit_by_name(ctx->webrtcbin, "create-answer", NULL, answer_promise);
}

static const SignalingTransport *select_transport(void) {
    const char *mode = g_getenv("WEBRTC_SIGNALING");
    if (g_strcmp0(mode, "whip") == 0)
        return &signaling_whip_transport;
    g_printerr("WEBRTC_SIGNALING must be 'whip' (got '%s')\n", mode ? mode : "unset");
    return NULL;
}

static void run_app(int argc, char *argv[], gpointer user_data) {
    (void)user_data;
    gst_init(&argc, &argv);

    const char *flavor = g_getenv("CLIENT_FLAVOR");
    gboolean demo = (g_strcmp0(flavor, "demo") == 0);

    AppContext ctx = {0};
    const char *bad_variable = NULL;
    if (!receiver_config_from_env(&ctx.config, &bad_variable)) {
        g_printerr("[RECEIVER] %s='%s' is not valid (milliseconds for the jitter buffer, 0 or 1 for a flag)\n",
                   bad_variable, g_getenv(bad_variable));
        exit(1);
    }
    ctx.loop  = g_main_loop_new(NULL, FALSE);
    ctx.jitterbuffers = g_ptr_array_new_with_free_func(gst_object_unref);
    g_mutex_init(&ctx.jitterbuffers_lock);
    ctx.ssrc_media = g_hash_table_new(g_direct_hash, g_direct_equal);
    ctx.demo  = demo;
    ctx.transport = select_transport();
    if (!ctx.transport)
        exit(1);

    latency_window_reset(&ctx.decoder.window);
    if (!demo) {
        ctx.decoder.metrics_file = open_metrics_file(VIDEO_METRICS_HEADER);
        ctx.audio.metrics_file   = open_audio_metrics_file();
        video_dump_open(&ctx.decoder.dump);
        audio_dump_open(&ctx.audio.dump);
    }
    g_print("[RECEIVER] Mode: %s\n", demo ? "demo" : "benchmark");

    setup_receiver_pipeline(&ctx);

    ctx.transport->start(&ctx);

    // Every lane logs them, the original ones too: one line a second per
    // jitter buffer, and their rtx=0 is the reference the NACK lanes compare to.
    ctx.jbstats_timer_id = g_timeout_add_seconds(1, on_jbstats_tick, &ctx);

    g_main_loop_run(ctx.loop);

    g_source_remove(ctx.jbstats_timer_id);
    log_all_jitterbuffer_stats(&ctx);

    ctx.transport->stop(&ctx);

    gst_element_set_state(ctx.pipeline, GST_STATE_NULL);
    forget_jitterbuffers(&ctx);
    g_ptr_array_unref(ctx.jitterbuffers);
    g_hash_table_unref(ctx.ssrc_media);
    g_mutex_clear(&ctx.jitterbuffers_lock);
    video_dump_close(&ctx.decoder.dump);
    audio_dump_close(&ctx.audio.dump);
    gst_object_unref(ctx.pipeline);
    g_main_loop_unref(ctx.loop);
}

int main(int argc, char *argv[]) {
#ifdef __APPLE__
    return gst_macos_main((GstMainFunc)run_app, argc, argv, NULL);
#else
    run_app(argc, argv, NULL);
    return 0;
#endif
}
