#include "catalog.h"

#include <moq/msf.h>
#include <moq/rcbuf.h>

#include <string.h>

#include "log.h"

static bool bytes_eq(moq_bytes_t bytes, const char *text)
{
    size_t len = strlen(text);

    return bytes.len == len && memcmp(bytes.data, text, len) == 0;
}

static bool codec_is(moq_bytes_t codec, const char *prefix)
{
    size_t len = strlen(prefix);

    if (codec.len < len)
        return false;

    for (size_t i = 0; i < len; i++) {
        uint8_t a = codec.data[i];
        uint8_t b = (uint8_t)prefix[i];

        if (a >= 'A' && a <= 'Z')
            a = (uint8_t)(a - 'A' + 'a');
        if (a != b)
            return false;
    }

    return true;
}

/* Role first, since MSF makes it optional; codec is the documented fallback. */
static TrackRole classify(const moq_msf_track_t *track)
{
    if (track->has_role) {
        if (bytes_eq(track->role, "video"))
            return TRACK_VIDEO;
        if (bytes_eq(track->role, "audio"))
            return TRACK_AUDIO;
    }

    if (track->has_codec) {
        if (codec_is(track->codec, "avc1") || codec_is(track->codec, "avc3") ||
            codec_is(track->codec, "hvc1") || codec_is(track->codec, "hev1"))
            return TRACK_VIDEO;
        if (codec_is(track->codec, "opus") || codec_is(track->codec, "mp4a"))
            return TRACK_AUDIO;
    }

    return TRACK_UNKNOWN;
}

/* channelConfig is a borrowed, unterminated span: not a C string. */
static unsigned parse_channels(moq_bytes_t value)
{
    unsigned channels = 0;

    if (value.len == 0 || value.len > 3)
        return 0;

    for (size_t i = 0; i < value.len; i++) {
        if (value.data[i] < '0' || value.data[i] > '9')
            return 0;
        channels = channels * 10 + (unsigned)(value.data[i] - '0');
    }

    return channels;
}

static void emit_track(const moq_msf_track_t *track, TrackRole role,
                       CatalogTrackFn on_track, void *ctx)
{
    CatalogTrack out = {0};
    moq_rcbuf_t *init = NULL;

    out.name  = track->name;
    out.role  = role;
    out.codec = track->has_codec ? track->codec : (moq_bytes_t){NULL, 0};

    if (track->has_channel_config)
        out.channels = parse_channels(track->channel_config);

    if (track->has_init_data) {
        if (moq_msf_decode_init_data(moq_alloc_default(), track->init_data,
                                     &init) == MOQ_OK) {
            out.init_data = moq_rcbuf_data(init);
            out.init_size = moq_rcbuf_len(init);
        } else {
            log_warn("cannot decode init data for track \"%.*s\"\n",
                     (int)track->name.len, (const char *)track->name.data);
        }
    }

    on_track(ctx, &out);
    moq_rcbuf_decref(init);
}

bool catalog_parse(const uint8_t *json, size_t size, CatalogTrackFn on_track,
                   void *ctx)
{
    moq_msf_catalog_t catalog;
    moq_bytes_t       document = {json, size};

    if (!json || !on_track)
        return false;

    if (moq_msf_catalog_parse(moq_alloc_default(), document,
                              &catalog) != MOQ_OK)
        return false;

    for (size_t i = 0; i < catalog.track_count; i++) {
        const moq_msf_track_t *track = &catalog.tracks[i];
        TrackRole              role  = classify(track);

        if (role != TRACK_UNKNOWN)
            emit_track(track, role, on_track, ctx);
    }

    moq_msf_catalog_cleanup(moq_alloc_default(), &catalog);
    return true;
}
