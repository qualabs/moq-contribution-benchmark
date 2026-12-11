#ifndef OPENMOQ_MEDIA_SINK_H
#define OPENMOQ_MEDIA_SINK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "dump.h"

/* Rolling latency over the last STATS_INTERVAL frames, for the [stats] line. */
typedef struct {
    int64_t min_ns;
    int64_t max_ns;
    double  sum_ns;
    int     count;
} LatencyWindow;

/*
 * Where received media lands: the latency CSV, the audio frame CSV, and the
 * video and audio dumps. Paths come from the environment; every output is
 * optional and a missing path disables it.
 */
typedef struct {
    FILE       *video_metrics;
    FILE       *audio_metrics;
    DumpWriter *video_dump;
    DumpWriter *audio_dump;
    const char *ready_path;
    LatencyWindow window;
    int64_t     video_frames;
    int64_t     audio_frames;
    bool        ready_signalled;
} MediaSink;

void media_sink_open(MediaSink *sink);
void media_sink_close(MediaSink *sink);

/* Decoder configuration from the catalog, applied before the first frame. */
void media_sink_video_config(MediaSink *sink, const uint8_t *parameter_sets,
                             size_t size);
void media_sink_audio_config(MediaSink *sink, unsigned channels);

/*
 * One access unit. Latency and frame sequence are taken from the benchmark
 * SEI; a unit without one is still dumped, just not measured.
 */
void media_sink_video_object(MediaSink *sink, const uint8_t *payload,
                             size_t size);
void media_sink_audio_object(MediaSink *sink, const uint8_t *payload,
                             size_t size);

#endif /* OPENMOQ_MEDIA_SINK_H */
