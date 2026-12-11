#include "media_sink.h"

#include <inttypes.h>
#include <limits.h>
#include <stdlib.h>

#include "metrics.h"
#include "sei.h"

#define STATS_INTERVAL 100

static void latency_window_reset(LatencyWindow *window)
{
    window->min_ns = INT64_MAX;
    window->max_ns = INT64_MIN;
    window->sum_ns = 0.0;
    window->count  = 0;
}

static void latency_window_accumulate(LatencyWindow *window, int64_t latency_ns)
{
    if (latency_ns < window->min_ns)
        window->min_ns = latency_ns;
    if (latency_ns > window->max_ns)
        window->max_ns = latency_ns;
    window->sum_ns += (double)latency_ns;
    window->count++;
}

static void latency_window_print(const char *count_label, int64_t count,
                                 const LatencyWindow *window)
{
    if (window->count > 0)
        fprintf(stderr,
                "[stats] %s=%" PRId64
                "  latency avg=%.1fms min=%.1fms max=%.1fms\n",
                count_label, count,
                window->sum_ns / window->count / 1e6,
                window->min_ns / 1e6,
                window->max_ns / 1e6);
    else
        fprintf(stderr, "[stats] %s=%" PRId64 "  (no SEI frames)\n",
                count_label, count);
    fflush(stderr);
}

void media_sink_open(MediaSink *sink)
{
    sink->video_metrics = metrics_open_video(getenv("METRICS_CSV_PATH"));
    sink->audio_metrics = metrics_open_audio(getenv("AUDIO_METRICS_CSV_PATH"));
    sink->video_dump    = dump_open_video(getenv("VIDEO_DUMP_PATH"));
    sink->audio_dump    = dump_open_audio(getenv("AUDIO_DUMP_PATH"));
    sink->ready_path    = getenv("READY_SIGNAL_PATH");
    latency_window_reset(&sink->window);
}

void media_sink_close(MediaSink *sink)
{
    dump_close(sink->video_dump);
    dump_close(sink->audio_dump);
    sink->video_dump = NULL;
    sink->audio_dump = NULL;

    if (sink->video_metrics)
        fclose(sink->video_metrics);
    if (sink->audio_metrics)
        fclose(sink->audio_metrics);
    sink->video_metrics = NULL;
    sink->audio_metrics = NULL;
}

void media_sink_video_config(MediaSink *sink, const uint8_t *parameter_sets,
                             size_t size)
{
    dump_push_parameter_sets(sink->video_dump, parameter_sets, size);
}

void media_sink_audio_config(MediaSink *sink, unsigned channels)
{
    dump_set_audio_channels(sink->audio_dump, channels);
}

void media_sink_video_object(MediaSink *sink, const uint8_t *payload,
                             size_t size)
{
    uint64_t     t1_ns = realtime_now_ns();
    SeiTimestamp sei;

    if (sei_scan(payload, size, &sei)) {
        int64_t latency_ns = (int64_t)(t1_ns - sei.t0_ns);

        latency_window_accumulate(&sink->window, latency_ns);

        metrics_write_video(stdout, t1_ns, sei.t0_ns, latency_ns,
                            sei.frame_seq, sei.frame_type);
        metrics_write_video(sink->video_metrics, t1_ns, sei.t0_ns, latency_ns,
                            sei.frame_seq, sei.frame_type);

        if (!sink->ready_signalled) {
            metrics_signal_ready(sink->ready_path);
            sink->ready_signalled = true;
        }

        fprintf(stderr, "[latency] %.2f ms (%c)\n",
                (double)latency_ns / 1e6, (char)sei.frame_type);
        fflush(stderr);

        sink->video_frames++;
        if (sink->video_frames % STATS_INTERVAL == 0) {
            latency_window_print("frames", sink->video_frames, &sink->window);
            latency_window_reset(&sink->window);
        }
    }

    dump_push(sink->video_dump, payload, size);
}

void media_sink_audio_object(MediaSink *sink, const uint8_t *payload,
                             size_t size)
{
    metrics_write_audio(sink->audio_metrics, realtime_now_ns(),
                        sink->audio_frames);
    sink->audio_frames++;
    dump_push(sink->audio_dump, payload, size);
}
