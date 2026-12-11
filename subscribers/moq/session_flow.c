#include "session_flow.h"

#include <moq/rcbuf.h>
#include <moq/types.h>

#include <errno.h>
#include <inttypes.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "catalog.h"
#include "log.h"
#include "track_table.h"

#define MAX_NAMESPACE_PARTS 16
#define MAX_NAMESPACE_BYTES 512
#define EVENT_BATCH         16
#define CATALOG_TRACE_BYTES 1024

/* What this subscriber asks for on every media track. */
typedef struct {
    bool              has_priority;
    uint8_t           priority;
    moq_group_order_t group_order;
    uint32_t          timeout_flags;   /* MOQ_SUBSCRIBE_*_DELIVERY_TIMEOUT */
    uint64_t          object_ms;
    uint64_t          subgroup_ms;
} MediaRequest;

struct SessionFlow {
    moq_session_t *session;
    MediaSink     *sink;
    TrackTable     tracks;

    moq_bytes_t namespace_parts[MAX_NAMESPACE_PARTS];
    size_t      namespace_part_count;
    uint8_t     namespace_bytes[MAX_NAMESPACE_BYTES];

    bool               catalog_subscribed;
    moq_subscription_t catalog_sub;
    bool               catalog_fetch_requested;
    moq_fetch_t        catalog_fetch;

    bool video_config_written;

    moq_subscribe_filter_t accept_filter;
    MediaRequest           media;
};

/*
 * The offered filter decides where a publisher-initiated subscription starts.
 * The OBS publisher only delivers on an unfiltered accept: with NEXT_GROUP
 * its objects never arrive.
 */
static moq_subscribe_filter_t accept_filter_from_env(void)
{
    const char *value = getenv("MOQ_ACCEPT_FILTER");

    if (!value || !*value || strcmp(value, "none") == 0)
        return MOQ_SUBSCRIBE_FILTER_NONE;
    if (strcmp(value, "next-group") == 0)
        return MOQ_SUBSCRIBE_FILTER_NEXT_GROUP;
    if (strcmp(value, "largest") == 0)
        return MOQ_SUBSCRIBE_FILTER_LARGEST_OBJECT;

    log_warn("unknown MOQ_ACCEPT_FILTER \"%s\", using none\n", value);
    return MOQ_SUBSCRIBE_FILTER_NONE;
}

/* An unsigned integer from the environment: false when unset, and a bad
 * value is reported and treated as unset. */
static bool env_u64(const char *name, uint64_t max, uint64_t *out)
{
    const char *value = getenv(name);
    char       *end = NULL;

    if (!value || !*value)
        return false;
    errno = 0;
    unsigned long long n = strtoull(value, &end, 10);
    if (errno != 0 || *end != '\0' || value[0] == '-' || n > max) {
        log_warn("ignoring %s=\"%s\": not a number in 0..%" PRIu64 "\n",
                 name, value, max);
        return false;
    }
    *out = n;
    return true;
}

/*
 * What this subscriber asks for on every media track, in its SUBSCRIBE and in
 * its answer to a PUBLISH: MOQ_SUBSCRIBER_PRIORITY (0..255),
 * MOQ_GROUP_ORDER (asc, desc or default) and MOQ_OBJECT_ / MOQ_SUBGROUP_-
 * DELIVERY_TIMEOUT_MS. Unset values are not sent; the publisher's own then
 * apply.
 */
static MediaRequest media_request_from_env(void)
{
    MediaRequest r;
    const char  *order = getenv("MOQ_GROUP_ORDER");
    uint64_t     n;

    memset(&r, 0, sizeof(r));
    r.group_order = MOQ_GROUP_ORDER_DEFAULT;
    if (env_u64("MOQ_SUBSCRIBER_PRIORITY", 255, &n)) {
        r.has_priority = true;
        r.priority     = (uint8_t)n;
    }
    if (order && strcmp(order, "asc") == 0)
        r.group_order = MOQ_GROUP_ORDER_ASCENDING;
    else if (order && strcmp(order, "desc") == 0)
        r.group_order = MOQ_GROUP_ORDER_DESCENDING;
    else if (order && *order && strcmp(order, "default") != 0)
        log_warn("unknown MOQ_GROUP_ORDER \"%s\", using default\n", order);
    if (env_u64("MOQ_OBJECT_DELIVERY_TIMEOUT_MS", UINT64_MAX, &r.object_ms))
        r.timeout_flags |= MOQ_SUBSCRIBE_OBJECT_DELIVERY_TIMEOUT;
    if (env_u64("MOQ_SUBGROUP_DELIVERY_TIMEOUT_MS", UINT64_MAX, &r.subgroup_ms))
        r.timeout_flags |= MOQ_SUBSCRIBE_SUBGROUP_DELIVERY_TIMEOUT;

    log_info("media request: priority=%s%u group_order=%s object_timeout=%s%"
             PRIu64 " subgroup_timeout=%s%" PRIu64 "\n",
             r.has_priority ? "" : "unset/", r.priority,
             r.group_order == MOQ_GROUP_ORDER_ASCENDING ? "asc" :
             r.group_order == MOQ_GROUP_ORDER_DESCENDING ? "desc" : "default",
             (r.timeout_flags & MOQ_SUBSCRIBE_OBJECT_DELIVERY_TIMEOUT) ? "" : "unset/",
             r.object_ms,
             (r.timeout_flags & MOQ_SUBSCRIBE_SUBGROUP_DELIVERY_TIMEOUT) ? "" : "unset/",
             r.subgroup_ms);
    return r;
}

/* The catalog is control for this subscriber: no timeout may drop it. */
static bool is_media(const SessionFlow *flow, moq_bytes_t name)
{
    const char *catalog = flow->tracks.catalog_track;

    return name.len != strlen(catalog) ||
           memcmp(name.data, catalog, name.len) != 0;
}

SessionFlow *session_flow_create(moq_session_t *session, MediaSink *sink,
                                 const char *catalog_track)
{
    SessionFlow *flow;

    if (!session || !sink || !catalog_track)
        return NULL;

    flow = calloc(1, sizeof(*flow));
    if (!flow)
        return NULL;

    flow->session       = session;
    flow->sink          = sink;
    flow->accept_filter = accept_filter_from_env();
    flow->media         = media_request_from_env();
    track_table_init(&flow->tracks, catalog_track);

    return flow;
}

void session_flow_destroy(SessionFlow *flow)
{
    free(flow);
}

static bool store_namespace(SessionFlow *flow, moq_namespace_t source)
{
    size_t used = 0;

    if (source.count > MAX_NAMESPACE_PARTS)
        return false;

    for (size_t i = 0; i < source.count; i++) {
        if (source.parts[i].len > MAX_NAMESPACE_BYTES - used)
            return false;

        memcpy(flow->namespace_bytes + used, source.parts[i].data,
               source.parts[i].len);
        flow->namespace_parts[i].data = flow->namespace_bytes + used;
        flow->namespace_parts[i].len  = source.parts[i].len;
        used += source.parts[i].len;
    }

    flow->namespace_part_count = source.count;
    return true;
}

bool session_flow_same_namespace(const SessionFlow *a, const SessionFlow *b)
{
    if (!a || !b || a->namespace_part_count == 0 ||
        a->namespace_part_count != b->namespace_part_count)
        return false;

    for (size_t i = 0; i < a->namespace_part_count; i++) {
        const moq_bytes_t *part_a = &a->namespace_parts[i];
        const moq_bytes_t *part_b = &b->namespace_parts[i];

        if (part_a->len != part_b->len ||
            memcmp(part_a->data, part_b->data, part_a->len) != 0)
            return false;
    }

    return true;
}

static bool subscribe_track(SessionFlow *flow, moq_bytes_t name,
                            moq_subscribe_filter_t filter, uint64_t now_us,
                            moq_subscription_t *out_handle)
{
    moq_subscribe_cfg_t cfg;
    moq_subscription_t  handle;
    TrackRoute         *route;

    moq_subscribe_cfg_init(&cfg);
    cfg.track_namespace.parts = flow->namespace_parts;
    cfg.track_namespace.count = flow->namespace_part_count;
    cfg.track_name            = name;
    cfg.filter                = filter;
    if (is_media(flow, name)) {
        const MediaRequest *r = &flow->media;

        cfg.has_subscriber_priority      = r->has_priority;
        cfg.subscriber_priority          = r->priority;
        cfg.group_order                  = r->group_order;
        cfg.delivery_timeout_flags       = r->timeout_flags;
        cfg.object_delivery_timeout_ms   = r->object_ms;
        cfg.subgroup_delivery_timeout_ms = r->subgroup_ms;
    }

    moq_result_t rc = moq_session_subscribe(flow->session, &cfg, now_us,
                                            &handle);
    if (rc != MOQ_OK) {
        log_warn("subscribe failed for track \"%.*s\": %s\n",
                 (int)name.len, (const char *)name.data, moq_strerror(rc));
        return false;
    }

    route = track_table_claim(&flow->tracks, name);
    if (!route)
        return false;

    route->is_publication = false;
    route->sub            = handle;
    route->role           = track_table_role_for(&flow->tracks, &route->name);

    if (out_handle)
        *out_handle = handle;
    return true;
}

/*
 * MSF-01 5: the catalog's base generation is a retained group and a plain
 * SUBSCRIBE never replays it, so the current catalog has to be pulled with a
 * Joining FETCH once the subscription is established.
 */
static void request_catalog_fetch(SessionFlow *flow, uint64_t now_us)
{
    moq_fetch_cfg_t cfg;
    const char     *track = flow->tracks.catalog_track;

    moq_fetch_cfg_init(&cfg);
    cfg.track_namespace.parts = flow->namespace_parts;
    cfg.track_namespace.count = flow->namespace_part_count;
    cfg.track_name.data       = (const uint8_t *)track;
    cfg.track_name.len        = strlen(track);
    cfg.is_joining            = true;
    cfg.joining_relative      = true;
    cfg.joining_start         = 0;
    cfg.joining_sub           = flow->catalog_sub;

    if (moq_session_fetch(flow->session, &cfg, now_us,
                          &flow->catalog_fetch) != MOQ_OK) {
        log_warn("catalog joining fetch failed\n");
        return;
    }

    flow->catalog_fetch_requested = true;
}

/*
 * Reached only when media arrives for a track the catalog has not described.
 * The publisher normally pushes the catalog, so this covers a publisher that
 * only retains it.
 */
static void request_catalog(SessionFlow *flow, uint64_t now_us)
{
    const char *track = flow->tracks.catalog_track;
    moq_bytes_t name  = {(const uint8_t *)track, strlen(track)};

    if (flow->catalog_subscribed ||
        track_table_find_by_name(&flow->tracks, name))
        return;

    log_info("catalog not pushed, subscribing to \"%s\"\n", track);
    flow->catalog_subscribed =
        subscribe_track(flow, name, MOQ_SUBSCRIBE_FILTER_LARGEST_OBJECT,
                        now_us, &flow->catalog_sub);
}

/* The publisher refreshes its catalog periodically, so only a track we have
 * not seen before is worth logging or configuring. */
static void on_catalog_track(void *ctx, const CatalogTrack *track)
{
    SessionFlow *flow = ctx;

    if (!track_table_declare(&flow->tracks, track->name, track->role))
        return;

    log_info("catalog track \"%.*s\" role=%s codec=%.*s init=%zu channels=%u\n",
             (int)track->name.len, (const char *)track->name.data,
             track->role == TRACK_VIDEO ? "video" : "audio",
             (int)track->codec.len, (const char *)track->codec.data,
             track->init_size, track->channels);

    if (track->role == TRACK_VIDEO) {
        if (track->init_data && !flow->video_config_written) {
            media_sink_video_config(flow->sink, track->init_data,
                                    track->init_size);
            flow->video_config_written = true;
        }
    } else if (track->channels > 0) {
        media_sink_audio_config(flow->sink, track->channels);
    }
}

static void apply_catalog(SessionFlow *flow, const uint8_t *json, size_t size,
                          uint64_t now_us)
{
    size_t traced = size < CATALOG_TRACE_BYTES ? size : CATALOG_TRACE_BYTES;

    log_trace("catalog json (%zu bytes): %.*s\n", size, (int)traced,
              (const char *)json);

    if (!catalog_parse(json, size, on_catalog_track, flow)) {
        log_warn("cannot parse catalog\n");
        return;
    }

    /* A track the catalog declares but the publisher did not push is ours
     * to pull. */
    for (size_t i = 0; i < flow->tracks.declared_count; i++) {
        const TrackName *name = &flow->tracks.declared[i].name;
        moq_bytes_t bytes = {(const uint8_t *)name->text, name->len};

        if (!track_table_find_by_name(&flow->tracks, bytes)) {
            log_info("subscribing to track \"%s\"\n", name->text);
            subscribe_track(flow, bytes, MOQ_SUBSCRIBE_FILTER_NEXT_GROUP,
                            now_us, NULL);
        }
    }
}

static void on_namespace_published(SessionFlow *flow,
                                   const moq_namespace_published_event_t *event,
                                   uint64_t now_us)
{
    moq_accept_namespace_cfg_t cfg;

    moq_accept_namespace_cfg_init(&cfg);
    if (moq_session_accept_namespace(flow->session, event->ann, &cfg,
                                     now_us) != MOQ_OK) {
        log_warn("cannot accept announced namespace\n");
        return;
    }

    if (!store_namespace(flow, event->track_namespace)) {
        log_warn("announced namespace does not fit\n");
        return;
    }

    log_info("namespace accepted (%zu parts)\n", flow->namespace_part_count);
}

/*
 * The publisher pushes its tracks instead of waiting to be subscribed. A
 * track we already route through our own SUBSCRIBE is refused here, because
 * accepting both would deliver every object twice.
 */
static void on_publish_request(SessionFlow *flow,
                               const moq_publish_request_event_t *event,
                               uint64_t now_us)
{
    moq_accept_publish_cfg_t cfg;
    TrackRoute              *route;

    if (track_table_find_by_name(&flow->tracks, event->track_name)) {
        moq_reject_publish_cfg_t reject;

        moq_reject_publish_cfg_init(&reject);
        moq_session_reject_publish(flow->session, event->pub, &reject, now_us);
        return;
    }

    route = track_table_claim(&flow->tracks, event->track_name);
    if (!route) {
        log_warn("no route slot for published track\n");
        return;
    }

    moq_accept_publish_cfg_init_sized(&cfg, sizeof(cfg));
    cfg.filter      = flow->accept_filter;
    cfg.has_forward = true;
    cfg.forward     = true;
    if (is_media(flow, event->track_name)) {
        const MediaRequest *r = &flow->media;

        cfg.has_subscriber_priority      = r->has_priority;
        cfg.subscriber_priority          = r->priority;
        cfg.group_order                  = r->group_order;
        cfg.delivery_timeout_flags =
            ((r->timeout_flags & MOQ_SUBSCRIBE_OBJECT_DELIVERY_TIMEOUT)
                 ? MOQ_ACCEPT_PUBLISH_OBJECT_DELIVERY_TIMEOUT : 0) |
            ((r->timeout_flags & MOQ_SUBSCRIBE_SUBGROUP_DELIVERY_TIMEOUT)
                 ? MOQ_ACCEPT_PUBLISH_SUBGROUP_DELIVERY_TIMEOUT : 0);
        cfg.object_delivery_timeout_ms   = r->object_ms;
        cfg.subgroup_delivery_timeout_ms = r->subgroup_ms;
    }

    moq_result_t rc = moq_session_accept_publish(flow->session, event->pub,
                                                 &cfg, now_us);
    if (rc != MOQ_OK) {
        log_warn("cannot accept published track \"%s\": %s\n",
                 route->name.text, moq_strerror(rc));
        track_table_release(route);
        return;
    }

    route->is_publication = true;
    route->pub            = event->pub;
    route->role           = track_table_role_for(&flow->tracks, &route->name);
    log_info("accepted published track \"%s\"\n", route->name.text);
}

static void on_subscribe_ok(SessionFlow *flow,
                            const moq_subscribe_ok_event_t *event,
                            uint64_t now_us)
{
    if (!flow->catalog_subscribed || flow->catalog_fetch_requested)
        return;
    if (!moq_subscription_eq(event->sub, flow->catalog_sub))
        return;

    request_catalog_fetch(flow, now_us);
}

static void dispatch_media(SessionFlow *flow, TrackRoute *route,
                           const uint8_t *payload, size_t size,
                           uint64_t now_us)
{
    if (route->role == TRACK_UNKNOWN) {
        route->role = track_table_role_for(&flow->tracks, &route->name);
        if (route->role == TRACK_UNKNOWN) {
            request_catalog(flow, now_us);
            return;
        }
    }

    switch (route->role) {
    case TRACK_CATALOG:
        apply_catalog(flow, payload, size, now_us);
        break;
    case TRACK_VIDEO:
        media_sink_video_object(flow->sink, payload, size);
        break;
    case TRACK_AUDIO:
        media_sink_audio_object(flow->sink, payload, size);
        break;
    case TRACK_UNKNOWN:
        break;
    }
}

static void on_object_received(SessionFlow *flow,
                               const moq_object_received_event_t *event,
                               uint64_t now_us)
{
    TrackRoute *route;

    if (!event->payload)
        return;

    route = track_table_find_publication(&flow->tracks, event->pub);
    if (!route)
        route = track_table_find_subscription(&flow->tracks, event->sub);
    if (!route) {
        log_warn("object for an unknown track, dropped\n");
        return;
    }

    log_trace("object track=\"%s\" group=%" PRIu64 " object=%" PRIu64
              " bytes=%zu\n",
              route->name.text, event->group_id, event->object_id,
              moq_rcbuf_len(event->payload));

    dispatch_media(flow, route, moq_rcbuf_data(event->payload),
                   moq_rcbuf_len(event->payload), now_us);
}

static void on_fetch_object(SessionFlow *flow,
                            const moq_fetch_object_event_t *event,
                            uint64_t now_us)
{
    if (!event->payload || !flow->catalog_fetch_requested)
        return;
    if (!moq_fetch_eq(event->fetch, flow->catalog_fetch))
        return;

    apply_catalog(flow, moq_rcbuf_data(event->payload),
                  moq_rcbuf_len(event->payload), now_us);
}

static const struct {
    moq_event_kind_t kind;
    const char      *name;
} EVENT_NAMES[] = {
    {MOQ_EVENT_SETUP_COMPLETE,       "SETUP_COMPLETE"},
    {MOQ_EVENT_SESSION_CLOSED,       "SESSION_CLOSED"},
    {MOQ_EVENT_SUBSCRIBE_OK,         "SUBSCRIBE_OK"},
    {MOQ_EVENT_SUBSCRIBE_ERROR,      "SUBSCRIBE_ERROR"},
    {MOQ_EVENT_SUBSCRIBE_DONE,       "SUBSCRIBE_DONE"},
    {MOQ_EVENT_OBJECT_RECEIVED,      "OBJECT_RECEIVED"},
    {MOQ_EVENT_NAMESPACE_PUBLISHED,  "NAMESPACE_PUBLISHED"},
    {MOQ_EVENT_NAMESPACE_DONE,       "NAMESPACE_DONE"},
    {MOQ_EVENT_GOAWAY,               "GOAWAY"},
    {MOQ_EVENT_FETCH_OK,             "FETCH_OK"},
    {MOQ_EVENT_FETCH_ERROR,          "FETCH_ERROR"},
    {MOQ_EVENT_FETCH_OBJECT,         "FETCH_OBJECT"},
    {MOQ_EVENT_FETCH_COMPLETE,       "FETCH_COMPLETE"},
    {MOQ_EVENT_PUBLISH_REQUEST,      "PUBLISH_REQUEST"},
    {MOQ_EVENT_PUBLISH_FINISHED,     "PUBLISH_FINISHED"},
    {MOQ_EVENT_PUBLISH_UNSUBSCRIBED, "PUBLISH_UNSUBSCRIBED"},
    {MOQ_EVENT_PUBLISH_BLOCKED,      "PUBLISH_BLOCKED"},
    {MOQ_EVENT_SUBGROUP_FINISHED,    "SUBGROUP_FINISHED"},
};

static const char *event_name(moq_event_kind_t kind)
{
    for (size_t i = 0; i < sizeof(EVENT_NAMES) / sizeof(EVENT_NAMES[0]); i++) {
        if (EVENT_NAMES[i].kind == kind)
            return EVENT_NAMES[i].name;
    }

    return "OTHER";
}

static void log_reason(const char *what, uint64_t code, moq_bytes_t reason)
{
    log_warn("%s: code=%" PRIu64 " reason=\"%.*s\"\n", what, code,
             (int)reason.len,
             reason.data ? (const char *)reason.data : "");
}

/* A subgroup stream the publisher reset: with a delivery timeout set, error 2
 * is the publisher dropping the rest of that subgroup (one GOP) because it
 * expired, so the run's log counts every expiry. last_object_id is read only
 * when the event's detail covers it (moq_subgroup_reset_event_t). */
static void log_subgroup_reset(const moq_event_t *event)
{
    const moq_subgroup_reset_event_t *reset = &event->u.subgroup_reset;
    size_t last_end = offsetof(moq_subgroup_reset_event_t, last_object_id) +
                      sizeof(reset->last_object_id);
    if (event->detail_size >= last_end && reset->has_last_object) {
        log_info("subgroup reset: group=%" PRIu64 " subgroup=%" PRIu64
                 " error=%" PRIu64 " last_object=%" PRIu64 "\n",
                 reset->group_id, reset->subgroup_id, reset->error_code,
                 reset->last_object_id);
    } else {
        log_info("subgroup reset: group=%" PRIu64 " subgroup=%" PRIu64
                 " error=%" PRIu64 " last_object=none\n",
                 reset->group_id, reset->subgroup_id, reset->error_code);
    }
}

static void handle_event(SessionFlow *flow, const moq_event_t *event,
                         uint64_t now_us)
{
    switch (event->kind) {
    case MOQ_EVENT_SETUP_COMPLETE:
        log_info("session established\n");
        break;
    case MOQ_EVENT_NAMESPACE_PUBLISHED:
        on_namespace_published(flow, &event->u.namespace_published, now_us);
        break;
    case MOQ_EVENT_PUBLISH_REQUEST:
        on_publish_request(flow, &event->u.publish_request, now_us);
        break;
    case MOQ_EVENT_SUBSCRIBE_OK:
        on_subscribe_ok(flow, &event->u.subscribe_ok, now_us);
        break;
    case MOQ_EVENT_OBJECT_RECEIVED:
        on_object_received(flow, &event->u.object_received, now_us);
        break;
    case MOQ_EVENT_FETCH_OBJECT:
        on_fetch_object(flow, &event->u.fetch_object, now_us);
        break;
    case MOQ_EVENT_SUBSCRIBE_ERROR:
        log_reason("subscribe rejected", event->u.subscribe_error.error_code,
                   event->u.subscribe_error.reason);
        break;
    case MOQ_EVENT_FETCH_ERROR:
        log_warn("catalog fetch rejected by publisher\n");
        break;
    case MOQ_EVENT_PUBLISH_UNSUBSCRIBED:
        log_warn("publisher withdrew a published track\n");
        break;
    case MOQ_EVENT_PUBLISH_BLOCKED:
        log_warn("publisher blocked on request capacity\n");
        break;
    case MOQ_EVENT_GOAWAY:
        log_warn("publisher sent GOAWAY\n");
        break;
    case MOQ_EVENT_SUBGROUP_RESET:
        log_subgroup_reset(event);
        break;
    case MOQ_EVENT_SESSION_CLOSED:
        log_reason("publisher session closed", event->u.closed.code,
                   event->u.closed.reason);
        break;
    default:
        break;
    }
}

void session_flow_pump(SessionFlow *flow, uint64_t now_us)
{
    moq_event_t events[EVENT_BATCH];
    size_t      count;

    while ((count = moq_session_poll_events(flow->session, events,
                                            EVENT_BATCH)) > 0) {
        for (size_t i = 0; i < count; i++) {
            log_trace("%s (kind=%u)\n", event_name(events[i].kind),
                      events[i].kind);
            handle_event(flow, &events[i], now_us);
            moq_event_cleanup(&events[i]);
        }
    }
}
