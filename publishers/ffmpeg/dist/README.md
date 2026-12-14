# ffmpeg tarball

Copy exactly one `ffmpeg-<sha>-x264-<sha>-linux-x86_64.tar.gz` into this directory before building any of the FFmpeg profiles (`moq-ffmpeg`, `srt-ffmpeg`, `rtmp-ffmpeg`, `webrtc-ffmpeg`), which share one image:

```bash
cp <media-build>/ffmpeg-*-linux-x86_64.tar.gz publishers/ffmpeg/dist/
```

The tarball targets Ubuntu 26.04 amd64. It is produced by a media build that
compiles x264 with the latency SEI, FFmpeg with the MoQ muxer, and libmoq
(qualabs/moq5). The media builds of our measurement rounds are published as
the `mhv27-paper-*` pre-releases of
[qualabs/moq-media-builds](https://github.com/qualabs/moq-media-builds/releases)
(see the [README](../../../README.md#media-binaries)), and the tarballs those
rounds used are identified by sha256 in
[docs/provenance.md](../../../docs/provenance.md).

`srt-ffmpeg` needs a tarball built with `--enable-libsrt`; the other three
work without it. Each profile checks at startup for the muxer or protocol it
needs, so a trimmed tarball only fails the profile that wants the missing one.

The tarball is gitignored. The receiver in `subscribers/moq/Dockerfile` pins
the libmoq commit (`LIBMOQ_COMMIT`), so check that it matches the `libmoq` row
of the media build's `BUILDINFO.md`.
