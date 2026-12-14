# OBS packages

Copy exactly one `obs-studio-*.deb` and one `obs-moq-*.deb` into this directory before building any of the OBS profiles (`moq-obs`, `srt-obs`, `webrtc-obs`, `rtmp-obs`):

```bash
cp <media-build>/obs-studio-*.deb publishers/obs/dist/
cp <media-build>/obs-moq-*.deb publishers/obs/dist/
```

The packages target Ubuntu 26.04 amd64. They are produced by a media build
that compiles OBS Studio (openmoq/obs-studio), the obs-moq plugin
(openmoq/openmoq-plugin), libmoq (qualabs/moq5) and libdatachannel from source.
The media builds of our measurement rounds that include OBS are published as
the `mhv27-paper-20261030-194143-*` pre-releases of
[qualabs/moq-media-builds](https://github.com/qualabs/moq-media-builds/releases)
(see the [README](../../../README.md#media-binaries)), and the packages those
rounds used are identified by sha256 in
[docs/provenance.md](../../../docs/provenance.md). Build obs-moq against the
libmoq the receiver pins (`LIBMOQ_COMMIT` in `subscribers/moq/Dockerfile`).

All four profiles share this image, so the `obs-moq` package is required even
for `srt-obs`, `webrtc-obs` and `rtmp-obs`, where the plugin is installed but
unused.

`webrtc-obs` additionally needs an OBS built **with WHIP**: upstream's `ubuntu`
preset sets `ENABLE_WEBRTC: false`, so a stock package has no `obs-webrtc.so`.
An OBS built with libdatachannel has it; `webrtc-obs` fails at startup with a
clear message if the package lacks it.

The packages are gitignored. The receiver in `subscribers/moq/Dockerfile` pins
the libmoq commit (`LIBMOQ_COMMIT`), so check that it matches the `libmoq` row
of the media build's `BUILDINFO.md`.
