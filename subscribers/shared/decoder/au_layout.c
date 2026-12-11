#include "au_layout.h"
#include <string.h>

#define NAL_TYPE_SLICE        1
#define NAL_TYPE_SLICE_IDR    5
#define NAL_TYPE_SEI          6
#define NAL_TYPE_AUD          9
#define SEI_USER_DATA_UNREG   5
/* NAL header, payload type and payload size come before the uuid. */
#define SEI_UUID_OFFSET       3
#define NAL_HEADER_SIZE       1
/* first_mb_in_slice is ue(v): 8160 macroblocks at 1080p fit in 27 bits, so
 * a few escaped bytes after the NAL header hold it. */
#define SLICE_HEADER_PEEK     8
#define AVCC_LENGTH_SIZE      4

typedef struct {
    const uint8_t *data;
    size_t         size;
    size_t         bit;
} BitReader;

static int read_bit(BitReader *r) {
    if (r->bit >= r->size * 8) return -1;
    int value = (r->data[r->bit / 8] >> (7 - r->bit % 8)) & 1;
    r->bit++;
    return value;
}

static bool read_ue(BitReader *r, uint32_t *out) {
    int leading_zeros = 0;
    int b;
    while ((b = read_bit(r)) == 0) {
        if (++leading_zeros > 31) return false;
    }
    if (b < 0) return false;
    uint32_t suffix = 0;
    for (int i = 0; i < leading_zeros; i++) {
        if ((b = read_bit(r)) < 0) return false;
        suffix = (suffix << 1) | (uint32_t)b;
    }
    *out = ((1u << leading_zeros) - 1) + suffix;
    return true;
}

/* Copies up to max bytes of RBSP, dropping the emulation prevention 0x03 that
 * follows two zero bytes. */
static size_t unescape(const uint8_t *src, size_t size, uint8_t *dst, size_t max) {
    size_t out = 0;
    int zeros = 0;
    for (size_t i = 0; i < size && out < max; i++) {
        if (zeros >= 2 && src[i] == 0x03) {
            zeros = 0;
            continue;
        }
        dst[out++] = src[i];
        zeros = src[i] == 0 ? zeros + 1 : 0;
    }
    return out;
}

static void add_slice(SliceLayout *layout, const uint8_t *nal, size_t size) {
    if (size <= NAL_HEADER_SIZE) return;
    int type = nal[0] & 0x1F;
    if (type != NAL_TYPE_SLICE && type != NAL_TYPE_SLICE_IDR) return;

    uint8_t rbsp[SLICE_HEADER_PEEK];
    BitReader reader = {rbsp, unescape(nal + NAL_HEADER_SIZE, size - NAL_HEADER_SIZE, rbsp, sizeof(rbsp)), 0};
    uint32_t first_mb;
    if (!read_ue(&reader, &first_mb)) return;

    if (layout->count == AU_MAX_SLICES) {
        layout->overflow = true;
        return;
    }
    layout->first_mb[layout->count++] = first_mb;
}

/* The start of the next start code at or after from, or size if there is none. */
static size_t next_start_code(const uint8_t *data, size_t size, size_t from) {
    for (size_t i = from; i + 3 <= size; i++) {
        if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) return i;
    }
    return size;
}

static void read_annexb(const uint8_t *data, size_t size, SliceLayout *out) {
    size_t sc = next_start_code(data, size, 0);
    while (sc < size) {
        size_t nal = sc + 3;
        size_t next = next_start_code(data, size, nal);
        size_t end = next;
        while (end > nal && data[end - 1] == 0) end--;
        add_slice(out, data + nal, end - nal);
        sc = next;
    }
}

static void read_avcc(const uint8_t *data, size_t size, SliceLayout *out) {
    size_t i = 0;
    while (i + AVCC_LENGTH_SIZE <= size) {
        uint32_t nal_size = ((uint32_t)data[i] << 24) | ((uint32_t)data[i + 1] << 16) |
                            ((uint32_t)data[i + 2] << 8) | (uint32_t)data[i + 3];
        i += AVCC_LENGTH_SIZE;
        if (nal_size > size - i) break;
        add_slice(out, data + i, nal_size);
        i += nal_size;
    }
}

void au_read_slice_layout(const uint8_t *data, size_t size, bool annexb, SliceLayout *out) {
    memset(out, 0, sizeof(*out));
    if (annexb)
        read_annexb(data, size, out);
    else
        read_avcc(data, size, out);
}

static bool same_layout(const SliceLayout *a, const SliceLayout *b) {
    return a->count == b->count && a->overflow == b->overflow &&
           memcmp(a->first_mb, b->first_mb, (size_t)a->count * sizeof(a->first_mb[0])) == 0;
}

static bool well_formed(const SliceLayout *layout) {
    if (layout->count == 0 || layout->overflow || layout->first_mb[0] != 0) return false;
    for (int i = 1; i < layout->count; i++) {
        if (layout->first_mb[i] <= layout->first_mb[i - 1]) return false;
    }
    return true;
}

/* A layout past the table's size is counted with nothing: it cannot become
 * modal, which a stream with that many layouts has no use for anyway. */
static void tally(LayoutHistory *history, const SliceLayout *layout) {
    for (int i = 0; i < history->kinds; i++) {
        if (same_layout(&history->tallies[i].layout, layout)) {
            history->tallies[i].seen++;
            return;
        }
    }
    if (history->kinds == AU_MAX_LAYOUTS) return;
    history->tallies[history->kinds].layout = *layout;
    history->tallies[history->kinds].seen = 1;
    history->kinds++;
}

static const SliceLayout *modal_layout(const LayoutHistory *history) {
    const LayoutTally *best = NULL;
    for (int i = 0; i < history->kinds; i++) {
        if (!best || history->tallies[i].seen > best->seen) best = &history->tallies[i];
    }
    return best ? &best->layout : NULL;
}

bool au_layout_complete(LayoutHistory *history, const SliceLayout *layout) {
    tally(history, layout);
    const SliceLayout *modal = modal_layout(history);
    return well_formed(layout) && modal && same_layout(layout, modal);
}

static bool is_latency_sei(const uint8_t *nal, size_t size, const uint8_t uuid[AU_UUID_SIZE]) {
    return size >= SEI_UUID_OFFSET + AU_UUID_SIZE && (nal[0] & 0x1F) == NAL_TYPE_SEI &&
           nal[1] == SEI_USER_DATA_UNREG && memcmp(nal + SEI_UUID_OFFSET, uuid, AU_UUID_SIZE) == 0;
}

typedef struct {
    AuSpan *spans;
    int     max;
    int     count;
    bool    holds_nal;
    bool    holds_sei;
} Splitter;

/* Feeds the NAL that starts at start (its start code or length prefix) and
 * whose header is at nal, opening a new span first when it begins a unit. */
static void split_at(Splitter *s, size_t start, const uint8_t *nal, size_t nal_size,
                     const uint8_t uuid[AU_UUID_SIZE]) {
    if (nal_size == 0) return;
    bool sei = is_latency_sei(nal, nal_size, uuid);
    bool aud = (nal[0] & 0x1F) == NAL_TYPE_AUD;
    bool opens = (aud && s->holds_nal) || (sei && s->holds_sei);
    if (opens && s->count < s->max) {
        s->spans[s->count - 1].size = start - s->spans[s->count - 1].offset;
        s->spans[s->count++].offset = start;
        s->holds_nal = s->holds_sei = false;
    }
    s->holds_nal = true;
    s->holds_sei = s->holds_sei || sei;
}

int au_split(const uint8_t *data, size_t size, bool annexb, const uint8_t uuid[AU_UUID_SIZE],
             AuSpan *spans, int max) {
    if (size == 0 || max < 1) return 0;
    Splitter s = {spans, max, 1, false, false};
    spans[0].offset = 0;
    if (annexb) {
        size_t sc = next_start_code(data, size, 0);
        while (sc < size) {
            size_t nal = sc + 3;
            size_t next = next_start_code(data, size, nal);
            /* A 4-byte start code belongs whole to the unit it opens. */
            size_t start = sc > 0 && data[sc - 1] == 0 ? sc - 1 : sc;
            split_at(&s, start, data + nal, next - nal, uuid);
            sc = next;
        }
    } else {
        size_t i = 0;
        while (i + AVCC_LENGTH_SIZE <= size) {
            uint32_t nal_size = ((uint32_t)data[i] << 24) | ((uint32_t)data[i + 1] << 16) |
                                ((uint32_t)data[i + 2] << 8) | (uint32_t)data[i + 3];
            if (nal_size > size - i - AVCC_LENGTH_SIZE) break;
            split_at(&s, i, data + i + AVCC_LENGTH_SIZE, nal_size, uuid);
            i += AVCC_LENGTH_SIZE + nal_size;
        }
    }
    spans[s.count - 1].size = size - spans[s.count - 1].offset;
    return s.count;
}
