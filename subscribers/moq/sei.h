#ifndef OPENMOQ_SEI_H
#define OPENMOQ_SEI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint64_t t0_ns;
    uint32_t frame_seq;
    uint8_t  frame_type;
} SeiTimestamp;

uint64_t realtime_now_ns(void);

/*
 * Finds the benchmark SEI in one access unit and decodes it into *out.
 * Accepts Annex-B and length-prefixed access units. Returns false when the
 * unit carries no such SEI, leaving *out untouched.
 *
 * The payload layout must stay in sync with the injector in moq-x264
 * (latency_sei_write() in encoder/encoder.c), which both the OBS and the
 * FFmpeg publisher carry; a change on either side silently yields frames with
 * no measurable latency.
 */
bool sei_scan(const uint8_t *data, size_t size, SeiTimestamp *out);

#endif /* OPENMOQ_SEI_H */
