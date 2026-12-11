#include "metrics.h"
#include <stdlib.h>

FILE *open_metrics_file(const char *header) {
    const char *path = getenv("METRICS_CSV_PATH");
    if (!path) return NULL;

    FILE *f = fopen(path, "w");
    if (!f) {
        fprintf(stderr, "[warn] cannot open metrics file %s\n", path);
        return NULL;
    }
    if (header) {
        fprintf(f, "%s\n", header);
        fflush(f);
    }
    return f;
}

FILE *open_audio_metrics_file(void) {
    const char *path = getenv("AUDIO_METRICS_CSV_PATH");
    if (!path) return NULL;

    FILE *f = fopen(path, "w");
    if (!f) {
        fprintf(stderr, "[warn] cannot open audio metrics file %s\n", path);
        return NULL;
    }
    fprintf(f, "t1_ns,frame_index\n");
    fflush(f);
    return f;
}

void signal_ready(void) {
    const char *path = getenv("READY_SIGNAL_PATH");
    if (!path) return;

    FILE *f = fopen(path, "w");
    if (f) fclose(f);
}
