#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Whether a received access unit carries every slice its picture was encoded
 * with. The publishers' x264 runs sliced threads (tune zerolatency), so each
 * picture is cut into the same slices, at the same first_mb_in_slice, frame
 * after frame. A transport that loses packets loses whole slices (RTP: the
 * depayloader drops a NAL with a missing fragment) or cuts the access unit
 * short (MPEG-TS: tsdemux pushes what it has gathered), and either way the
 * slice layout of that access unit differs from the stream's usual one. It is
 * the same check an offline pass over a video.h264 dump makes, run on the
 * receiver as each access unit arrives, so both count the same thing. */

#define AU_MAX_SLICES  64
#define AU_MAX_LAYOUTS 8

typedef struct {
    uint32_t first_mb[AU_MAX_SLICES];
    int      count;
    bool     overflow;
} SliceLayout;

typedef struct {
    SliceLayout layout;
    uint64_t    seen;
} LayoutTally;

/* The layouts seen so far and how often: the modal one is the stream's. */
typedef struct {
    LayoutTally tallies[AU_MAX_LAYOUTS];
    int         kinds;
} LayoutHistory;

/* Reads the first_mb_in_slice of every slice NAL (types 1 and 5) of an access
 * unit, Annex-B when annexb is true and 4-byte length prefixed otherwise. */
void au_read_slice_layout(const uint8_t *data, size_t size, bool annexb, SliceLayout *out);

/* Records the layout in the history and says whether the access unit has all
 * its slices: at least one, the first at macroblock 0, increasing, and the
 * same layout as the stream's most frequent one, this access unit counted. */
bool au_layout_complete(LayoutHistory *history, const SliceLayout *layout);

#define AU_UUID_SIZE  16
#define AU_MAX_UNITS  8

/* Where one access unit of a buffer starts, and how many bytes it takes. */
typedef struct {
    size_t offset;
    size_t size;
} AuSpan;

/* Splits a buffer into its access units. A depayloader that misses the last
 * packet of an access unit (the one with the RTP marker bit) pushes it in one
 * buffer with the next, so a buffer can hold more than one. A unit starts at
 * each access unit delimiter (NAL type 9) once the current one holds a NAL,
 * and at each latency SEI (user data unregistered with the benchmark's uuid)
 * once the current one already holds one. The first span starts at offset 0
 * and the last ends at size, so a buffer of one access unit is one span that
 * covers it whole. Past max units, the rest of the buffer stays in the last
 * one. Returns how many spans it wrote: 0 for an empty buffer. */
int au_split(const uint8_t *data, size_t size, bool annexb, const uint8_t uuid[AU_UUID_SIZE],
             AuSpan *spans, int max);
