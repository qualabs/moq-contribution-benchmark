#ifndef OPENMOQ_CATALOG_H
#define OPENMOQ_CATALOG_H

#include <moq/types.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "track_table.h"

/*
 * One media track from an MSF catalog, normalized for the receiver.
 * All spans borrow from the parse and are only valid for the callback.
 */
typedef struct {
    moq_bytes_t    name;
    moq_bytes_t    codec;
    TrackRole      role;
    const uint8_t *init_data;  /* decoded; NULL when the track carries none */
    size_t         init_size;
    unsigned       channels;   /* 0 when the catalog does not declare it */
} CatalogTrack;

typedef void (*CatalogTrackFn)(void *ctx, const CatalogTrack *track);

/*
 * Parses an MSF catalog document and invokes on_track once per track whose
 * role could be determined. Tracks with an unknown role are skipped.
 * Returns false when the document does not parse.
 */
bool catalog_parse(const uint8_t *json, size_t size, CatalogTrackFn on_track,
                   void *ctx);

#endif /* OPENMOQ_CATALOG_H */
