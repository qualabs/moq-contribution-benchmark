FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391 AS builder

RUN apt-get update && apt-get install -y \
    build-essential \
    pkg-config \
    libgstreamer1.0-dev \
    libgstreamer-plugins-base1.0-dev \
    libgstreamer-plugins-bad1.0-dev \
    libsoup-3.0-dev \
    libjson-glib-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
COPY subscribers/shared/decoder/decoder.h shared/decoder/
COPY subscribers/shared/decoder/decoder.c shared/decoder/
COPY subscribers/shared/decoder/dump.h shared/decoder/
COPY subscribers/shared/decoder/dump.c shared/decoder/
COPY subscribers/shared/decoder/au_layout.h shared/decoder/
COPY subscribers/shared/decoder/au_layout.c shared/decoder/
COPY subscribers/shared/metrics/metrics.h shared/metrics/
COPY subscribers/shared/metrics/metrics.c shared/metrics/
COPY subscribers/webrtc/webrtc-gstreamer/receiver.h .
COPY subscribers/webrtc/webrtc-gstreamer/receiver.c .
COPY subscribers/webrtc/webrtc-gstreamer/receiver_config.h .
COPY subscribers/webrtc/webrtc-gstreamer/receiver_config.c .
COPY subscribers/webrtc/webrtc-gstreamer/pipeline.c .
COPY subscribers/webrtc/webrtc-gstreamer/signaling_whip.c .
RUN gcc -O2 -Wall -Ishared/decoder -Ishared/metrics \
    -o webrtc-receiver receiver.c receiver_config.c pipeline.c signaling_whip.c \
    shared/decoder/decoder.c shared/decoder/dump.c shared/decoder/au_layout.c shared/metrics/metrics.c \
    $(pkg-config --cflags --libs \
        gstreamer-1.0 \
        gstreamer-webrtc-1.0 \
        gstreamer-sdp-1.0 \
        libsoup-3.0 \
        json-glib-1.0) \
    -lpthread

FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391

RUN apt-get update && apt-get install -y \
    gstreamer1.0-plugins-base \
    gstreamer1.0-plugins-good \
    gstreamer1.0-plugins-bad \
    gstreamer1.0-nice \
    libsoup-3.0-0 \
    libjson-glib-1.0-0 \
    iproute2 \
    netcat-openbsd \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /build/webrtc-receiver /usr/bin/webrtc-receiver
COPY subscribers/webrtc/webrtc-gstreamer/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
