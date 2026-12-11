#include "receiver.h"
#include <stdio.h>

void connect_audio_track_benchmark(GstBin *bin, GstPad *rtp_pad, AudioDecoderContext *audio) {
    GstElement *depay = gst_element_factory_make("rtpopusdepay", NULL);
    GstElement *dec   = gst_element_factory_make("opusdec",     NULL);
    GstElement *sink  = gst_element_factory_make("fakesink",    NULL);

    gst_bin_add_many(bin, depay, dec, sink, NULL);

    GstPad *depay_sink = gst_element_get_static_pad(depay, "sink");
    gst_pad_link(rtp_pad, depay_sink);
    gst_object_unref(depay_sink);

    GstPad *depay_src = gst_element_get_static_pad(depay, "src");
    gst_pad_add_probe(depay_src, GST_PAD_PROBE_TYPE_BUFFER, audio_counter_probe, audio, NULL);
    gst_object_unref(depay_src);

    gst_element_link_many(depay, dec, sink, NULL);

    gst_element_sync_state_with_parent(depay);
    gst_element_sync_state_with_parent(dec);
    gst_element_sync_state_with_parent(sink);
}

void connect_audio_track_demo(GstBin *bin, GstPad *rtp_pad) {
    GstElement *depay   = gst_element_factory_make("rtpopusdepay", NULL);
    GstElement *decoder = gst_element_factory_make("opusdec", NULL);
    GstElement *convert = gst_element_factory_make("audioconvert", NULL);
    GstElement *sink    = gst_element_factory_make("autoaudiosink", NULL);

    gst_bin_add_many(bin, depay, decoder, convert, sink, NULL);

    GstPad *sink_pad = gst_element_get_static_pad(depay, "sink");
    gst_pad_link(rtp_pad, sink_pad);
    gst_object_unref(sink_pad);

    gst_element_link_many(depay, decoder, convert, sink, NULL);

    gst_element_sync_state_with_parent(depay);
    gst_element_sync_state_with_parent(decoder);
    gst_element_sync_state_with_parent(convert);
    gst_element_sync_state_with_parent(sink);
}

void connect_video_track_demo(GstBin *bin, GstPad *rtp_pad) {
    GstElement *depay   = gst_element_factory_make("rtph264depay", NULL);
    GstElement *decode  = gst_element_factory_make("avdec_h264", NULL);
    GstElement *convert = gst_element_factory_make("videoconvert", NULL);
    GstElement *sink    = gst_element_factory_make("autovideosink", NULL);

    gst_bin_add_many(bin, depay, decode, convert, sink, NULL);

    GstPad *sink_pad = gst_element_get_static_pad(depay, "sink");
    gst_pad_link(rtp_pad, sink_pad);
    gst_object_unref(sink_pad);

    gst_element_link_many(depay, decode, convert, sink, NULL);

    gst_element_sync_state_with_parent(depay);
    gst_element_sync_state_with_parent(decode);
    gst_element_sync_state_with_parent(convert);
    gst_element_sync_state_with_parent(sink);
}

void connect_video_track_benchmark(GstBin *bin, GstPad *rtp_pad, AppContext *ctx) {
    GstElement *depay = gst_element_factory_make("rtph264depay", NULL);
    GstElement *parse = gst_element_factory_make("h264parse", NULL);
    GstElement *sink  = gst_element_factory_make("fakesink", NULL);

    gst_bin_add_many(bin, depay, parse, sink, NULL);

    GstPad *sink_pad = gst_element_get_static_pad(depay, "sink");
    gst_pad_link(rtp_pad, sink_pad);
    gst_object_unref(sink_pad);

    GstPad *depay_srcpad = gst_element_get_static_pad(depay, "src");
    gst_pad_add_probe(depay_srcpad, GST_PAD_PROBE_TYPE_BUFFER,
                      sei_latency_probe, &ctx->decoder, NULL);
    gst_object_unref(depay_srcpad);

    gst_element_link_many(depay, parse, sink, NULL);

    gst_element_sync_state_with_parent(depay);
    gst_element_sync_state_with_parent(parse);
    gst_element_sync_state_with_parent(sink);
}
