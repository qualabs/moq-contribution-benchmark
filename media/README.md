# media/

`reference.mp4` is the clip both publishers stream, checked in so every machine
runs the same pixels: 10 seconds of lavfi `testsrc2`, 1920x1080 at 30 fps,
H.264 without audio, 9.2 MB. The directory is bind-mounted read-only at
`/media` in every publisher container, and `publishers/encoding.env`,
which both publishers read, points `VIDEO_INPUT` at it. OBS loops it
through the `looping` setting of its `ffmpeg_source`, FFmpeg with
`-stream_loop -1`.

`testsrc2` rather than the `testsrc` the benchmark used before: under the
publishers' settings (`ultrafast`, `zerolatency`, CBR 4000 kbps) `testsrc`
encodes to about 1900 kbps, so half the configured bitrate never reached the
wire. `testsrc2` lands on 4000 kbps.

It is stored at CRF 20, roughly 7.7 Mbps, so the publishers re-encode from
well above the 4000 kbps they target.

To replace it, keep the geometry equal to `VIDEO_SIZE` and `VIDEO_RATE` in
`publishers/encoding.env` — neither publisher scales — and commit the new file:

```bash
ffmpeg -f lavfi -i "testsrc2=size=1920x1080:rate=30" -t 10 \
    -vf format=yuv420p -c:v libx264 -preset veryslow -crf 20 -g 30 -an \
    -movflags +faststart media/reference.mp4
```
