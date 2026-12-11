#include "decoder.h"
#ifdef __APPLE__
#include <machine/endian.h>
#include <libkern/OSByteOrder.h>
#define be64toh(x) OSSwapBigToHostInt64(x)
#define be32toh(x) OSSwapBigToHostInt32(x)
#else
#include <endian.h>
#endif
#include <stdio.h>
#include <string.h>
#include <time.h>

#define ANNEXB_SC_SIZE        4
#define ANNEXB_SC_SIZE_SHORT  3
#define SEI_HEADER_MIN   3

const uint8_t SEI_UUID[SEI_UUID_SIZE] = "benchmark-sei-ts";

_Static_assert(SEI_UUID_SIZE == AU_UUID_SIZE, "au_split matches the latency SEI by its uuid");

uint64_t realtime_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * NS_PER_SEC + (uint64_t)ts.tv_nsec;
}

static void read_sei_payload(const uint8_t *payload, uint64_t *t0_ns, uint32_t *seq, uint8_t *frame_type) {
    char ts_hex[SEI_TIMESTAMP_SIZE + 1];
    char seq_hex[SEI_SEQ_SIZE + 1];
    char ft_hex[SEI_FRAME_TYPE_SIZE + 1];
    memcpy(ts_hex,  payload + SEI_UUID_SIZE,                                          SEI_TIMESTAMP_SIZE);
    memcpy(seq_hex, payload + SEI_UUID_SIZE + SEI_TIMESTAMP_SIZE,                     SEI_SEQ_SIZE);
    memcpy(ft_hex,  payload + SEI_UUID_SIZE + SEI_TIMESTAMP_SIZE + SEI_SEQ_SIZE,      SEI_FRAME_TYPE_SIZE);
    ts_hex[SEI_TIMESTAMP_SIZE]   = '\0';
    seq_hex[SEI_SEQ_SIZE]        = '\0';
    ft_hex[SEI_FRAME_TYPE_SIZE]  = '\0';
    *t0_ns      = (uint64_t)strtoull(ts_hex,  NULL, 16);
    *seq        = (uint32_t)strtoul (seq_hex, NULL, 16);
    *frame_type = (uint8_t) strtoul (ft_hex,  NULL, 16);
}

/* Both start code lengths have to be accepted. An encoder is free to use the
 * short form for any NAL but the first of an access unit, and the latency SEI
 * is only first on non-keyframes: on a keyframe it follows SPS and PPS and
 * carries a 3-byte start code. Matching 4-byte codes alone silently loses
 * every keyframe, which reads as a stream that never sends one. */
bool sei_scan_annexb(const uint8_t *data, int size, uint64_t *t0_ns, uint32_t *seq, uint8_t *frame_type) {
    for (int i = 0; i + ANNEXB_SC_SIZE_SHORT + SEI_HEADER_MIN + (int)SEI_PAYLOAD_SIZE <= size; i++) {
        if (data[i] != 0x00 || data[i+1] != 0x00) continue;

        int nal;
        if (data[i+2] == 0x01)                                           nal = i + ANNEXB_SC_SIZE_SHORT;
        else if (data[i+2] == 0x00 && i + 3 < size && data[i+3] == 0x01) nal = i + ANNEXB_SC_SIZE;
        else continue;

        if (nal >= size || (data[nal] & 0x1F) != NAL_TYPE_SEI)          continue;
        if (nal + 1 >= size || data[nal+1] != SEI_TYPE_USER_DATA_UNREG) continue;
        if (nal + 2 >= size || data[nal+2] != SEI_PAYLOAD_SIZE)         continue;
        if (nal + 3 + (int)SEI_PAYLOAD_SIZE > size) break;
        if (memcmp(data + nal + 3, SEI_UUID, SEI_UUID_SIZE) != 0)       continue;

        read_sei_payload(data + nal + 3, t0_ns, seq, frame_type);
        return true;
    }
    return false;
}

bool sei_scan_avcc(const uint8_t *data, int size, uint64_t *t0_ns, uint32_t *seq, uint8_t *frame_type) {
    int i = 0;
    while (i + 4 <= size) {
        uint32_t nal_len_be;
        memcpy(&nal_len_be, data + i, 4);
        uint32_t nal_len = be32toh(nal_len_be);
        i += 4;

        if ((int)(i + nal_len) > size) break;

        if (nal_len >= 3 + SEI_PAYLOAD_SIZE &&
            data[i]     == NAL_TYPE_SEI             &&
            data[i + 1] == SEI_TYPE_USER_DATA_UNREG &&
            data[i + 2] == SEI_PAYLOAD_SIZE         &&
            memcmp(data + i + 3, SEI_UUID, SEI_UUID_SIZE) == 0) {
            read_sei_payload(data + i + 3, t0_ns, seq, frame_type);
            return true;
        }

        i += (int)nal_len;
    }
    return false;
}

void latency_window_reset(LatencyWindow *w) {
    w->min_ns = INT64_MAX;
    w->max_ns = INT64_MIN;
    w->sum_ns = 0.0;
    w->count  = 0;
}

void latency_window_accumulate(LatencyWindow *w, int64_t latency_ns) {
    if (latency_ns < w->min_ns) w->min_ns = latency_ns;
    if (latency_ns > w->max_ns) w->max_ns = latency_ns;
    w->sum_ns += (double)latency_ns;
    w->count++;
}

void latency_window_print(const char *count_label, int64_t count, const LatencyWindow *w) {
    if (w->count > 0) {
        fprintf(stderr,
                "[stats] %s=%" PRId64
                "  latency avg=%.1fms min=%.1fms max=%.1fms\n",
                count_label, count,
                w->sum_ns / w->count / 1e6,
                w->min_ns / 1e6,
                w->max_ns / 1e6);
    } else {
        fprintf(stderr, "[stats] %s=%" PRId64 "  (no SEI frames)\n",
                count_label, count);
    }
}

static void write_metric_row(FILE *f, uint64_t recv_ns, uint64_t t0_ns, int64_t latency_ns, uint32_t seq,
                             char frame_type, bool complete) {
    fprintf(f, "%" PRIu64 ",%" PRIu64 ",%" PRId64 ",%" PRIu32 ",%c,%d\n",
            recv_ns, t0_ns, latency_ns, seq, frame_type, complete ? 1 : 0);
    fflush(f);
}

static bool access_unit_complete(DecoderContext *ctx, const uint8_t *data, size_t size) {
    SliceLayout layout;
    au_read_slice_layout(data, size, ctx->format == SEI_FORMAT_ANNEXB, &layout);
    bool slices_complete = au_layout_complete(&ctx->layouts, &layout);
    return slices_complete && !ctx->input_cut;
}

GstPadProbeReturn audio_counter_probe(GstPad *pad, GstPadProbeInfo *info, gpointer user_data) {
    (void)pad;
    AudioDecoderContext *ctx = user_data;

    GstBuffer *buf = GST_PAD_PROBE_INFO_BUFFER(info);
    if (!buf) return GST_PAD_PROBE_OK;

    uint64_t t1_ns = realtime_now_ns();

    if (ctx->metrics_file) {
        fprintf(ctx->metrics_file, "%" PRIu64 ",%" PRId64 "\n", t1_ns, ctx->frame_count);
        fflush(ctx->metrics_file);
    }

    ctx->frame_count++;
    audio_dump_push_buffer(&ctx->dump, buf);
    return GST_PAD_PROBE_OK;
}

/* One metrics row for the access unit at data, if it carries a latency SEI. */
static void record_access_unit(DecoderContext *ctx, const uint8_t *data, size_t size, uint64_t recv_ns) {
    uint64_t t0_ns;
    uint32_t frame_seq;
    uint8_t frame_type = '?';
    bool found = (ctx->format == SEI_FORMAT_ANNEXB)
        ? sei_scan_annexb(data, (int)size, &t0_ns, &frame_seq, &frame_type)
        : sei_scan_avcc(data, (int)size, &t0_ns, &frame_seq, &frame_type);
    if (!found) return;

    int64_t latency_ns = (int64_t)(recv_ns - t0_ns);
    latency_window_accumulate(&ctx->window, latency_ns);
    bool complete = access_unit_complete(ctx, data, size);

    write_metric_row(stdout, recv_ns, t0_ns, latency_ns, frame_seq, (char)frame_type, complete);
    if (ctx->metrics_file)
        write_metric_row(ctx->metrics_file, recv_ns, t0_ns, latency_ns, frame_seq, (char)frame_type, complete);

    if (ctx->frame_count == 0)
        signal_ready();

    fprintf(stderr, "[latency] %.2f ms (%c)\n", latency_ns / 1e6, (char)frame_type);

    if (++ctx->frame_count % STATS_INTERVAL == 0) {
        latency_window_print("frames", ctx->frame_count, &ctx->window);
        latency_window_reset(&ctx->window);
    }
}

/* A buffer can hold more than one access unit (see au_split): each gets its
 * own row, with its own SEI and slices, and all of them the buffer's arrival
 * time. input_cut, when set, marks every one of them: the loss that set it
 * fell somewhere in the chain this buffer was gathered from, and which of its
 * access units it cut is not known. */
GstPadProbeReturn sei_latency_probe(GstPad *pad, GstPadProbeInfo *info, gpointer user_data) {
    (void)pad;
    DecoderContext *ctx = user_data;

    GstBuffer *buf = GST_PAD_PROBE_INFO_BUFFER(info);
    if (!buf) return GST_PAD_PROBE_OK;

    uint64_t recv_ns = realtime_now_ns();

    GstMapInfo map;
    if (!gst_buffer_map(buf, &map, GST_MAP_READ)) return GST_PAD_PROBE_OK;

    AuSpan spans[AU_MAX_UNITS];
    int units = au_split(map.data, map.size, ctx->format == SEI_FORMAT_ANNEXB, SEI_UUID, spans, AU_MAX_UNITS);
    for (int i = 0; i < units; i++)
        record_access_unit(ctx, map.data + spans[i].offset, spans[i].size, recv_ns);

    gst_buffer_unmap(buf, &map);
    video_dump_push_buffer(&ctx->dump, buf, pad);
    return GST_PAD_PROBE_OK;
}
