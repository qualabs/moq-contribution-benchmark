#include "dump.h"

#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "log.h"

#define OGG_SERIAL            0x4D4F5142U
#define OGG_MAX_PAGE_BYTES    65025
#define OPUS_PRE_SKIP         3840
#define OPUS_FRAME_SAMPLES    960
#define OPUS_SAMPLE_RATE      48000
#define OPUS_DEFAULT_CHANNELS 2
#define MAX_PARAMETER_SETS    1024
#define AVCC_HEADER_SIZE      5

typedef enum { DUMP_VIDEO, DUMP_AUDIO } DumpKind;

typedef struct DumpChunk {
    struct DumpChunk *next;
    size_t            size;
    uint8_t           data[];
} DumpChunk;

struct DumpWriter {
    DumpKind        kind;
    FILE           *file;
    pthread_t       thread;
    pthread_mutex_t mutex;
    pthread_cond_t  cond;
    DumpChunk      *head;
    DumpChunk      *tail;
    bool            stopping;

    /* Audio state, all owned by the writer thread once headers are out. */
    uint32_t ogg_seqno;
    int64_t  ogg_granule;
    uint8_t  opus_channels;
    bool     opus_headers_written;
};

static const uint8_t ANNEXB_START_CODE[4] = {0, 0, 0, 1};

static bool starts_with_start_code(const uint8_t *data, size_t size)
{
    if (size < 4 || data[0] != 0 || data[1] != 0)
        return false;
    return data[2] == 1 || (data[2] == 0 && data[3] == 1);
}

static void write_as_annexb(FILE *file, const uint8_t *data, size_t size)
{
    size_t i = 0;

    if (starts_with_start_code(data, size)) {
        fwrite(data, 1, size, file);
        return;
    }

    while (i + 4 <= size) {
        uint32_t nal_size = ((uint32_t)data[i] << 24) |
                            ((uint32_t)data[i + 1] << 16) |
                            ((uint32_t)data[i + 2] << 8) |
                            (uint32_t)data[i + 3];

        i += 4;
        if (nal_size == 0 || nal_size > size - i)
            break;

        fwrite(ANNEXB_START_CODE, 1, sizeof(ANNEXB_START_CODE), file);
        fwrite(data + i, 1, nal_size, file);
        i += nal_size;
    }
}

static uint32_t ogg_crc_table[256];

static void ogg_init_crc_table(void)
{
    for (unsigned i = 0; i < 256; i++) {
        uint32_t value = i << 24;

        for (int bit = 0; bit < 8; bit++)
            value = (value & 0x80000000u) ? ((value << 1) ^ 0x04C11DB7u)
                                          : (value << 1);
        ogg_crc_table[i] = value;
    }
}

static uint32_t ogg_crc(const uint8_t *data, size_t size, uint32_t crc)
{
    for (size_t i = 0; i < size; i++)
        crc = (crc << 8) ^ ogg_crc_table[((crc >> 24) & 0xFF) ^ data[i]];
    return crc;
}

static void ogg_write_page(FILE *file, uint8_t flags, int64_t granule,
                           uint32_t seqno, const uint8_t *payload, size_t size)
{
    uint8_t  segments[255];
    uint8_t  header[27] = {'O', 'g', 'g', 'S', 0, flags};
    int      segment_count = 0;
    size_t   remaining = size;
    uint64_t serial = OGG_SERIAL;
    uint32_t crc;

    if (size > OGG_MAX_PAGE_BYTES)
        return;

    while (remaining >= 255) {
        segments[segment_count++] = 255;
        remaining -= 255;
    }
    segments[segment_count++] = (uint8_t)remaining;
    header[26] = (uint8_t)segment_count;

    for (int i = 0; i < 8; i++, granule >>= 8)
        header[6 + i] = (uint8_t)granule;
    for (int i = 0; i < 4; i++, serial >>= 8)
        header[14 + i] = (uint8_t)serial;
    for (int i = 0; i < 4; i++, seqno >>= 8)
        header[18 + i] = (uint8_t)seqno;

    crc = ogg_crc(header, sizeof(header), 0);
    crc = ogg_crc(segments, (size_t)segment_count, crc);
    crc = ogg_crc(payload, size, crc);
    for (int i = 0; i < 4; i++, crc >>= 8)
        header[22 + i] = (uint8_t)crc;

    fwrite(header, 1, sizeof(header), file);
    fwrite(segments, 1, (size_t)segment_count, file);
    fwrite(payload, 1, size, file);
}

static void ogg_write_opus_headers(FILE *file, uint8_t channels)
{
    uint8_t head[19] = {
        'O', 'p', 'u', 's', 'H', 'e', 'a', 'd', 1, channels,
        (uint8_t)OPUS_PRE_SKIP, (uint8_t)(OPUS_PRE_SKIP >> 8),
        (uint8_t)OPUS_SAMPLE_RATE, (uint8_t)(OPUS_SAMPLE_RATE >> 8),
        (uint8_t)(OPUS_SAMPLE_RATE >> 16), (uint8_t)(OPUS_SAMPLE_RATE >> 24),
        0, 0, 0
    };
    static const uint8_t tags[16] = {'O', 'p', 'u', 's', 'T', 'a', 'g', 's'};

    ogg_write_page(file, 0x02, 0, 0, head, sizeof(head));
    ogg_write_page(file, 0x00, 0, 1, tags, sizeof(tags));
}

static void write_audio_page(DumpWriter *writer, const DumpChunk *chunk)
{
    if (!writer->opus_headers_written) {
        uint8_t channels;

        pthread_mutex_lock(&writer->mutex);
        channels = writer->opus_channels;
        pthread_mutex_unlock(&writer->mutex);

        ogg_write_opus_headers(writer->file, channels);
        writer->opus_headers_written = true;
    }

    writer->ogg_granule += OPUS_FRAME_SAMPLES;
    ogg_write_page(writer->file, 0x00, writer->ogg_granule,
                   writer->ogg_seqno++, chunk->data, chunk->size);
}

static DumpChunk *pop_chunk(DumpWriter *writer)
{
    DumpChunk *chunk;

    pthread_mutex_lock(&writer->mutex);
    while (!writer->head && !writer->stopping)
        pthread_cond_wait(&writer->cond, &writer->mutex);

    chunk = writer->head;
    if (chunk) {
        writer->head = chunk->next;
        if (!writer->head)
            writer->tail = NULL;
    }
    pthread_mutex_unlock(&writer->mutex);

    return chunk;
}

static void *writer_loop(void *arg)
{
    DumpWriter *writer = arg;
    DumpChunk  *chunk;

    while ((chunk = pop_chunk(writer)) != NULL) {
        if (writer->kind == DUMP_VIDEO)
            write_as_annexb(writer->file, chunk->data, chunk->size);
        else
            write_audio_page(writer, chunk);
        free(chunk);

        /* Keep the file complete on disk: a run cut short by SIGKILL or a
         * container stop would otherwise lose whatever stdio still held. */
        fflush(writer->file);
    }

    fflush(writer->file);
    return NULL;
}

static DumpWriter *dump_open(const char *path, DumpKind kind)
{
    DumpWriter *writer;
    FILE       *file;

    if (!path)
        return NULL;

    file = fopen(path, "wb");
    if (!file) {
        log_warn("cannot create dump %s\n", path);
        return NULL;
    }

    writer = calloc(1, sizeof(*writer));
    if (!writer) {
        fclose(file);
        return NULL;
    }

    writer->kind = kind;
    writer->file = file;
    pthread_mutex_init(&writer->mutex, NULL);
    pthread_cond_init(&writer->cond, NULL);

    if (kind == DUMP_AUDIO) {
        ogg_init_crc_table();
        writer->opus_channels = OPUS_DEFAULT_CHANNELS;
        writer->ogg_seqno     = 2;
        writer->ogg_granule   = OPUS_PRE_SKIP;
    }

    if (pthread_create(&writer->thread, NULL, writer_loop, writer) != 0) {
        log_warn("cannot start dump writer for %s\n", path);
        pthread_cond_destroy(&writer->cond);
        pthread_mutex_destroy(&writer->mutex);
        fclose(file);
        free(writer);
        return NULL;
    }

    return writer;
}

DumpWriter *dump_open_video(const char *path)
{
    return dump_open(path, DUMP_VIDEO);
}

DumpWriter *dump_open_audio(const char *path)
{
    return dump_open(path, DUMP_AUDIO);
}

void dump_set_audio_channels(DumpWriter *writer, unsigned channels)
{
    if (!writer || writer->kind != DUMP_AUDIO ||
        channels == 0 || channels > 255)
        return;

    pthread_mutex_lock(&writer->mutex);
    writer->opus_channels = (uint8_t)channels;
    pthread_mutex_unlock(&writer->mutex);
}

void dump_push(DumpWriter *writer, const uint8_t *data, size_t size)
{
    DumpChunk *chunk;

    if (!writer || !data || size == 0)
        return;

    chunk = malloc(sizeof(*chunk) + size);
    if (!chunk)
        return;
    chunk->next = NULL;
    chunk->size = size;
    memcpy(chunk->data, data, size);

    pthread_mutex_lock(&writer->mutex);
    if (writer->tail)
        writer->tail->next = chunk;
    else
        writer->head = chunk;
    writer->tail = chunk;
    pthread_cond_signal(&writer->cond);
    pthread_mutex_unlock(&writer->mutex);
}

/*
 * Copies one array of 16-bit length-prefixed NALs into out as Annex-B.
 * Returns false when either buffer runs out, leaving *written at the last
 * complete NAL so the caller can still emit what it has.
 */
static bool append_nal_array(const uint8_t *data, size_t size, size_t *offset,
                             unsigned count, uint8_t *out, size_t out_size,
                             size_t *written)
{
    for (unsigned i = 0; i < count; i++) {
        size_t len;

        if (*offset + 2 > size)
            return false;
        len = ((size_t)data[*offset] << 8) | data[*offset + 1];
        *offset += 2;

        if (len > size - *offset)
            return false;
        if (sizeof(ANNEXB_START_CODE) + len > out_size - *written)
            return false;

        memcpy(out + *written, ANNEXB_START_CODE, sizeof(ANNEXB_START_CODE));
        *written += sizeof(ANNEXB_START_CODE);
        memcpy(out + *written, data + *offset, len);
        *written += len;
        *offset  += len;
    }

    return true;
}

void dump_push_parameter_sets(DumpWriter *writer, const uint8_t *data,
                              size_t size)
{
    uint8_t  annexb[MAX_PARAMETER_SETS];
    size_t   written = 0;
    size_t   offset  = AVCC_HEADER_SIZE + 1;
    unsigned sps_count;

    if (!writer || !data || size == 0)
        return;

    /* An Annex-B sequence is already in the wire format the dump wants. */
    if (starts_with_start_code(data, size)) {
        dump_push(writer, data, size);
        return;
    }

    if (size <= AVCC_HEADER_SIZE)
        return;

    sps_count = data[AVCC_HEADER_SIZE] & 0x1F;
    if (append_nal_array(data, size, &offset, sps_count, annexb,
                         sizeof(annexb), &written) &&
        offset < size) {
        unsigned pps_count = data[offset++];

        append_nal_array(data, size, &offset, pps_count, annexb,
                         sizeof(annexb), &written);
    }

    /* One chunk: dump_push re-frames whatever it is handed, so a bare NAL
     * pushed on its own would be misread as length-prefixed data. */
    if (written > 0)
        dump_push(writer, annexb, written);
}

void dump_close(DumpWriter *writer)
{
    if (!writer)
        return;

    pthread_mutex_lock(&writer->mutex);
    writer->stopping = true;
    pthread_cond_signal(&writer->cond);
    pthread_mutex_unlock(&writer->mutex);

    pthread_join(writer->thread, NULL);

    pthread_cond_destroy(&writer->cond);
    pthread_mutex_destroy(&writer->mutex);
    fclose(writer->file);
    free(writer);
}
