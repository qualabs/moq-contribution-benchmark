# The OBS packages from moq-media-builds are built on Ubuntu 26.04 amd64, so the
# runtime must match. 
FROM --platform=linux/amd64 ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    gettext-base \
    iproute2 \
    libgl1-mesa-dri \
    xauth \
    xvfb \
    && rm -rf /var/lib/apt/lists/*

COPY publishers/obs/dist/ /tmp/dist/
RUN set -e; \
    obs_deb=$(ls /tmp/dist/obs-studio-*.deb); \
    plugin_deb=$(ls /tmp/dist/obs-moq-*.deb); \
    [ "$(echo "$obs_deb" | wc -l)" -eq 1 ] && [ "$(echo "$plugin_deb" | wc -l)" -eq 1 ] \
        || { echo "expected one obs-studio and one obs-moq .deb in publishers/obs/dist/" >&2; exit 1; }; \
    apt-get update; \
    apt-get install -y --no-install-recommends "$obs_deb" "$plugin_deb"; \
    rm -rf /tmp/dist /var/lib/apt/lists/*; \
    obs_x264=$(find /usr -name obs-x264.so | head -1); \
    [ -n "$obs_x264" ] || { echo "obs-x264.so is not in the OBS package" >&2; exit 1; }; \
    grep -qa "X264_LATENCY_SEI=" "$obs_x264" \
        || { echo "obs-x264.so does not carry the latency SEI x264" >&2; exit 1; }; \
    find /usr -name obs-moq.so | grep -q . \
        || { echo "obs-moq.so is not in the plugin package" >&2; exit 1; }

COPY publishers/obs/config/ /opt/obs-benchmark/

COPY publishers/encoding.env /opt/benchmark/encoding.env
COPY publishers/obs/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
