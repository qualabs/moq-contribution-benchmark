#ifndef OPENMOQ_DUMP_H
#define OPENMOQ_DUMP_H

#include <stddef.h>
#include <stdint.h>

/*
 * A dump writer owns a file and a writer thread, so pushing never blocks the
 * caller on disk I/O. Every writer must be released with dump_close().
 */
typedef struct DumpWriter DumpWriter;

/* Both return NULL when path is NULL or the file cannot be created. */
DumpWriter *dump_open_video(const char *path);
DumpWriter *dump_open_audio(const char *path);

void dump_close(DumpWriter *writer);

/*
 * Appends one access unit (video) or one Opus frame (audio). Video input may
 * be Annex-B or length-prefixed; it is written as Annex-B either way.
 */
void dump_push(DumpWriter *writer, const uint8_t *data, size_t size);

/*
 * Writes the H.264 parameter sets that must precede the first frame. Accepts
 * an avcC record or an Annex-B sequence. Call before the first dump_push().
 */
void dump_push_parameter_sets(DumpWriter *writer, const uint8_t *data,
                              size_t size);

/*
 * Sets the channel count advertised in OpusHead. The header is emitted with
 * the first frame, so this only takes effect before any audio is pushed.
 */
void dump_set_audio_channels(DumpWriter *writer, unsigned channels);

#endif /* OPENMOQ_DUMP_H */
