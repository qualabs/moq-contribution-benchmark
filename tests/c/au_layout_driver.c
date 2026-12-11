/* Test driver for subscribers/shared/decoder/au_layout.c: each stdin line is
 * an access unit, "a <hex>" for Annex-B or "l <hex>" for 4-byte length
 * prefixed, and each stdout line is "<complete> <first_mb>..." for it, every
 * access unit judged against the history of the ones before it. A line
 * "A <hex>" or "L <hex>" is a buffer that au_split cuts first: each of its
 * access units prints "<offset> <size> <complete> <first_mb>...". */
#include "au_layout.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_LINE 65536

static const uint8_t UUID[AU_UUID_SIZE] = "benchmark-sei-ts";

static size_t parse_hex(const char *hex, uint8_t *out, size_t max) {
    size_t n = 0;
    while (hex[0] && hex[1] && n < max) {
        unsigned value;
        if (sscanf(hex, "%2x", &value) != 1) break;
        out[n++] = (uint8_t)value;
        hex += 2;
    }
    return n;
}

int main(void) {
    static char line[MAX_LINE];
    static uint8_t bytes[MAX_LINE / 2];
    LayoutHistory history;
    memset(&history, 0, sizeof(history));

    while (fgets(line, sizeof(line), stdin)) {
        line[strcspn(line, "\n")] = '\0';
        if (strlen(line) < 2) continue;
        size_t size = parse_hex(line + 2, bytes, sizeof(bytes));
        bool split = line[0] == 'A' || line[0] == 'L';
        bool annexb = line[0] == 'a' || line[0] == 'A';
        AuSpan spans[AU_MAX_UNITS] = {{0, size}};
        int units = split ? au_split(bytes, size, annexb, UUID, spans, AU_MAX_UNITS) : 1;
        for (int u = 0; u < units; u++) {
            SliceLayout layout;
            au_read_slice_layout(bytes + spans[u].offset, spans[u].size, annexb, &layout);
            if (split) printf("%zu %zu ", spans[u].offset, spans[u].size);
            printf("%d", au_layout_complete(&history, &layout) ? 1 : 0);
            for (int i = 0; i < layout.count; i++) printf(" %u", layout.first_mb[i]);
            printf("\n");
        }
    }
    return 0;
}
