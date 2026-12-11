#ifndef OPENMOQ_SESSION_FLOW_H
#define OPENMOQ_SESSION_FLOW_H

#include <moq/session.h>

#include <stdbool.h>
#include <stdint.h>

#include "media_sink.h"

/*
 * Drives one accepted publisher session: accepts the announced namespace and
 * every track the publisher pushes, reads the catalog to learn what each
 * track carries, and forwards media to the sink.
 *
 * Not thread safe. All calls must come from the transport's pump thread,
 * which is also the thread that owns the session.
 */
typedef struct SessionFlow SessionFlow;

/* Returns NULL on allocation failure. The session is borrowed, not owned. */
SessionFlow *session_flow_create(moq_session_t *session, MediaSink *sink,
                                 const char *catalog_track);
void         session_flow_destroy(SessionFlow *flow);

/* Drains and handles every session event pending at now_us. */
void session_flow_pump(SessionFlow *flow, uint64_t now_us);

/*
 * True when both flows have accepted an announced namespace and it is the
 * same one. The receiver takes that as "the same publisher": a session is
 * replaced by a newer one that announces its namespace.
 */
bool session_flow_same_namespace(const SessionFlow *a, const SessionFlow *b);

#endif /* OPENMOQ_SESSION_FLOW_H */
