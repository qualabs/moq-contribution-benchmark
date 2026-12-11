#pragma once
#include "decoder.h"
#include "receiver_config.h"
#include <gst/gst.h>
#include <libsoup/soup.h>

typedef struct AppContext AppContext;

typedef struct {
    void (*start)(AppContext *ctx);
    void (*stop)(AppContext *ctx);
    void (*send_answer)(AppContext *ctx, const gchar *sdp);
} SignalingTransport;

struct AppContext {
    DecoderContext            decoder;
    AudioDecoderContext       audio;
    GstElement               *pipeline;
    GstElement               *webrtcbin;
    GMainLoop                *loop;
    const SignalingTransport *transport;
    gboolean                  demo;
    ReceiverConfig            config;

    // Every jitter buffer rtpbin made, ref'd, for the [JBSTATS] lines.
    // new-jitterbuffer may fire on a streaming thread, so it takes the lock.
    GPtrArray                *jitterbuffers;
    GMutex                    jitterbuffers_lock;
    // SSRC (guint) -> m-line kind ("video", "audio", interned), from the
    // publisher's offer, so a jitter buffer's log lines name their stream.
    GHashTable               *ssrc_media;
    guint                     jbstats_timer_id;

    SoupWebsocketConnection  *ws;
    SoupSession              *soup_session;
    gchar                    *signaling_url;
    gboolean                  ws_connected_once;
    guint                     liveness_timer_id;
    gint64                    last_pong_us;

    SoupServer               *whip_server;
    SoupServerMessage        *whip_request;
};

extern const SignalingTransport signaling_whip_transport;

void receiver_apply_offer(AppContext *ctx, const gchar *sdp_text);
void receiver_rebuild_pipeline(AppContext *ctx);
void receiver_play_pipeline(AppContext *ctx);

void connect_audio_track_demo(GstBin *bin, GstPad *rtp_pad);
void connect_audio_track_benchmark(GstBin *bin, GstPad *rtp_pad, AudioDecoderContext *audio);
void connect_video_track_demo(GstBin *bin, GstPad *rtp_pad);
void connect_video_track_benchmark(GstBin *bin, GstPad *rtp_pad, AppContext *ctx);
