#pragma once
#include <gst/gst.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <inttypes.h>
#include <limits.h>

#include "../metrics/metrics.h"
#include "dump.h"
#include "au_layout.h"

#define SEI_UUID_SIZE            16
#define SEI_TIMESTAMP_SIZE       16 // 64 bits = 16 hex characters
#define SEI_SEQ_SIZE             8  // 32 bits = 8 hex characters
#define SEI_FRAME_TYPE_SIZE      2  // frame type as 2 hex ASCII chars
#define SEI_PAYLOAD_SIZE         (SEI_UUID_SIZE + SEI_TIMESTAMP_SIZE + SEI_SEQ_SIZE + SEI_FRAME_TYPE_SIZE)
#define NAL_TYPE_SEI             0x06
#define SEI_TYPE_USER_DATA_UNREG 0x05

#ifndef NS_PER_SEC
#define NS_PER_SEC               1000000000ULL
#endif

#define STATS_INTERVAL           100

extern const uint8_t SEI_UUID[SEI_UUID_SIZE];

uint64_t realtime_now_ns(void);

bool sei_scan_avcc(const uint8_t *data, int size, uint64_t *t0_ns, uint32_t *seq, uint8_t *frame_type);
bool sei_scan_annexb(const uint8_t *data, int size, uint64_t *t0_ns, uint32_t *seq, uint8_t *frame_type);

typedef struct {
    int64_t  min_ns;
    int64_t  max_ns;
    double   sum_ns;
    int      count;
} LatencyWindow;

typedef enum { SEI_FORMAT_AVCC, SEI_FORMAT_ANNEXB } SeiFormat;

/* The metrics.csv header of every receiver that counts frames with
 * sei_latency_probe. complete says whether the access unit arrived with all
 * its slices (see au_layout.h): a partial one still gets its row, with 0. */
#define VIDEO_METRICS_HEADER "t1_ns,t0_ns,latency_ns,frame_seq,frame_type,complete"

typedef struct {
    LatencyWindow window;
    int64_t       frame_count;
    SeiFormat     format;
    FILE         *metrics_file;
    DumpContext   dump;
    LayoutHistory layouts;
    /* Set by a receiver whose demuxer pushes, on a loss, what it had gathered
     * of the access unit in progress: the access unit pushed while it is set
     * was cut short, whatever its slices say (the last one may be partial). */
    bool          input_cut;
} DecoderContext;

void latency_window_reset(LatencyWindow *w);
void latency_window_accumulate(LatencyWindow *w, int64_t latency_ns);
void latency_window_print(const char *count_label, int64_t count, const LatencyWindow *w);

GstPadProbeReturn sei_latency_probe(GstPad *pad, GstPadProbeInfo *info, gpointer user_data);

typedef struct {
    int64_t     frame_count;
    FILE       *metrics_file;
    DumpContext  dump;
} AudioDecoderContext;

GstPadProbeReturn audio_counter_probe(GstPad *pad, GstPadProbeInfo *info, gpointer user_data);
