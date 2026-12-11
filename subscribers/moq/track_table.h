#ifndef OPENMOQ_TRACK_TABLE_H
#define OPENMOQ_TRACK_TABLE_H

#include <moq/session.h>
#include <moq/types.h>

#include <stdbool.h>
#include <stddef.h>

#define TRACK_TABLE_CAPACITY 8
#define TRACK_NAME_CAPACITY  64

typedef enum {
    TRACK_UNKNOWN,
    TRACK_CATALOG,
    TRACK_VIDEO,
    TRACK_AUDIO
} TrackRole;

typedef struct {
    char   text[TRACK_NAME_CAPACITY];
    size_t len;
} TrackName;

/*
 * One track we receive. A track reaches us either because the publisher
 * pushed it with PUBLISH or because we subscribed to it, so the route is
 * keyed by whichever handle the session reports.
 */
typedef struct {
    bool               used;
    bool               is_publication;
    moq_publication_t  pub;
    moq_subscription_t sub;
    TrackName          name;
    TrackRole          role;
} TrackRoute;

/*
 * Routes plus the roles the catalog declared. Roles are resolved lazily
 * because the publisher's PUBLISH requests arrive before its catalog.
 */
typedef struct {
    const char *catalog_track;
    TrackRoute  routes[TRACK_TABLE_CAPACITY];
    struct {
        TrackName name;
        TrackRole role;
    } declared[TRACK_TABLE_CAPACITY];
    size_t declared_count;
} TrackTable;

void track_table_init(TrackTable *table, const char *catalog_track);

/* Returns NULL when the name is empty, too long, or the table is full. */
TrackRoute *track_table_claim(TrackTable *table, moq_bytes_t name);
void        track_table_release(TrackRoute *route);

TrackRoute *track_table_find_by_name(TrackTable *table, moq_bytes_t name);
TrackRoute *track_table_find_publication(TrackTable *table,
                                         moq_publication_t pub);
TrackRoute *track_table_find_subscription(TrackTable *table,
                                          moq_subscription_t sub);

/*
 * Records a role the catalog declared and applies it to existing routes.
 * Returns true only the first time a name is declared, so callers can react
 * to a new track without repeating themselves on every catalog refresh.
 */
bool track_table_declare(TrackTable *table, moq_bytes_t name, TrackRole role);

/* TRACK_CATALOG for the configured catalog track, else the declared role. */
TrackRole track_table_role_for(const TrackTable *table, const TrackName *name);

#endif /* OPENMOQ_TRACK_TABLE_H */
