#include "log.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

bool log_trace_enabled(void)
{
    return getenv("MOQ_TRACE_EVENTS") != NULL;
}

void log_line(const char *level, const char *fmt, ...)
{
    struct timespec now;
    struct tm       local;
    char            stamp[16];
    va_list         args;

    clock_gettime(CLOCK_REALTIME, &now);
    localtime_r(&now.tv_sec, &local);
    strftime(stamp, sizeof(stamp), "%H:%M:%S", &local);

    fprintf(stderr, "%s.%03ld [%s] ", stamp, now.tv_nsec / 1000000, level);

    va_start(args, fmt);
    vfprintf(stderr, fmt, args);
    va_end(args);

    fflush(stderr);
}
