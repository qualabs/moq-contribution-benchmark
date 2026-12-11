#!/bin/bash
set -e

# One image serves every FFmpeg profile; FFMPEG_PROTOCOL picks the muxer, and
# with it the transport: moq -> moq, srt -> mpegts over srt,
# rtmp -> flv over rtmp, whip -> whip. Everything before the muxer is shared,
# so the four profiles differ only in transport.
FFMPEG_PROTOCOL="${FFMPEG_PROTOCOL:-moq}"

# What gets encoded is defined in publishers/encoding.env, bind-mounted
# here, and nowhere else; the OBS publisher reads the same file
ENCODING_CONFIG="${ENCODING_CONFIG:-/opt/benchmark/encoding.env}"
[ -r "$ENCODING_CONFIG" ] || {
    echo "no encoding config at $ENCODING_CONFIG: mount publishers/encoding.env there" >&2
    exit 1
}
set -a
. "$ENCODING_CONFIG"
set +a

: "${VIDEO_SIZE:?not set in $ENCODING_CONFIG}"
: "${VIDEO_RATE:?not set in $ENCODING_CONFIG}"
: "${VIDEO_BITRATE_KBPS:?not set in $ENCODING_CONFIG}"
: "${VIDEO_GOP_SECONDS:?not set in $ENCODING_CONFIG}"
: "${VIDEO_X264_PRESET:?not set in $ENCODING_CONFIG}"
: "${VIDEO_X264_TUNE:?not set in $ENCODING_CONFIG}"
: "${VIDEO_PROFILE:?not set in $ENCODING_CONFIG}"

VIDEO_GOP=$((VIDEO_GOP_SECONDS * VIDEO_RATE))

VIDEO_INPUT="${VIDEO_INPUT:-testsrc=size=${VIDEO_SIZE}:rate=${VIDEO_RATE}}"
VIDEO_INPUT_FORMAT="${VIDEO_INPUT_FORMAT-lavfi}"

in_args=(-re)
# After a stall, ffmpeg reads at -readrate_catchup until it is back on pace;
# unset keeps ffmpeg's default, 1.05 times the read rate.
if [ -n "${FFMPEG_READRATE_CATCHUP:-}" ]; then
    in_args+=(-readrate_catchup "$FFMPEG_READRATE_CATCHUP")
fi
filter_args=()
if [ -n "$VIDEO_INPUT_FORMAT" ]; then
    in_args+=(-f "$VIDEO_INPUT_FORMAT")
else
    # A file is the reference clip: loop it forever, and hold the geometry the
    # config asks for so a clip that no longer matches cannot change the
    # encode silently. Both are no-ops on a clip of the configured geometry.
    [ -r "$VIDEO_INPUT" ] || {
        echo "no video at $VIDEO_INPUT: is ./media mounted?" >&2
        exit 1
    }
    in_args+=(-stream_loop -1)
    filter_args=(-vf "scale=${VIDEO_SIZE%x*}:${VIDEO_SIZE#*x},fps=${VIDEO_RATE}")
fi
in_args+=(-i "$VIDEO_INPUT")

# Without this route the publisher reaches the subscriber through the default
# gateway instead of the interceptor, so the run silently ignores the shaping.
# replace is idempotent, and a real failure must stop the container, not pass.
if [ -n "$FFMPEG_ROUTE_TO" ] && [ -n "$FFMPEG_ROUTE_VIA" ]; then
    ip route replace "$FFMPEG_ROUTE_TO" via "$FFMPEG_ROUTE_VIA"
fi

FFMPEG_LOGLEVEL="${FFMPEG_LOGLEVEL:-info}"
PROGRESS_PATH="${FFMPEG_PROGRESS_PATH:-/output/ffmpeg_progress.log}"

# A feature the tarball was not built with would otherwise surface as an
# obscure muxer error, so each profile states what it needs.
require_muxer() {
    ffmpeg -hide_banner -muxers 2>/dev/null | grep -qE "^ *E +$1 " \
        || { echo "this ffmpeg has no '$1' muxer: $2" >&2; exit 1; }
}
require_protocol() {
    ffmpeg -hide_banner -protocols 2>/dev/null | grep -qE "^ *$1$" \
        || { echo "this ffmpeg has no '$1' protocol: $2" >&2; exit 1; }
}

# Per-protocol output arguments; everything else is common.
out_args=()

case "$FFMPEG_PROTOCOL" in
    moq)
        require_muxer moq "rebuild the tarball with --enable-libmoq"
        MOQ_RECEIVER_URL="${MOQ_RECEIVER_URL:-moqt://10.0.2.30:4443}"
        out_args=(-moq_namespace "${MOQ_NAMESPACE:-benchmark}" -moq_insecure 1
                  -f moq "$MOQ_RECEIVER_URL")
        ;;
    srt)
        require_muxer mpegts "this build is unusually trimmed"
        require_protocol srt "rebuild the tarball with --enable-libsrt"
        SRT_OUTPUT_URL="${SRT_OUTPUT_URL:-srt://10.0.2.10:10080}"
        # libsrt takes its options from the URL query and reads latency in
        # microseconds, so the benchmark's millisecond knob is scaled here.
        # This is the same unit the OBS SRT profile uses, keeping them comparable.
        if [ -n "$SRT_LATENCY_MS" ]; then
            case "$SRT_OUTPUT_URL" in
                *\?*) sep="&" ;;
                *) sep="?" ;;
            esac
            SRT_OUTPUT_URL="${SRT_OUTPUT_URL}${sep}latency=$((SRT_LATENCY_MS * 1000))"
        fi
        out_args=(-f mpegts "$SRT_OUTPUT_URL")
        ;;
    rtmp)
        require_muxer flv "this build is unusually trimmed"
        require_protocol rtmp "this build is unusually trimmed"
        # FLV carries SPS and PPS in its sequence header, so no header
        # repetition is wanted here.
        # RTMP_TCP_NODELAY=1 sets the rtmp protocol's tcp_nodelay option, which
        # turns off Nagle on its TCP socket (rtmpproto.c passes it to tcp.c);
        # FFmpeg leaves it at 0, so Nagle is on by default.
        rtmp_opts=()
        [ "${RTMP_TCP_NODELAY:-0}" = "1" ] && rtmp_opts=(-tcp_nodelay 1)
        out_args=(-f flv "${rtmp_opts[@]}" "${RTMP_OUTPUT_URL:-rtmp://10.0.2.10:1935/live/stream}")
        ;;
    whip)
        require_muxer whip "rebuild the tarball from a branch that carries the whip muxer"
        WHIP_URL="${WHIP_URL:-http://10.0.2.30:8080/whip}"
        # The muxer POSTs an SDP offer, so the endpoint has to be listening
        # before ffmpeg starts; a refused connection is fatal, not retried.
        authority="${WHIP_URL#*://}"; authority="${authority%%/*}"
        whip_host="${authority%%:*}"; whip_port="${authority##*:}"
        [ "$whip_port" = "$whip_host" ] && whip_port=80
        deadline=$((SECONDS + ${WHIP_WAIT_SECONDS:-60}))
        until (exec 3<>"/dev/tcp/${whip_host}/${whip_port}") 2>/dev/null; do
            if [ "$SECONDS" -ge "$deadline" ]; then
                echo "WHIP endpoint ${whip_host}:${whip_port} did not come up in time" >&2
                exit 1
            fi
            sleep 1
        done
        # The whip muxer rejects B frames and needs a parsable profile/level in
        # the SPS; zerolatency and the baseline profile come from encoding.env,
        # which every transport shares.
        out_args=(-strict experimental -f whip "$WHIP_URL")
        ;;
    *)
        echo "unknown FFMPEG_PROTOCOL '${FFMPEG_PROTOCOL}' (expected moq, srt, rtmp or whip)" >&2
        exit 1
        ;;
esac

# The cores this container actually got. compose drops a cpuset that never
# reached it without saying so, so the affinity is read back here rather than
# trusted from the configuration.
echo "[cpuset] ffmpeg publisher on $(awk '/Cpus_allowed_list/{print $2}' /proc/self/status) ($(nproc) cores)"

threads_args=()
if [ -n "${VIDEO_X264_THREADS:-}" ]; then
    threads_args=(-threads "$VIDEO_X264_THREADS")
fi

# t0 is the latency SEI that the bundled moq-x264 stamps at encoder output;
# X264_LATENCY_SEI=0 turns it off. Video only, so the profiles differ only in
# transport; the OBS publisher is the one that carries audio.
#
# Rate control is CBR, the same one the OBS publisher gets from
# streamEncoder.json: obs-x264 maps CBR to a VBV whose max rate and buffer
# size both equal the bitrate, plus x264's filler. Spelling it out here is
# what keeps the premise of encoding.env true, that the profiles differ only
# in transport. Without the VBV cap -b:v only holds the long run average, so
# an I frame bursts past whatever the interceptor is shaping to and the queue
# it builds reads as transport latency; without the filler ffmpeg puts fewer
# bytes on the wire than OBS does on the same scene.
exec ffmpeg -hide_banner -nostdin -loglevel "$FFMPEG_LOGLEVEL" \
    -progress "$PROGRESS_PATH" -stats_period 1 \
    "${in_args[@]}" \
    "${filter_args[@]}" \
    -c:v libx264 -pix_fmt yuv420p \
    "${threads_args[@]}" \
    -preset "$VIDEO_X264_PRESET" -tune "$VIDEO_X264_TUNE" \
    -profile:v "$VIDEO_PROFILE" \
    -g "$VIDEO_GOP" -b:v "${VIDEO_BITRATE_KBPS}k" \
    -maxrate "${VIDEO_BITRATE_KBPS}k" -bufsize "${VIDEO_BITRATE_KBPS}k" \
    -x264-params filler=1 \
    -an \
    "${out_args[@]}"
