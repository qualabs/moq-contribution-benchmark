#include "track_table.h"

#include <string.h>

static bool track_name_set(TrackName *name, moq_bytes_t source)
{
    if (source.len == 0 || source.len >= TRACK_NAME_CAPACITY)
        return false;

    memcpy(name->text, source.data, source.len);
    name->text[source.len] = '\0';
    name->len              = source.len;
    return true;
}

static bool track_name_eq(const TrackName *name, moq_bytes_t other)
{
    return name->len == other.len &&
           memcmp(name->text, other.data, other.len) == 0;
}

void track_table_init(TrackTable *table, const char *catalog_track)
{
    memset(table, 0, sizeof(*table));
    table->catalog_track = catalog_track;
}

TrackRoute *track_table_claim(TrackTable *table, moq_bytes_t name)
{
    for (size_t i = 0; i < TRACK_TABLE_CAPACITY; i++) {
        TrackRoute *route = &table->routes[i];

        if (route->used)
            continue;
        if (!track_name_set(&route->name, name))
            return NULL;

        route->used = true;
        route->role = TRACK_UNKNOWN;
        return route;
    }

    return NULL;
}

void track_table_release(TrackRoute *route)
{
    if (route)
        route->used = false;
}

TrackRoute *track_table_find_by_name(TrackTable *table, moq_bytes_t name)
{
    for (size_t i = 0; i < TRACK_TABLE_CAPACITY; i++) {
        TrackRoute *route = &table->routes[i];

        if (route->used && track_name_eq(&route->name, name))
            return route;
    }

    return NULL;
}

TrackRoute *track_table_find_publication(TrackTable *table,
                                         moq_publication_t pub)
{
    for (size_t i = 0; i < TRACK_TABLE_CAPACITY; i++) {
        TrackRoute *route = &table->routes[i];

        if (route->used && route->is_publication &&
            moq_publication_eq(route->pub, pub))
            return route;
    }

    return NULL;
}

TrackRoute *track_table_find_subscription(TrackTable *table,
                                          moq_subscription_t sub)
{
    for (size_t i = 0; i < TRACK_TABLE_CAPACITY; i++) {
        TrackRoute *route = &table->routes[i];

        if (route->used && !route->is_publication &&
            moq_subscription_eq(route->sub, sub))
            return route;
    }

    return NULL;
}

TrackRole track_table_role_for(const TrackTable *table, const TrackName *name)
{
    moq_bytes_t bytes = {(const uint8_t *)name->text, name->len};

    if (name->len == strlen(table->catalog_track) &&
        memcmp(name->text, table->catalog_track, name->len) == 0)
        return TRACK_CATALOG;

    for (size_t i = 0; i < table->declared_count; i++) {
        if (track_name_eq(&table->declared[i].name, bytes))
            return table->declared[i].role;
    }

    return TRACK_UNKNOWN;
}

bool track_table_declare(TrackTable *table, moq_bytes_t name, TrackRole role)
{
    for (size_t i = 0; i < table->declared_count; i++) {
        if (track_name_eq(&table->declared[i].name, name))
            return false;
    }

    if (table->declared_count >= TRACK_TABLE_CAPACITY ||
        !track_name_set(&table->declared[table->declared_count].name, name))
        return false;

    table->declared[table->declared_count].role = role;
    table->declared_count++;

    for (size_t i = 0; i < TRACK_TABLE_CAPACITY; i++) {
        TrackRoute *route = &table->routes[i];

        if (route->used && route->role == TRACK_UNKNOWN)
            route->role = track_table_role_for(table, &route->name);
    }

    return true;
}
