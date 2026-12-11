# OBS publisher

One image for the four OBS profiles, mirroring `publishers/ffmpeg/`.
`OBS_PROTOCOL` picks which service template is rendered, and with it the output
OBS selects:

| `OBS_PROTOCOL` | Profile | OBS output |
|---|---|---|
| `moq` | `moq-obs` | `obs-moq` plugin (IETF MOQT, relay-less) |
| `srt` | `srt-obs` | `ffmpeg_mpegts_muxer` (native) |
| `rtmp` | `rtmp-obs` | `rtmp_output` (native) |
| `whip` | `webrtc-obs` | `obs-webrtc` plugin |

OBS runs headless under Xvfb with Mesa's software rasterizer, started with
`--startstreaming` so no UI interaction is needed. The packages come from
`dist/` (see its `README.md`). x86_64 Linux only.

## encoding.env

What the publisher streams is stated in `../encoding.env`, and only there:
source, resolution, frame rate, bitrate, keyframe interval, x264 preset and
tune, H.264 profile, and the audio codec, bitrate, sample rate and channel
setup. The FFmpeg publisher reads the same file, so the two cannot drift
apart; the audio section applies to this publisher alone, since the FFmpeg
profiles are video only.

## config/

OBS normally writes these files itself when you configure it through the UI.
Here they are generated from templates at container start, with `envsubst`
filling the `${...}` placeholders, and dropped where OBS looks for them:

| Template | Rendered to | Answers |
|---|---|---|
| `basic.ini.tmpl` | `profiles/Benchmark/basic.ini` | encoder ids, canvas size, frame rate, audio track |
| `streamEncoder.json.tmpl` | `profiles/Benchmark/streamEncoder.json` | x264 settings (bitrate, preset, tune, keyint, profile) |
| `service-<proto>.json.tmpl` | `profiles/Benchmark/service.json` | where to publish, and which output that implies |
| `scene-collection.json.tmpl` | `scenes/Benchmark.json` | what gets captured |

The scene collection holds a single scene with one `ffmpeg_source` reading
`VIDEO_INPUT` from `encoding.env` — by default `/media/reference.mp4`, the clip
the FFmpeg publisher encodes too, which is what makes the two comparable. The
scene item places it at 0,0 unscaled and uncropped, so nothing resamples
before the encoder.

`ffmpeg_source` has two modes and only one of them loops: `ffmpeg_source_update`
forces `is_looping` to false unless `is_local_file` is set. The entrypoint
therefore renders the source in local-file mode (`local_file`, `looping`)
whenever `VIDEO_INPUT_FORMAT` is empty, and in `input` mode (`input`,
`input_format`, no looping) when it names a format such as `lavfi`.

## Hardcoded ids in scene-collection.json.tmpl

**`canvas_uuid`** — not a UUID we chose. `6c69626f-6273-4c00-9d88-c5136d61696e`
is `MAIN_CANVAS_UUID`, a constant in `libobs/obs-canvas.c`; its bytes spell
`libobs`…`main` in ASCII. Since OBS 32 a scene declares which canvas it belongs
to, and libobs resolves this one with `obs_get_canvas_by_uuid()`. Copy it
verbatim; inventing a value here leaves the scene with no canvas.

**`uuid` / `source_uuid`** — these two are ours, and only have to match each
other: the scene item points at the source by UUID. `scene_load_item()` falls
back to looking the source up by `name` when the UUID misses, so a mismatch
alone is survivable — but desynchronise them *and* rename the source and the
scene loads empty, which streams black with only a warning in the OBS log.

**`prev_ver`** — the `LIBOBS_API_VER` of the OBS that wrote the file, encoded as
`(major << 24) | (minor << 16) | patch`. `537001986` is `0x20020002`, so 32.2.2.
OBS compares it against thresholds to decide whether to run compatibility
migrations when loading a source. It only matters relative to those thresholds,
which is why a value from a slightly different build is harmless.

Note that `prev_ver` sits on the `Scene` source but not on `Video`, which
therefore loads as version 0 and runs every migration. Both current ones only
touch audio monitoring, and `ffmpeg_source` does not declare
`OBS_SOURCE_MONITOR_BY_DEFAULT`, so for this source they are no-ops — by
coincidence rather than by design. A source that does monitor by default would
get monitoring forced on; adding `prev_ver` to the `Video` block too would
close that.
