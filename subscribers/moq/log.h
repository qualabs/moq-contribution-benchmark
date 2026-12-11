#ifndef OPENMOQ_LOG_H
#define OPENMOQ_LOG_H

#include <stdbool.h>

/* Writes one timestamped line to stderr. The format string must end in \n. */
void log_line(const char *level, const char *fmt, ...)
    __attribute__((format(printf, 2, 3)));

/* Trace lines are only emitted when OPENMOQ_TRACE_EVENTS is set. */
bool log_trace_enabled(void);

#define log_info(...)  log_line("info", __VA_ARGS__)
#define log_warn(...)  log_line("warn", __VA_ARGS__)
#define log_error(...) log_line("error", __VA_ARGS__)
#define log_trace(...)                          \
    do {                                        \
        if (log_trace_enabled())                \
            log_line("trace", __VA_ARGS__);     \
    } while (0)

#endif /* OPENMOQ_LOG_H */
