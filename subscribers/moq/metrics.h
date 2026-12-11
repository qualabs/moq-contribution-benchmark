#ifndef OPENMOQ_METRICS_H
#define OPENMOQ_METRICS_H

#include <stdint.h>
#include <stdio.h>

/*
 * Opens a CSV and writes its header row. Returns NULL when path is NULL or
 * the file cannot be created; every writer below tolerates a NULL file.
 */
FILE *metrics_open_video(const char *path);
FILE *metrics_open_audio(const char *path);

void metrics_write_video(FILE *file, uint64_t t1_ns, uint64_t t0_ns,
                         int64_t latency_ns, uint32_t frame_seq,
                         uint8_t frame_type);
void metrics_write_audio(FILE *file, uint64_t t1_ns, int64_t frame_index);

/* Creates the file the orchestrator polls to detect the first frame. */
void metrics_signal_ready(const char *path);

#endif /* OPENMOQ_METRICS_H */
