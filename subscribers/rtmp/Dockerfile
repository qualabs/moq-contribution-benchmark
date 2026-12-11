FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391 AS builder

RUN apt-get update && apt-get install -y \
    build-essential \
    pkg-config \
    libgstreamer1.0-dev \
    libgstreamer-plugins-base1.0-dev \
    libavcodec-dev \
    libavformat-dev \
    libavutil-dev \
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
COPY subscribers/rtmp/receiver.c .
RUN gcc -O2 -Wall -Wextra -Ishared/decoder -Ishared/metrics \
    -o receiver receiver.c shared/decoder/decoder.c shared/decoder/dump.c shared/decoder/au_layout.c shared/metrics/metrics.c \
    $(pkg-config --cflags --libs gstreamer-1.0 gstreamer-app-1.0 libavcodec libavformat libavutil) \
    -lm -lpthread

FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391

RUN apt-get update && apt-get install -y \
    gstreamer1.0-plugins-base \
    gstreamer1.0-plugins-good \
    gstreamer1.0-plugins-bad \
    libavcodec60 \
    libavformat60 \
    libavutil58 \
    iproute2 \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /build/receiver /usr/bin/rtmp-receiver
COPY subscribers/rtmp/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 1935

ENTRYPOINT ["/entrypoint.sh"]
