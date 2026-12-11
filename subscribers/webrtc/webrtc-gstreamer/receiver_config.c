#include "receiver_config.h"
#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

static bool parse_flag(const char *name, bool *out) {
    const char *value = getenv(name);
    if (!value || value[0] == '\0') {
        *out = false;
        return true;
    }
    if (strcmp(value, "1") == 0) {
        *out = true;
        return true;
    }
    if (strcmp(value, "0") == 0) {
        *out = false;
        return true;
    }
    return false;
}

static bool parse_milliseconds(const char *name, unsigned fallback, unsigned *out) {
    const char *value = getenv(name);
    if (!value || value[0] == '\0') {
        *out = fallback;
        return true;
    }
    if (value[0] < '0' || value[0] > '9')
        return false;

    char *end = NULL;
    errno = 0;
    unsigned long parsed = strtoul(value, &end, 10);
    if (errno != 0 || *end != '\0' || parsed > UINT_MAX)
        return false;

    *out = (unsigned)parsed;
    return true;
}

bool receiver_config_from_env(ReceiverConfig *config, const char **bad_variable) {
    if (!parse_milliseconds("WEBRTC_JITTER_BUFFER_MS", RECEIVER_DEFAULT_JITTER_BUFFER_MS,
                            &config->jitter_buffer_ms)) {
        *bad_variable = "WEBRTC_JITTER_BUFFER_MS";
        return false;
    }
    if (!parse_flag("WEBRTC_NACK", &config->nack)) {
        *bad_variable = "WEBRTC_NACK";
        return false;
    }
    if (!parse_flag("WEBRTC_RTCP_RSIZE", &config->rtcp_rsize)) {
        *bad_variable = "WEBRTC_RTCP_RSIZE";
        return false;
    }
    return true;
}
