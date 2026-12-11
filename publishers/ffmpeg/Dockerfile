# The ffmpeg tarball from moq-media-builds is linked against glibc 2.43, so the
# runtime must be Ubuntu 26.04 amd64 or newer. One image serves every FFmpeg
# profile, the way publishers/obs/ serves every OBS one: FFMPEG_PROTOCOL picks
# the muxer at run time, so the four profiles share this binary and with it the
# moq-x264 latency SEI that stamps t0.
#
# The tarball links libsrt dynamically once it is built with --enable-libsrt,
# hence the runtime package here.
FROM --platform=linux/amd64 ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

RUN apt-get update && apt-get install -y \
    iproute2 \
    libsrt1.5-openssl \
    libzstd1 \
    zlib1g \
    && rm -rf /var/lib/apt/lists/*

COPY publishers/ffmpeg/dist/ /tmp/dist/
RUN set -e; \
    tarballs=$(ls /tmp/dist/ffmpeg-*-linux-x86_64.tar.gz); \
    [ "$(echo "$tarballs" | wc -l)" -eq 1 ] \
        || { echo "expected exactly one ffmpeg tarball in publishers/ffmpeg/dist/" >&2; exit 1; }; \
    mkdir -p /opt/ffmpeg; \
    tar -xzf "$tarballs" -C /opt/ffmpeg --strip-components=1; \
    ln -s /opt/ffmpeg/ffmpeg /usr/local/bin/ffmpeg; \
    rm -rf /tmp/dist; \
    ffmpeg -hide_banner -encoders | grep -q libx264
# Which muxer or protocol each profile needs is checked at run time instead, so
# a tarball missing one feature only fails the profile that wants it.

COPY publishers/encoding.env /opt/benchmark/encoding.env
COPY publishers/ffmpeg/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
