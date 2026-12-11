# Stage 1: build libmoq with the service tier and the picoquic adapter.
#
# LIBMOQ_COMMIT must match the libmoq the ffmpeg tarball was built against (the
# libmoq row of the tarball's BUILDINFO.md), so both ends speak the same drafts.
# The default is the commit of the paper's media builds, tag
# mhv27-paper-libmoq of qualabs/moq5 (docs/provenance.md).
#
# The managed picoquic facade needs picoquic's private headers, so libmoq must
# be configured against a picoquic SOURCE tree; scripts/setup_picoquic_deps.sh
# fetches the pinned picoquic and builds picotls.
FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391 AS libmoq-builder

ARG LIBMOQ_REPO=https://github.com/qualabs/moq5
ARG LIBMOQ_COMMIT=c55be9bc681cc356c748d9b95884e56beca82d98

RUN apt-get update && apt-get install -y \
    build-essential \
    ca-certificates \
    cmake \
    git \
    ninja-build \
    perl \
    pkg-config \
    libssl-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build/libmoq
RUN git init -q . \
    && git remote add origin "$LIBMOQ_REPO" \
    && git fetch -q --depth 1 origin "$LIBMOQ_COMMIT" \
    && git checkout -q --detach FETCH_HEAD

# picotls builds with -Werror, and gcc 13 on arm64 flags micro-ecc as
# maybe-uninitialized.
RUN CFLAGS="-Wno-error=maybe-uninitialized" scripts/setup_picoquic_deps.sh

RUN cmake -S . -B build -G Ninja \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DMOQ_BUILD_SERVICE=ON \
    -DMOQ_BUILD_MSF=ON \
    -DMOQ_BUILD_MEDIA_OBJECT=ON \
    -DMOQ_BUILD_LOC=ON \
    -DMOQ_BUILD_ADAPTER_PICOQUIC=ON \
    -DMOQ_BUILD_PQ_THREADED=ON \
    -DMOQ_BUILD_TESTS=OFF \
    -DMOQ_BUILD_EXAMPLES=OFF \
    -DCMAKE_INSTALL_PREFIX=/usr/local \
    -DMOQ_PICOQUIC_SOURCE_DIR=/build/libmoq/.deps/picoquic-ci/picoquic \
    -DMOQ_PICOTLS_PREFIX=/build/libmoq/.deps/picoquic-ci/picotls/build \
    && cmake --build build \
    && cmake --install build

# Stage 2: build the receiver against the freshly installed libmoq.
FROM libmoq-builder AS receiver-builder

WORKDIR /build/receiver
COPY subscribers/moq/Makefile .
COPY subscribers/moq/*.c subscribers/moq/*.h ./

RUN make \
    MOQ_PICOQUIC_SOURCE_DIR=/build/libmoq/.deps/picoquic-ci/picoquic \
    MOQ_PICOTLS_PREFIX=/build/libmoq/.deps/picoquic-ci/picotls/build

# picolog_t converts the receiver's binary logs (MOQ_BINLOG_DIR) to qlog or to
# a congestion-control CSV, and has to come from the same picoquic that wrote
# them. It is a convenience, so a picoquic that cannot build it does not fail
# the image: the logs can still be converted elsewhere at the same commit.
RUN mkdir -p /build/tools \
    && if cmake --build /build/libmoq/build --target picolog_t; then \
           find /build/libmoq/build -name picolog_t -type f -perm -u+x \
               -exec cp {} /build/tools/ \; ; \
       else \
           echo "WARNING: picolog_t did not build; the image ships without it" >&2; \
       fi

# Stage 3: runtime.
FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391

RUN apt-get update && apt-get install -y \
    iproute2 \
    openssl \
    && rm -rf /var/lib/apt/lists/*

COPY --from=receiver-builder /build/receiver/moq-receiver /usr/bin/moq-receiver
COPY --from=receiver-builder /build/tools/ /usr/local/bin/
COPY subscribers/moq/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
