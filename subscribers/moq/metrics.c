#include "metrics.h"

#include <inttypes.h>

#include "log.h"

static FILE *open_csv(const char *path, const char *header)
{
    FILE *file;

    if (!path)
        return NULL;

    file = fopen(path, "w");
    if (!file) {
        log_warn("cannot create metrics file %s\n", path);
        return NULL;
    }

    fprintf(file, "%s\n", header);
    fflush(file);
    return file;
}

FILE *metrics_open_video(const char *path)
{
    return open_csv(path, "t1_ns,t0_ns,latency_ns,frame_seq,frame_type");
}

FILE *metrics_open_audio(const char *path)
{
    return open_csv(path, "t1_ns,frame_index");
}

void metrics_write_video(FILE *file, uint64_t t1_ns, uint64_t t0_ns,
                         int64_t latency_ns, uint32_t frame_seq,
                         uint8_t frame_type)
{
    if (!file)
        return;

    fprintf(file, "%" PRIu64 ",%" PRIu64 ",%" PRId64 ",%" PRIu32 ",%c\n",
            t1_ns, t0_ns, latency_ns, frame_seq, (char)frame_type);
    fflush(file);
}

void metrics_write_audio(FILE *file, uint64_t t1_ns, int64_t frame_index)
{
    if (!file)
        return;

    fprintf(file, "%" PRIu64 ",%" PRId64 "\n", t1_ns, frame_index);
    fflush(file);
}

void metrics_signal_ready(const char *path)
{
    FILE *file;

    if (!path)
        return;

    file = fopen(path, "w");
    if (file)
        fclose(file);
}
