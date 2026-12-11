#include "dump.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static GstBuffer DUMP_STOP_SENTINEL;
#define DUMP_STOP (&DUMP_STOP_SENTINEL)

static const uint8_t ANNEXB_START_CODE[4] = {0, 0, 0, 1};

static void write_as_annexb(FILE *f, const uint8_t *data, size_t size) {
    if (size >= 4 &&
        data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 1) {
        fwrite(data, 1, size, f);
        return;
    }
    size_t i = 0;
    while (i + 4 <= size) {
        uint32_t nal_size = ((uint32_t)data[i]   << 24) | ((uint32_t)data[i+1] << 16) |
                            ((uint32_t)data[i+2] <<  8) |  (uint32_t)data[i+3];
        i += 4;
        if (i + nal_size > size) break;
        fwrite(ANNEXB_START_CODE, 1, 4, f);
        fwrite(data + i, 1, nal_size, f);
        i += nal_size;
    }
}

static gpointer video_dump_writer(gpointer data) {
    DumpContext *dump = data;
    GstBuffer *buf;
    while ((buf = g_async_queue_pop(dump->queue)) != DUMP_STOP) {
        GstMapInfo map;
        if (gst_buffer_map(buf, &map, GST_MAP_READ)) {
            write_as_annexb(dump->file, map.data, map.size);
            gst_buffer_unmap(buf, &map);
        }
        gst_buffer_unref(buf);
    }
    fflush(dump->file);
    return NULL;
}

#define OGG_SERIAL         0x4D4F5142U
#define OPUS_PRE_SKIP      3840
#define OPUS_FRAME_SAMPLES 960
#define OPUS_SAMPLE_RATE   48000
#define OPUS_CHANNELS      1

static uint32_t ogg_crc_table[256];

static void ogg_init_crc_table(void) {
    for (int i = 0; i < 256; i++) {
        uint32_t v = (uint32_t)i << 24;
        for (int j = 0; j < 8; j++)
            v = (v & 0x80000000u) ? ((v << 1) ^ 0x04C11DB7u) : (v << 1);
        ogg_crc_table[i] = v;
    }
}

static void ogg_write_page(FILE *f, uint8_t flags, int64_t granule,
                            uint32_t seqno, const uint8_t *payload, size_t size) {
    uint8_t segs[256];
    int nseg = 0;
    size_t rem = size;
    while (rem >= 255) { segs[nseg++] = 255; rem -= 255; }
    segs[nseg++] = (uint8_t)rem;

    uint8_t hdr[27] = {'O','g','g','S', 0, flags,
                        0,0,0,0,0,0,0,0,
                        0,0,0,0,
                        0,0,0,0,
                        0,0,0,0,
                        (uint8_t)nseg};
    int64_t g = granule;
    for (int i = 0; i < 8; i++, g >>= 8) hdr[6  + i] = (uint8_t)g;
    uint32_t s = OGG_SERIAL;
    for (int i = 0; i < 4; i++, s >>= 8) hdr[14 + i] = (uint8_t)s;
    uint32_t q = seqno;
    for (int i = 0; i < 4; i++, q >>= 8) hdr[18 + i] = (uint8_t)q;

    uint32_t crc = 0;
    for (int i = 0; i < 27;    i++) crc = (crc << 8) ^ ogg_crc_table[((crc >> 24) & 0xFF) ^ hdr[i]];
    for (int i = 0; i < nseg;  i++) crc = (crc << 8) ^ ogg_crc_table[((crc >> 24) & 0xFF) ^ segs[i]];
    for (size_t i = 0; i < size; i++) crc = (crc << 8) ^ ogg_crc_table[((crc >> 24) & 0xFF) ^ payload[i]];

    hdr[22] = (uint8_t)crc; hdr[23] = (uint8_t)(crc >> 8);
    hdr[24] = (uint8_t)(crc >> 16); hdr[25] = (uint8_t)(crc >> 24);

    fwrite(hdr, 1, 27, f);
    fwrite(segs, 1, (size_t)nseg, f);
    fwrite(payload, 1, size, f);
}

static void ogg_write_headers(FILE *f) {
    uint8_t head[19] = {
        'O','p','u','s','H','e','a','d', 1, OPUS_CHANNELS,
        (uint8_t)OPUS_PRE_SKIP, (uint8_t)(OPUS_PRE_SKIP >> 8),
        (uint8_t)OPUS_SAMPLE_RATE, (uint8_t)(OPUS_SAMPLE_RATE >> 8),
        (uint8_t)(OPUS_SAMPLE_RATE >> 16), (uint8_t)(OPUS_SAMPLE_RATE >> 24),
        0, 0, 0
    };
    static const uint8_t tags[16] = {
        'O','p','u','s','T','a','g','s', 0,0,0,0, 0,0,0,0
    };
    ogg_write_page(f, 0x02, 0, 0, head, sizeof(head));
    ogg_write_page(f, 0x00, 0, 1, tags, sizeof(tags));
}

static gpointer audio_dump_writer(gpointer data) {
    DumpContext *dump = data;
    GstBuffer *buf;
    while ((buf = g_async_queue_pop(dump->queue)) != DUMP_STOP) {
        GstMapInfo map;
        if (gst_buffer_map(buf, &map, GST_MAP_READ)) {
            dump->ogg_granule += OPUS_FRAME_SAMPLES;
            ogg_write_page(dump->file, 0x00, dump->ogg_granule,
                           dump->ogg_seqno++, map.data, map.size);
            gst_buffer_unmap(buf, &map);
        }
        gst_buffer_unref(buf);
    }
    fflush(dump->file);
    return NULL;
}

static void dump_open(DumpContext *dump, const char *env_var,
                      const char *thread_name, GThreadFunc writer) {
    const char *path = getenv(env_var);
    if (!path) return;
    dump->file = fopen(path, "wb");
    if (!dump->file) {
        fprintf(stderr, "[warn] cannot open dump %s: %s\n", env_var, path);
        return;
    }
    dump->queue  = g_async_queue_new_full((GDestroyNotify)gst_buffer_unref);
    dump->thread = g_thread_new(thread_name, writer, dump);
}

static void dump_close(DumpContext *dump) {
    if (!dump->queue) return;
    g_async_queue_push(dump->queue, DUMP_STOP);
    g_thread_join(dump->thread);
    g_async_queue_unref(dump->queue);
    fclose(dump->file);
    dump->queue  = NULL;
    dump->thread = NULL;
    dump->file   = NULL;
}

static void push_sps_pps_from_caps(DumpContext *dump, GstPad *pad) {
    GstCaps *caps = gst_pad_get_current_caps(pad);
    if (!caps) return;

    const GstStructure *s = gst_caps_get_structure(caps, 0);
    GstBuffer *codec_buf = NULL;
    gst_structure_get(s, "codec_data", GST_TYPE_BUFFER, &codec_buf, NULL);
    gst_caps_unref(caps);
    if (!codec_buf) return;

    GstMapInfo map;
    if (!gst_buffer_map(codec_buf, &map, GST_MAP_READ)) {
        gst_buffer_unref(codec_buf);
        return;
    }

    const uint8_t *d = map.data;
    size_t size = map.size;
    GByteArray *annexb = g_byte_array_new();
    static const uint8_t SC[4] = {0, 0, 0, 1};
    size_t i = 5;

    int numSPS = (i < size) ? (d[i++] & 0x1F) : 0;
    for (int n = 0; n < numSPS && i + 2 <= size; n++) {
        uint16_t len = ((uint16_t)d[i] << 8) | d[i+1]; i += 2;
        if (i + len > size) break;
        g_byte_array_append(annexb, SC, 4);
        g_byte_array_append(annexb, d + i, len);
        i += len;
    }
    int numPPS = (i < size) ? d[i++] : 0;
    for (int n = 0; n < numPPS && i + 2 <= size; n++) {
        uint16_t len = ((uint16_t)d[i] << 8) | d[i+1]; i += 2;
        if (i + len > size) break;
        g_byte_array_append(annexb, SC, 4);
        g_byte_array_append(annexb, d + i, len);
        i += len;
    }
    gst_buffer_unmap(codec_buf, &map);
    gst_buffer_unref(codec_buf);

    gsize len = annexb->len;
    if (len > 0) {
        gpointer data = g_byte_array_free(annexb, FALSE);
        g_async_queue_push(dump->queue, gst_buffer_new_wrapped(data, len));
    } else {
        g_byte_array_free(annexb, TRUE);
    }
}

void video_dump_open(DumpContext *dump) {
    dump_open(dump, "VIDEO_DUMP_PATH", "video-dump", video_dump_writer);
}

void video_dump_close(DumpContext *dump) {
    dump_close(dump);
}

void video_dump_push_buffer(DumpContext *dump, GstBuffer *buf, GstPad *pad) {
    if (!dump->queue) return;
    if (!dump->sps_written) {
        push_sps_pps_from_caps(dump, pad);
        dump->sps_written = TRUE;
    }
    g_async_queue_push(dump->queue, gst_buffer_ref(buf));
}

void audio_dump_open(DumpContext *dump) {
    const char *path = getenv("AUDIO_DUMP_PATH");
    if (!path) return;
    dump->file = fopen(path, "wb");
    if (!dump->file) {
        fprintf(stderr, "[warn] cannot open dump AUDIO_DUMP_PATH: %s\n", path);
        return;
    }
    ogg_init_crc_table();
    ogg_write_headers(dump->file);
    dump->ogg_seqno   = 2;
    dump->ogg_granule = OPUS_PRE_SKIP;
    dump->queue  = g_async_queue_new_full((GDestroyNotify)gst_buffer_unref);
    dump->thread = g_thread_new("audio-dump", audio_dump_writer, dump);
}

void audio_dump_close(DumpContext *dump) {
    dump_close(dump);
}

void audio_dump_push_buffer(DumpContext *dump, GstBuffer *buf) {
    if (!dump->queue) return;
    g_async_queue_push(dump->queue, gst_buffer_ref(buf));
}
