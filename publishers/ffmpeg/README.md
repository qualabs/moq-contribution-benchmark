# FFmpeg publisher

One image for the four FFmpeg profiles, mirroring `publishers/obs/`.
`FFMPEG_PROTOCOL` picks the muxer at run time:

| `FFMPEG_PROTOCOL` | Profile | Output | URL variable |
|---|---|---|---|
| `moq` | `moq-ffmpeg` | `-f moq` (IETF MOQT, relay-less) | `MOQ_RECEIVER_URL` |
| `srt` | `srt-ffmpeg` | `-f mpegts` over `srt://` | `SRT_OUTPUT_URL` |
| `rtmp` | `rtmp-ffmpeg` | `-f flv` over `rtmp://` | `RTMP_OUTPUT_URL` |
| `whip` | `webrtc-ffmpeg` | `-f whip` | `WHIP_URL` |

Everything before the muxer is shared — the same input and the same libx264
settings — so the four profiles differ only in transport. They are video only
(`-an`); the OBS publisher is the one that carries audio.

## encoding.env

What the publisher streams is stated in `../encoding.env`, and only there:
input, resolution, frame rate, bitrate, keyframe interval, x264 preset and
tune, and H.264 profile. The OBS publisher reads the same file, so the two
cannot drift apart; its audio section does not apply here, since these
profiles are video only. By default the input is `/media/reference.mp4`, the clip
the OBS publisher loops too; ffmpeg loops it with `-stream_loop -1` and holds
it to the configured size and rate, so a clip that no longer matches cannot
change the encode quietly. No transport may set its own. 

The binary comes from the tarball in `dist/` (see its `README.md`), the same
one for every profile, so they also share the moq-x264 latency SEI that stamps
t0. `X264_LATENCY_SEI=0` turns it off. x86_64 Linux only: the tarball targets
Ubuntu 26.04 amd64.

Each profile checks at startup for the muxer or protocol it needs and fails
with a message naming the missing build flag, so a trimmed tarball only breaks
the profile that wants it. `srt` is the one that needs `--enable-libsrt`.

```bash
./run.sh moq-ffmpeg    ./run.sh srt-ffmpeg
./run.sh rtmp-ffmpeg   ./run.sh webrtc-ffmpeg
```

See the per-profile sections of [docs/architecture.md](../../docs/architecture.md) for topology, environment
variables and the interop constraints of each muxer.
