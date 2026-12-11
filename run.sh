#!/bin/bash
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROFILE="$1"

if [ -z "$PROFILE" ]; then
  echo "Usage: ./run.sh <protocol>"
  echo "       ./run.sh benchmark [--protocols p1,p2] [--duration N] [--test ID]"
  echo ""
  echo "Every profile publishes with either the moq-media-builds OBS or the"
  echo "moq-media-builds FFmpeg, so the two publishers share the moq-x264"
  echo "latency SEI and the profiles differ only in transport."
  echo ""
  echo "Protocols:"
  echo "  moq-obs          - IETF MOQT (OBS + obs-moq -> libmoq receiver, relay-less)"
  echo "  moq-ffmpeg       - IETF MOQT (FFmpeg moq muxer -> libmoq receiver, relay-less)"
  echo "  srt-obs          - SRT (OBS mpegts output -> GStreamer subscriber)"
  echo "  srt-ffmpeg       - SRT (FFmpeg mpegts over srt -> GStreamer subscriber)"
  echo "  rtmp-obs         - RTMP (OBS rtmp output -> libav receiver)"
  echo "  rtmp-ffmpeg      - RTMP (FFmpeg flv over rtmp -> libav receiver)"
  echo "  webrtc-obs       - WebRTC (OBS WHIP output -> GStreamer receiver)"
  echo "  webrtc-ffmpeg    - WebRTC (FFmpeg whip muxer -> GStreamer receiver)"
  echo ""
  echo "CPU pinning:"
  echo "  cpuset-suggest   - Print a cpuset allocation for this host (see .env.example)"
  echo ""
  echo "Benchmark:"
  echo "  benchmark        - Run automated benchmark orchestrator and generate reports"
  echo "    --protocols    - Comma-separated protocols to benchmark (default: all)"
  echo "    --duration     - Override collection duration in seconds"
  echo "    --test         - Test case ID (default: 1)"
  exit 1
fi

# The cpusets live in .env so that compose and this script agree on them; the
# shell needs them too, since the preflight below reads the environment.
if [ -f "$SCRIPT_DIR/.env" ]; then
    set -a
    . "$SCRIPT_DIR/.env"
    set +a
fi

if [ "$PROFILE" = "cpuset-suggest" ]; then
    cd "$SCRIPT_DIR"
    exec python3 -m benchmark.cpuset --suggest
fi

# A cpuset docker would reject fails at container start, where it reads as an
# unrelated startup error. Fail here instead, before anything is built.
(cd "$SCRIPT_DIR" && PROJECT_ROOT="$SCRIPT_DIR" python3 -m benchmark.cpuset --check) || exit 1

if [ "$PROFILE" = "benchmark" ]; then
  shift
  echo "=== Running benchmark orchestrator ==="
  cd "$SCRIPT_DIR"
  docker compose --profile benchmark run --build --rm benchmark "$@"
  exit 0
fi

require_ffmpeg_tarball() {
  ls "$SCRIPT_DIR"/publishers/ffmpeg/dist/ffmpeg-*-linux-x86_64.tar.gz >/dev/null 2>&1 \
    || { echo "No ffmpeg tarball in publishers/ffmpeg/dist/ (see its README.md)"; exit 1; }
}

require_obs_packages() {
  { ls "$SCRIPT_DIR"/publishers/obs/dist/obs-studio-*.deb >/dev/null 2>&1 \
    && ls "$SCRIPT_DIR"/publishers/obs/dist/obs-moq-*.deb >/dev/null 2>&1; } \
    || { echo "No OBS packages in publishers/obs/dist/ (see its README.md)"; exit 1; }
}

# The profiles that share a subscriber also share its container name and IP, so
# only one of each group can run at a time.
case "$PROFILE" in
  moq-obs)       require_obs_packages ;;
  moq-ffmpeg)    require_ffmpeg_tarball ;;
  srt-obs)       require_obs_packages;    SIBLINGS="srt-ffmpeg" ;;
  srt-ffmpeg)    require_ffmpeg_tarball;  SIBLINGS="srt-obs" ;;
  rtmp-obs)      require_obs_packages;    SIBLINGS="rtmp-ffmpeg" ;;
  rtmp-ffmpeg)   require_ffmpeg_tarball;  SIBLINGS="rtmp-obs" ;;
  webrtc-obs)    require_obs_packages;    SIBLINGS="webrtc-ffmpeg" ;;
  webrtc-ffmpeg) require_ffmpeg_tarball;  SIBLINGS="webrtc-obs" ;;
  *)
    echo "Unknown protocol: $PROFILE"
    echo "Available: moq-obs, moq-ffmpeg, srt-obs, srt-ffmpeg, rtmp-obs, rtmp-ffmpeg, webrtc-obs, webrtc-ffmpeg"
    exit 1
    ;;
esac

export HOST_OUTPUT_DIR="./output/$PROFILE"
export HOST_PUBLISHER_OUTPUT_DIR="./output/$PROFILE/publisher"

cd "$SCRIPT_DIR"
for sibling in ${SIBLINGS:-}; do
  docker compose --profile "$sibling" down 2>/dev/null || true
done

echo "=== Stopping any running $PROFILE services ==="
docker compose --profile "$PROFILE" down

echo "=== Starting $PROFILE ==="
LOG_DIR="$SCRIPT_DIR/output/$PROFILE"
LOG_FILE="$LOG_DIR/$PROFILE.log"
mkdir -p "$LOG_DIR"
trap 'docker compose --profile "$PROFILE" down' EXIT
docker compose --profile "$PROFILE" up --build 2>&1 | tee "$LOG_FILE"
