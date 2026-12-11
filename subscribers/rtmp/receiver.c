#include "decoder.h"
#include <gst/app/gstappsrc.h>
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavformat/avformat.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>

static const char *DEFAULT_LISTEN_URL = "rtmp://0.0.0.0:1935/live/stream";
#define RECONNECT_DELAY_S 2

typedef struct {
    DecoderContext decoder;
    GstElement    *pipeline;
    GstElement    *appsrc;
    GMainLoop     *loop;
    gint           done;
} AppContext;

static gboolean on_bus_message(GstBus *bus, GstMessage *msg, gpointer user_data) {
    (void)bus;
    AppContext *ctx = user_data;

    switch (GST_MESSAGE_TYPE(msg)) {
        case GST_MESSAGE_EOS:
            fprintf(stderr, "[info] end of stream\n");
            g_atomic_int_set(&ctx->done, TRUE);
            g_main_loop_quit(ctx->loop);
            break;
        case GST_MESSAGE_ERROR: {
            GError *err = NULL;
            gchar  *dbg = NULL;
            gst_message_parse_error(msg, &err, &dbg);
            fprintf(stderr, "[error] %s (debug: %s)\n", err->message, dbg ? dbg : "none");
            g_error_free(err);
            g_free(dbg);
            g_atomic_int_set(&ctx->done, TRUE);
            g_main_loop_quit(ctx->loop);
            break;
        }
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
            if (GST_IS_PIPELINE(GST_MESSAGE_SRC(msg))) {
                GstState old_state, new_state, pending;
                gst_message_parse_state_changed(msg, &old_state, &new_state, &pending);
                fprintf(stderr, "[state] %s -> %s\n",
                        gst_element_state_get_name(old_state),
                        gst_element_state_get_name(new_state));
            }
            break;
        default:
            break;
    }
    return TRUE;
}

static AVFormatContext *accept_connection(const char *url) {
    while (true) {
        AVDictionary *opts = NULL;
        av_dict_set(&opts, "listen", "1", 0);
        fprintf(stderr, "[info] waiting for publisher on %s\n", url);

        AVFormatContext *fmt_ctx = NULL;
        int ret = avformat_open_input(&fmt_ctx, url, NULL, &opts);
        av_dict_free(&opts);

        if (ret < 0) {
            char errbuf[128];
            av_strerror(ret, errbuf, sizeof(errbuf));
            fprintf(stderr, "[error] avformat_open_input: %s\n", errbuf);
            sleep(RECONNECT_DELAY_S);
            continue;
        }

        ret = avformat_find_stream_info(fmt_ctx, NULL);
        if (ret < 0) {
            avformat_close_input(&fmt_ctx);
            sleep(RECONNECT_DELAY_S);
            continue;
        }

        return fmt_ctx;
    }
}

static int find_video_stream(const AVFormatContext *fmt_ctx) {
    for (unsigned i = 0; i < fmt_ctx->nb_streams; i++) {
        if (fmt_ctx->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO)
            return (int)i;
    }
    return -1;
}

typedef struct {
    AppContext      *app_ctx;
    AVFormatContext *fmt_ctx;
    AVBSFContext    *bsf_ctx;
    int              video_idx;
} FeedThreadArgs;

static void *feed_thread(void *arg) {
    FeedThreadArgs *args      = arg;
    AppContext      *app_ctx  = args->app_ctx;
    AVFormatContext *fmt_ctx  = args->fmt_ctx;
    AVBSFContext    *bsf_ctx  = args->bsf_ctx;
    int              video_idx = args->video_idx;
    free(args);

    AVPacket *pkt     = av_packet_alloc();
    AVPacket *bsf_pkt = av_packet_alloc();
    int pushed = 0;

    while (!g_atomic_int_get(&app_ctx->done) && av_read_frame(fmt_ctx, pkt) >= 0) {
        if (pkt->stream_index != video_idx) {
            av_packet_unref(pkt);
            continue;
        }

        av_bsf_send_packet(bsf_ctx, pkt);
        while (av_bsf_receive_packet(bsf_ctx, bsf_pkt) == 0) {
            GstBuffer *buf = gst_buffer_new_allocate(NULL, bsf_pkt->size, NULL);
            GstMapInfo map;
            gst_buffer_map(buf, &map, GST_MAP_WRITE);
            memcpy(map.data, bsf_pkt->data, bsf_pkt->size);
            gst_buffer_unmap(buf, &map);

            GstFlowReturn ret = gst_app_src_push_buffer(GST_APP_SRC(app_ctx->appsrc), buf);
            av_packet_unref(bsf_pkt);
            if (ret != GST_FLOW_OK) {
                fprintf(stderr, "[warn] appsrc push failed after %d packets\n", pushed);
                g_atomic_int_set(&app_ctx->done, TRUE);
                goto done;
            }
            pushed++;
        }
    }

done:
    fprintf(stderr, "[info] feed thread pushed %d packets\n", pushed);
    gst_app_src_end_of_stream(GST_APP_SRC(app_ctx->appsrc));
    av_packet_free(&bsf_pkt);
    av_packet_free(&pkt);
    av_bsf_free(&bsf_ctx);
    avformat_close_input(&fmt_ctx);
    return NULL;
}

static AVBSFContext *annexb_bsf_init(const AVCodecParameters *par) {
    const AVBitStreamFilter *bsf = av_bsf_get_by_name("h264_mp4toannexb");
    AVBSFContext *bsf_ctx = NULL;
    av_bsf_alloc(bsf, &bsf_ctx);
    avcodec_parameters_copy(bsf_ctx->par_in, par);
    av_bsf_init(bsf_ctx);
    return bsf_ctx;
}

static void run_session(AppContext *ctx, AVFormatContext *fmt_ctx, int video_idx) {
    const AVCodecParameters *par = fmt_ctx->streams[video_idx]->codecpar;

    AVBSFContext *bsf_ctx = annexb_bsf_init(par);

    ctx->appsrc = gst_element_factory_make("appsrc", NULL);
    GstElement *parse = gst_element_factory_make("h264parse", NULL);
    GstElement *sink  = gst_element_factory_make("fakesink", NULL);

    if (!ctx->appsrc || !parse || !sink) {
        fprintf(stderr, "[error] pipeline element creation failed\n");
        av_bsf_free(&bsf_ctx);
        avformat_close_input(&fmt_ctx);
        return;
    }

    GstCaps *caps = gst_caps_new_simple("video/x-h264",
        "stream-format", G_TYPE_STRING, "byte-stream",
        "alignment",     G_TYPE_STRING, "au",
        "width",         G_TYPE_INT,    par->width,
        "height",        G_TYPE_INT,    par->height,
        NULL);

    g_object_set(ctx->appsrc,
        "caps",        caps,
        "format",      GST_FORMAT_BYTES,
        "is-live",     TRUE,
        "stream-type", GST_APP_STREAM_TYPE_STREAM,
        "block",       TRUE,
        NULL);
    gst_caps_unref(caps);

    ctx->pipeline = gst_pipeline_new("rtmp-subscriber");
    gst_bin_add_many(GST_BIN(ctx->pipeline), ctx->appsrc, parse, sink, NULL);
    gst_element_link_many(ctx->appsrc, parse, sink, NULL);

    GstPad *appsrc_srcpad = gst_element_get_static_pad(ctx->appsrc, "src");
    gst_pad_add_probe(appsrc_srcpad, GST_PAD_PROBE_TYPE_BUFFER,
                      sei_latency_probe, &ctx->decoder, NULL);
    gst_object_unref(appsrc_srcpad);

    GstBus *bus = gst_element_get_bus(ctx->pipeline);
    gst_bus_add_watch(bus, on_bus_message, ctx);
    gst_object_unref(bus);

    g_atomic_int_set(&ctx->done, FALSE);
    gst_element_set_state(ctx->pipeline, GST_STATE_PLAYING);

    FeedThreadArgs *feed_args = malloc(sizeof(FeedThreadArgs));
    if (!feed_args) {
        fprintf(stderr, "[error] malloc failed\n");
        gst_element_set_state(ctx->pipeline, GST_STATE_NULL);
        gst_object_unref(ctx->pipeline);
        ctx->pipeline = NULL;
        avformat_close_input(&fmt_ctx);
        return;
    }

    feed_args->app_ctx   = ctx;
    feed_args->fmt_ctx   = fmt_ctx;
    feed_args->bsf_ctx   = bsf_ctx;
    feed_args->video_idx = video_idx;

    pthread_t tid;
    pthread_create(&tid, NULL, feed_thread, feed_args);
    g_main_loop_run(ctx->loop);
    pthread_join(tid, NULL);

    gst_element_set_state(ctx->pipeline, GST_STATE_NULL);
    gst_object_unref(ctx->pipeline);
    ctx->pipeline = NULL;
}

int main(int argc, char *argv[]) {
    gst_init(&argc, &argv);
    setvbuf(stdout, NULL, _IOLBF, 0);

    const char *url = getenv("RTMP_LISTEN_URL");
    if (!url)
        url = DEFAULT_LISTEN_URL;

    AppContext ctx = {0};
    latency_window_reset(&ctx.decoder.window);
    ctx.decoder.format       = SEI_FORMAT_ANNEXB;
    ctx.decoder.metrics_file = open_metrics_file(VIDEO_METRICS_HEADER);
    video_dump_open(&ctx.decoder.dump);
    ctx.loop = g_main_loop_new(NULL, FALSE);

    while (TRUE) {
        AVFormatContext *fmt_ctx = accept_connection(url);

        int video_idx = find_video_stream(fmt_ctx);
        if (video_idx < 0) {
            fprintf(stderr, "[error] no video stream found\n");
            avformat_close_input(&fmt_ctx);
            sleep(RECONNECT_DELAY_S);
            continue;
        }

        fprintf(stderr, "[info] publisher connected\n");
        run_session(&ctx, fmt_ctx, video_idx);
        fprintf(stderr, "[info] publisher disconnected\n");
    }

    g_main_loop_unref(ctx.loop);
    return 0;
}
