#!/bin/bash
set -e

# One image serves every OBS profile; OBS_PROTOCOL picks which service template
# is rendered, and with it which output OBS selects for the stream:
# moq -> obs-moq, srt -> ffmpeg_mpegts_muxer, whip -> obs-webrtc,
# rtmp -> rtmp_output.
OBS_PROTOCOL="${OBS_PROTOCOL:-moq}"

# What gets encoded is defined in publishers/encoding.env, bind-mounted
# here, and nowhere else; the FFmpeg publisher reads the same file. No
# transport may pick its own resolution, rate or bitrate, so a protocol
# comparison only ever measures transport.
ENCODING_CONFIG="${ENCODING_CONFIG:-/opt/benchmark/encoding.env}"
[ -r "$ENCODING_CONFIG" ] || {
    echo "no encoding config at $ENCODING_CONFIG: mount publishers/encoding.env there" >&2
    exit 1
}
set -a
. "$ENCODING_CONFIG"
set +a

# Without this route the publisher reaches the subscriber through the default
# gateway instead of the interceptor, so the run silently ignores the shaping.
# replace is idempotent, and a real failure must stop the container, not pass.
if [ -n "$OBS_ROUTE_TO" ] && [ -n "$OBS_ROUTE_VIA" ]; then
    ip route replace "$OBS_ROUTE_TO" via "$OBS_ROUTE_VIA"
fi

case "$OBS_PROTOCOL" in
    moq)
        export MOQ_RECEIVER_URL="${MOQ_RECEIVER_URL:-moqt://10.0.2.30:4443}"
        export MOQ_NAMESPACE="${MOQ_NAMESPACE:-benchmark}"
        ;;
    srt)
        # OBS reaches SRT through the rtmp_custom service: the srt:// prefix is
        # what makes it pick ffmpeg_mpegts_muxer. libsrt takes its options from
        # the URL query, where latency is in microseconds.
        SRT_OUTPUT_URL="${SRT_OUTPUT_URL:-srt://10.0.2.10:10080}"
        export SRT_STREAM_ID="${SRT_STREAM_ID:-}"
        if [ -n "$SRT_LATENCY_MS" ]; then
            case "$SRT_OUTPUT_URL" in
                *\?*) sep="&" ;;
                *) sep="?" ;;
            esac
            SRT_OUTPUT_URL="${SRT_OUTPUT_URL}${sep}latency=$((SRT_LATENCY_MS * 1000))"
        fi
        export SRT_PUBLISH_URL="$SRT_OUTPUT_URL"
        ;;
    rtmp)
        # rtmp_output accepts AAC only (encoded_audio_codecs = "aac"), so this
        # is the one profile that cannot use the codec encoding.env asks for.
        AUDIO_CODEC=aac
        # OBS splits the URL the way RTMP does: the service server is the
        # application and the key is the stream name under it.
        export RTMP_SERVER="${RTMP_SERVER:-rtmp://10.0.2.10:1935/live}"
        export RTMP_STREAM_KEY="${RTMP_STREAM_KEY:-stream}"
        ;;
    whip)
        # whip_custom is registered by obs-webrtc, which OBS's ubuntu preset
        # leaves out of the build (ENABLE_WEBRTC=false, no libdatachannel in
        # Ubuntu). Without the plugin OBS would start, find no service and
        # stream nothing, so fail here where the cause is obvious.
        find /usr -name obs-webrtc.so | grep -q . || {
            echo "obs-webrtc.so is missing: this OBS was built without WHIP." >&2
            echo "Rebuild it with LIBDATACHANNEL_PREFIX set (see moq-media-builds)." >&2
            exit 1
        }
        # whip_output declares encoded_audio_codecs = "opus" and nothing else;
        # with any other codec OBS finds no usable output and streams nothing.
        [ "$AUDIO_CODEC" = opus ] || {
            echo "whip needs AUDIO_CODEC=opus, not '$AUDIO_CODEC' ($ENCODING_CONFIG)" >&2
            exit 1
        }
        export WHIP_URL="${WHIP_URL:-http://10.0.2.30:8080/whip}"
        export WHIP_BEARER_TOKEN="${WHIP_BEARER_TOKEN:-}"
        ;;
    *)
        echo "unknown OBS_PROTOCOL '${OBS_PROTOCOL}' (expected moq, srt, whip or rtmp)" >&2
        exit 1
        ;;
esac

: "${VIDEO_SIZE:?not set in $ENCODING_CONFIG}"
: "${VIDEO_RATE:?not set in $ENCODING_CONFIG}"
: "${VIDEO_BITRATE_KBPS:?not set in $ENCODING_CONFIG}"
: "${VIDEO_GOP_SECONDS:?not set in $ENCODING_CONFIG}"
: "${VIDEO_X264_PRESET:?not set in $ENCODING_CONFIG}"
: "${VIDEO_X264_TUNE:?not set in $ENCODING_CONFIG}"
: "${VIDEO_PROFILE:?not set in $ENCODING_CONFIG}"
: "${AUDIO_CODEC:?not set in $ENCODING_CONFIG}"
: "${AUDIO_BITRATE_KBPS:?not set in $ENCODING_CONFIG}"
: "${AUDIO_SAMPLE_RATE:?not set in $ENCODING_CONFIG}"
: "${AUDIO_CHANNELS:?not set in $ENCODING_CONFIG}"

# basic.ini names the encoder, not the codec.
case "$AUDIO_CODEC" in
    opus) export OBS_AUDIO_ENCODER=ffmpeg_opus ;;
    aac)  export OBS_AUDIO_ENCODER=ffmpeg_aac ;;
    *)
        echo "unknown AUDIO_CODEC '$AUDIO_CODEC' in $ENCODING_CONFIG (expected opus or aac)" >&2
        exit 1
        ;;
esac

export VIDEO_WIDTH="${VIDEO_SIZE%x*}"
export VIDEO_HEIGHT="${VIDEO_SIZE#*x}"
export OBS_APPLY_SERVICE_SETTINGS="${OBS_APPLY_SERVICE_SETTINGS:-true}"
export VIDEO_INPUT="${VIDEO_INPUT:-testsrc=size=${VIDEO_SIZE}:rate=${VIDEO_RATE}}"
export VIDEO_INPUT_FORMAT="${VIDEO_INPUT_FORMAT-lavfi}"

# ffmpeg_source forces is_looping to false unless is_local_file is set, so the
# reference clip only loops through the local-file branch of the source.
if [ -n "$VIDEO_INPUT_FORMAT" ]; then
    export OBS_IS_LOCAL_FILE=false OBS_LOOPING=false
else
    [ -r "$VIDEO_INPUT" ] || {
        echo "no video at $VIDEO_INPUT: is ./media mounted?" >&2
        exit 1
    }
    export OBS_IS_LOCAL_FILE=true OBS_LOOPING=true
fi

export HOME="${HOME:-/root}"
export QT_QPA_PLATFORM=xcb
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/runtime}"
mkdir -p "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR"

# obs-x264 takes raw x264 arguments through its x264opts setting. The field
# stays out of streamEncoder.json unless a thread count is pinned, so a run
# that sets nothing keeps whatever x264 would have chosen on its own.
X264_OPTS_JSON=""
if [ -n "${VIDEO_X264_THREADS:-}" ]; then
    X264_OPTS_JSON=", \"x264opts\": \"threads=${VIDEO_X264_THREADS}\""
fi
export X264_OPTS_JSON

TEMPLATES=/opt/obs-benchmark
CONFIG_DIR="${HOME}/.config/obs-studio"
PROFILE_DIR="${CONFIG_DIR}/basic/profiles/Benchmark"
SCENES_DIR="${CONFIG_DIR}/basic/scenes"

mkdir -p "$PROFILE_DIR" "$SCENES_DIR"
printf '[General]\nEnableAutoUpdates=false\n' > "${CONFIG_DIR}/global.ini"
# PreviewEnabled=false keeps OBS from rendering the scene a second time for a
# preview nobody watches, which on the software rasterizer costs real CPU.
printf '[General]\nFirstRun=true\nConfirmOnExit=false\n[Basic]\nProfile=Benchmark\nProfileDir=Benchmark\nSceneCollection=Benchmark\nSceneCollectionFile=Benchmark.json\n[BasicWindow]\nPreviewEnabled=false\n' \
    > "${CONFIG_DIR}/user.ini"
for template in basic.ini streamEncoder.json; do
    envsubst < "${TEMPLATES}/${template}.tmpl" > "${PROFILE_DIR}/${template}"
done
envsubst < "${TEMPLATES}/service-${OBS_PROTOCOL}.json.tmpl" > "${PROFILE_DIR}/service.json"
envsubst < "${TEMPLATES}/scene-collection.json.tmpl" > "${SCENES_DIR}/Benchmark.json"

# OBS keeps its own log next to the config; through this link it lands in the
# run's output directory, where the orchestrator collects everything else.
if [ -d /output ] && [ ! -e "${CONFIG_DIR}/logs" ]; then
    mkdir -p /output/obs-logs
    ln -s /output/obs-logs "${CONFIG_DIR}/logs"
fi

export DISPLAY="${DISPLAY:-:99}"
export LIBGL_ALWAYS_SOFTWARE="${LIBGL_ALWAYS_SOFTWARE:-1}"

# The cores this container actually got. compose drops a cpuset that never
# reached it without saying so, so the affinity is read back here rather than
# trusted from the configuration.
echo "[cpuset] obs publisher on $(awk '/Cpus_allowed_list/{print $2}' /proc/self/status) ($(nproc) cores)"

# llvmpipe sizes its thread pool from the online cpu count and not from the
# affinity mask, so inside a cpuset it would start more threads than it has
# cores to run them on. nproc follows the mask.
export LP_NUM_THREADS="${LP_NUM_THREADS:-$(nproc)}"

XVFB_SIZE="${XVFB_SIZE:-1280x720}"

Xvfb "$DISPLAY" -screen 0 "${XVFB_SIZE}x24" -nolisten tcp &
for _ in $(seq 1 100); do
    [ -e "/tmp/.X11-unix/X${DISPLAY#:}" ] && break
    sleep 0.1
done

# t0 is the latency SEI that the bundled moq-x264 stamps at encoder output;
# X264_LATENCY_SEI=0 turns it off.
read -r -a extra_args <<< "${OBS_EXTRA_ARGS:-}"

exec obs --startstreaming --multi \
    --profile Benchmark --collection Benchmark \
    --disable-updater --disable-missing-files-check \
    "${extra_args[@]}"
