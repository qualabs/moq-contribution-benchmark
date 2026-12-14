# MOQ contribution benchmark

A benchmark harness for first-mile live contribution: it compares **IETF MOQT** (MOQ), **SRT**, **RTMP** and
**WebRTC/WHIP** under emulated network conditions, each published by two tools, a patched **OBS Studio** and a patched
**FFmpeg**, into a receiver per protocol. A paper describing the methodology and results is in preparation.

This repository holds the harness and its documentation. The media binaries our measurement rounds used are published
(see [Media binaries](#media-binaries)); the measured data will follow in a later release (see [Data](#data)).

## What it measures

Every publisher encodes the same clip (`media/reference.mp4`, 1080p30 H.264 at 4 Mbit/s, 2 s GOP) and its x264 stamps
each frame with a latency SEI: a `CLOCK_REALTIME` capture timestamp, a frame counter and the frame type. Each receiver
records one row per frame it gets (`t1_ns,t0_ns,latency_ns,frame_seq,frame_type`, plus `complete` where a frame can
arrive partial), so every protocol is measured the same way, at the frame level. A network interceptor between the two
applies each phase's conditions with `tc`/`netem`, from one seed per run, so every lane of a run sees the same network.

Suites (`benchmark/tests/`, one YAML each; there is no suite 4):

| Suite | Condition |
|---|---|
| 1 | Stable network |
| 2 | Random and burst packet loss, and outages in time (Wi-Fi- and cellular-like) |
| 3 | Network jitter |
| 5 | Stream recovery after a silent loss and after an unreachable network |
| 6 | IP address change mid-stream |
| 7 | Track preservation (audio and video) under bandwidth pressure |
| 8 | Capacity drop to and below the source rate, with a short bottleneck queue |
| 9, 10, 11 | Suites 3, 5 and 6 with a 30 ms base delay each way |
| 12 | Jitter without reordering |

The orchestrator's report (`report.md`, `report.json`) gives per phase and lane: latency percentiles (P50, P95),
frames lost (I and P), frames out of order, frames received incomplete, video drops, time to first frame, and for
outages and address changes the disconnection, reconnection and time without video. Our analysis derives its metrics from
the same per-frame records, against the encoder's 30 fps schedule (frame *k* due at *s*<sub>0</sub> + *k*/30 s):

- **Decodable on time**, the main one: the share of scheduled frames that arrived complete, with every earlier frame
  of their GOP, within 500 ms of their schedule, that is, the frames a live player with a 500 ms playout delay
  shows without a freeze; frames a publisher never produced count as missed.
- **Complete on time**: the same without the GOP condition.
- **P95 latency** against the schedule.
- **Time without decodable video** beyond an outage or address change, with a lower bound when a lane never recovers.

The analysis scripts that compute these from the per-frame records are not part of this release.

## Citing

If you use this benchmark, please cite the software; the metadata is in [CITATION.cff](CITATION.cff).

## Requirements

- **Docker** with Compose v2, on **x86_64 Linux**. The publishers' binaries target **Ubuntu 26.04 amd64** (the OBS and
  FFmpeg images are built on it) and OBS compositing under emulation is far too slow to measure anything. The receivers
  build on Ubuntu 24.04. The orchestrator runs in its own container (Python 3.12), so the host needs no Python to run
  the benchmark (`./run.sh cpuset-suggest` alone runs `python3` on the host).
- A host kernel whose netem keeps the seed (`bandwidth.sh` checks it and fails otherwise).
- For the unit tests: Python 3.12 or later and `pip install -r requirements.txt` (PyYAML only).
- For GCP runs: Terraform 1.9 or later, the Google Cloud SDK, `jq`, and a project of your own
  ([infra/gcp](infra/gcp/README.md)).

## Media binaries

The publishers need binaries this repository does not build:

- `publishers/ffmpeg/dist/`: one `ffmpeg-<sha>-x264-<sha>-linux-x86_64.tar.gz` (FFmpeg with the MoQ muxer and x264 with
  the latency SEI, linked against libmoq).
- `publishers/obs/dist/`: one `obs-studio-*.deb` and one `obs-moq-*.deb` (OBS Studio built with WHIP, and the obs-moq
  plugin).

The binaries our measurement rounds used are published as pre-releases of
[qualabs/moq-media-builds](https://github.com/qualabs/moq-media-builds), one per QUIC congestion control compiled into
libmoq: [`mhv27-paper-20261030-194143-cubic`](https://github.com/qualabs/moq-media-builds/releases/tag/mhv27-paper-20261030-194143-cubic) and
[`mhv27-paper-20261030-194143-bbr`](https://github.com/qualabs/moq-media-builds/releases/tag/mhv27-paper-20261030-194143-bbr) (FFmpeg and OBS), and
[`mhv27-paper-20261117-bbr`](https://github.com/qualabs/moq-media-builds/releases/tag/mhv27-paper-20261117-bbr) and
[`mhv27-paper-20261117-bbr1`](https://github.com/qualabs/moq-media-builds/releases/tag/mhv27-paper-20261117-bbr1) (FFmpeg only). Each carries its `BUILDINFO.md` and
`SHA256SUMS`, and needs no account to download:

```bash
tag=mhv27-paper-20261030-194143-cubic
url="https://github.com/qualabs/moq-media-builds/releases/download/$tag"
mkdir "media-build-$tag" && cd "media-build-$tag"
curl -fsSLO "$url/SHA256SUMS" && awk '{print $2}' SHA256SUMS | while read -r f; do curl -fsSLO "$url/$f"; done
sha256sum -c SHA256SUMS && cd ..
cp "media-build-$tag"/ffmpeg-*-linux-x86_64.tar.gz publishers/ffmpeg/dist/
cp "media-build-$tag"/obs-studio-*.deb "media-build-$tag"/obs-moq-*.deb publishers/obs/dist/
```

qualabs/moq-media-builds also rebuilds them from source with Docker, and every repository it clones is public. The
FFmpeg source is public: the builds our measurement rounds used were compiled from a tree identical to
[openmoq/FFmpeg `b30809d1`](https://github.com/openmoq/FFmpeg/commit/b30809d120253c004eda83ed4a6df18bfa34394d)
(built as qualabs/moq-mpeg `3bca28af`), linked against [qualabs/moq5](https://github.com/qualabs/moq5) `c55be9bc`
(tag `mhv27-paper-libmoq`), and x264 with the latency SEI from
[qualabs/moq-x264 `648699ee`](https://github.com/qualabs/moq-x264/commit/648699ee2cd3fa57b4387aee9adaf6660cbc7fa1). Later openmoq/FFmpeg
commits (publisher priorities, LOC capture time, interleaving) are not in the measured build. The sha256 of each
artifact and every component commit are in [docs/provenance.md](docs/provenance.md). The MoQ receiver builds libmoq from the public
[qualabs/moq5](https://github.com/qualabs/moq5) at the commit our measurement rounds used (tag `mhv27-paper-libmoq`), so it needs nothing
from `dist/`. Each `dist/` directory has a README with the details.

## Running locally

```bash
# Build the images once (or after a Dockerfile change)
docker compose --profile moq-obs --profile moq-ffmpeg --profile srt-obs --profile srt-ffmpeg \
  --profile rtmp-obs --profile rtmp-ffmpeg --profile webrtc-obs --profile webrtc-ffmpeg build

./run.sh benchmark                                # all test suites, all protocols
./run.sh benchmark --test 1                       # one test suite
./run.sh benchmark --protocols moq-obs,moq-ffmpeg # specific lanes
./run.sh benchmark --duration 30                  # override duration per phase
./run.sh benchmark --test 2 --seed 1234           # repeat a run's network exactly

# Results in benchmark/results/test<N>_<timestamp>/{report.md,report.json,run.log}
```

`./run.sh benchmark` runs the orchestrator (`python3 -m benchmark`) in the `benchmark` container. It starts each lane's
Docker stack, waits for the first real frame (no fixed warmup), collects the per-frame records from
`output/<protocol>/`, and writes a comparative report. A lane is a profile with its settings, for example `srt-obs-120`
(SRT at 120 ms latency) or `moq-ffmpeg-125` (MoQ with a 125 ms delivery timeout); `benchmark/protocols.py` lists them.

`./run.sh cpuset-suggest` prints a CPU pinning for the host, to put in `.env` (see `.env.example`); our measurement rounds
pin the publisher, the receiver and the housekeeping to separate CPUs.

Unit tests (no Docker needed; the kernel and Docker tests skip unless enabled by their environment variables):

```bash
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
.venv/bin/python -m unittest discover -s tests -t .
```

[docs/architecture.md](docs/architecture.md) describes every profile, the metrics' exact definitions and the network
emulation in detail.

## Running on GCP

[infra/gcp](infra/gcp/README.md) runs a round: a Terraform module that creates one on-demand VM per replica, a startup
script that builds the harness from a source tarball in your bucket, runs the round's suites and uploads the results and
a `provenance.json`, and `run-round.sh`, which drives the round (retries, zone fallback, cost summary). Set your own
project, bucket, deployer identity, `harness_commit` and media build: see "Before you start" there.

## Provenance

Our measurement rounds ran from a private repository of this harness; this tree is a snapshot of it. Which harness commit,
media build and congestion control each round used is in [docs/provenance.md](docs/provenance.md).

## Data

The measured data (per-frame records, reports and provenance of every round) will be published in a second stage;
location: TBD (Zenodo).

## License

Apache License 2.0 (see [LICENSE](LICENSE) and [NOTICE](NOTICE)). Copyright 2026 Qualabs.

## Profiles

Every profile publishes with one of two binaries: a patched **OBS** or a patched **FFmpeg**. Both stamp the same
latency SEI at encoder output, so t0 is measured identically everywhere and the profiles differ only in transport.

| Transport | OBS publisher | FFmpeg publisher | Subscriber |
|---|---|---|---|
| IETF MOQT | `moq-obs` | `moq-ffmpeg` | `moq-receiver` |
| SRT | `srt-obs` | `srt-ffmpeg` | `srt-server` |
| RTMP | `rtmp-obs` | `rtmp-ffmpeg` | `rtmp-server` |
| WebRTC/WHIP | `webrtc-obs` | `webrtc-ffmpeg` | `webrtc-receiver` |

`webrtc-obs` needs an OBS built with WHIP, and `srt-ffmpeg` an FFmpeg built with libsrt.

### Test case format

Test cases are YAML files under `benchmark/tests/`, each a sequence of phases with their own network conditions and
duration:

```yaml
name: "Burst Loss"
seed: 1234                # optional; --seed wins over it
phases:
  - label: Baseline
    duration: 30
  - label: "3% loss in bursts"
    duration: 30
    network:              # optional; omit for unconstrained
      rate: "5mbit"
      queue_limit: 40     # optional, needs rate; packets queued behind the cap (netem default 1000)
      delay: "30ms"
      loss: "3%"
      loss_burst: 5       # optional; lose `loss` in bursts of 5 packets on average
      # loss_burst_ms: 30 # instead: cut the link `loss` of the time, in outages of 30 ms on average
```

Every run has one seed, and netem's random draws (which packets are lost, how much each is delayed by jitter) come from
it, so every lane of a run sees the same network. `report.md` opens with the seed; pass it back with `--seed` to repeat
the run. Without `--seed` the suite's `seed:` is used, and without either it is drawn at random.

`loss_burst: N` keeps the phase's average loss but loses it in bursts of N packets (netem's Gilbert-Elliott model). It takes a loss above 0% and at most N/(N+1) (83.3% for bursts of 5); past that netem cannot model it, and the test fails when it is loaded.

`loss_burst_ms: B` cuts the link in outages that last a time instead, as WiFi interference or a cellular fade does: `loss` becomes the share of the phase spent in outage, in outages of B ms on average (exponentially distributed, drawn from the run's seed, so every lane gets the same ones). Every packet sent during an outage is lost, however the sender paces itself, which packet bursts cannot model: they stand still while a sender backs off. `report.json` lists each phase's outages. Test 2.2 uses it for WiFi (30 ms) and cellular (80 ms) outages; test 2.1 keeps random loss.

### Manual profile runs

```bash
./run.sh moq-obs        ./run.sh moq-ffmpeg
./run.sh srt-obs        ./run.sh srt-ffmpeg
./run.sh rtmp-obs       ./run.sh rtmp-ffmpeg
./run.sh webrtc-obs     ./run.sh webrtc-ffmpeg

# Stop everything
docker compose --profile moq-obs --profile moq-ffmpeg --profile srt-obs --profile srt-ffmpeg \
  --profile rtmp-obs --profile rtmp-ffmpeg --profile webrtc-obs --profile webrtc-ffmpeg down
```

## Design: Publisher-Subscriber Pattern

- **Publisher** (`publishers/obs/`, `publishers/ffmpeg/`) — encodes `media/reference.mp4` on a loop into H.264 and sends it through the network interceptor using the transport under test. The patched x264 in both binaries writes a `CLOCK_REALTIME` timestamp, a frame counter and the frame type into an H.264 SEI NAL before the first slice of every frame.
- **Subscriber** (`subscribers/<transport>/`) — receives on the other side of the interceptor, extracts the SEI, and computes latency against `CLOCK_REALTIME` at reception. Output is CSV: `t1_ns,t0_ns,latency_ns,frame_seq,frame_type`, plus `complete` for RTMP, SRT and WebRTC (see [Complete access units](#complete-access-units)).

Each subscriber is shared by the two publishers of its transport, so a comparison between OBS and FFmpeg holds everything but the publisher constant.

Audio: the OBS profiles stream Opus at 128 kbps, except `rtmp-obs`, which must use AAC because `rtmp_output` accepts nothing else. The FFmpeg profiles are video only.

## Architecture

All profiles share the same network topology:

```
[Publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [Subscriber]
 10.0.1.20                        10.0.1.10                              10.0.2.10
                                  10.0.2.20
```

The **network interceptor** sits between publisher and subscriber, allowing bandwidth/latency/loss control via `tc`/`netem`.

## Bandwidth Control

```bash
# Set network conditions (keywords, any order, at least one)
./network-interceptor/bandwidth.sh set [bandwidth <rate>] [delay <val>] [loss <val>] [jitter <val>] \
                                       [distribution <dist>] [loss_burst <packets>] [seed <n>] \
                                       [outages <file>]

# Examples
./network-interceptor/bandwidth.sh set bandwidth 5mbit                       # Limit to 5 Mbps
./network-interceptor/bandwidth.sh set bandwidth 2mbit delay 100ms           # 2 Mbps + 100ms latency
./network-interceptor/bandwidth.sh set bandwidth 500kbit delay 200ms loss 5% # 500 Kbps + 200ms delay + 5% loss
./network-interceptor/bandwidth.sh set delay 30ms loss 3% loss_burst 5 seed 42  # 3% loss in 5-packet bursts, seeded
./network-interceptor/bandwidth.sh set delay 30ms outages cuts.txt          # cut the link per line of cuts.txt

# Remove all limits (back to unlimited)
./network-interceptor/bandwidth.sh reset

# Show current tc rules
./network-interceptor/bandwidth.sh status

# Run a predefined degradation scenario (5 phases, ~2.5 min)
./network-interceptor/bandwidth.sh scenario
```

> **Note:** every profile routes through the interceptor, so `set` affects them all.

`seed <n>` fixes netem's random sequence: setting the same seed again restarts it. It needs a host kernel that supports netem's seed; `set` reads it back after the change and fails if the kernel dropped it, rather than let a run claim to be repeatable when it is not.

`outages <file>` cuts the link in both directions (netem `loss 100%` on each interface of the interceptor) for each `<start_us> <duration_us>` line of the file, counted from the instant the change takes effect; it takes no `loss` or `loss_burst`, since the outages are the loss. A toggler in the interceptor applies them until the schedule ends or the next `set` or `reset`, which restores the link first. The orchestrator writes the file for a `loss_burst_ms` phase. `delay` and `jitter` apply to both directions (the subscriber's feedback is delayed as the media is, so the RTT grows by twice the delay; each direction draws its own jitter); rate and loss shape only the publisher → subscriber direction.

Under a rate cap netem queues up to 1000 packets, about 5 s at 2 Mbps. `queue_limit <packets>` bounds the queue behind the cap, so the packets past it are dropped instead of queued: 20 packets hold about 100 ms at 2 Mbps. The bound counts only the packets waiting for the cap, not the ones waiting out the delay: it is a `pfifo 20:` child of the `netem 10:` leaf, whose `drops` and `backlog` are the bottleneck's. It needs a `bandwidth`; a test phase gives it as `queue_limit:` under `network:`, next to `rate:`.

By default the interfaces keep docker's offloads: TCP and UDP sends cross the veths, the bridge and the interceptor as aggregates of several packets (TSO/GSO), and netem, which sees them before software GSO splits them, drops or delays each aggregate as one packet. `NETWORK_OFFLOADS=off` in the environment of `./run.sh benchmark` turns TSO, GSO, GRO, LRO, `tx-udp-segmentation`, `rx-gro-list` and `rx-udp-gro-forwarding` off on every `eth*` of the interceptor, the lane's publisher and its subscriber, and on each one's veth peer on the host, once the lane's containers run and before its first phase, so netem acts on single packets. Each lane's `offloads.json` holds `ethtool -k` of every one of those interfaces before, after and at the end of the lane; the lane fails if a segmentation or receive-aggregation feature is not off. It runs `ethtool` in a short-lived container of the interceptor's image, joined to each namespace, on `HOUSEKEEPING_CPUSET`.

The `scenario` command runs through 5 phases of 30 seconds each:
1. Normal (5 Mbps)
2. Degraded (2 Mbps)
3. Severely limited (500 Kbps)
4. Near-zero (100 Kbps + 200ms delay + 5% loss)
5. Recovery (5 Mbps) → reset

## Output Files

Each benchmark run writes timestamped files to `output/<protocol>/` so multiple runs accumulate:

```
output/moq-obs/
  metrics_test1_20260421_143022.csv       # per-frame latency (t1_ns, t0_ns, latency_ns, frame_seq, frame_type[, complete])
  audio_metrics_test1_20260421_143022.csv # audio frame timing
  log_test1_20260421_143022.log           # full docker logs
  video_test1_20260421_143022.h264        # video dump (if dump: true in YAML)
  audio_test1_20260421_143022.ogg         # audio dump (if dump: true in YAML)
```

Manual runs (`./run.sh <protocol>`) use fixed filenames (`metrics.csv`, etc.). OBS also writes its own log to `output/<protocol>/publisher/obs-logs/`.

## Complete access units

The RTMP, SRT and WebRTC subscribers count a frame when its access unit carries the latency SEI, and the SEI comes first in the access unit, so a frame whose access unit lost slices on the way still gets its row. Their `metrics.csv` says so in a sixth column, `complete`: 1 when the access unit came with every slice, 0 when it did not. A partial access unit keeps its row, its latency and its place in `sample_count`; the report counts it per phase as `frames_incomplete` ("Frames received incomplete"), and no older metric changes.

- **The check** (`subscribers/shared/decoder/au_layout.c`): the publishers' x264 runs sliced threads (tune `zerolatency`), so every picture is cut into the same slices, at the same `first_mb_in_slice`. An access unit is complete when its slices start at macroblock 0, increase, and match the stream's most frequent layout. It is the same check an offline pass over a `video.h264` dump makes, run as each access unit arrives.
- **WebRTC:** `rtph264depay` hands over whole access units (its first caps are `avc`, `alignment=au`, `gstrtph264depay.c:61` in GStreamer 1.24.2, Ubuntu 24.04's). It drops a NAL whose fragmentation unit lost a packet (`:1161-1165` and `:1376-1386`) and pushes the rest of the access unit, so a loss shows as a missing slice.
- **One buffer, more than one access unit:** when `rtph264depay` misses the last packet of an access unit (the one with the RTP marker bit), it pushes that access unit and the next one in a single buffer. The probe splits every buffer at each access unit delimiter and at each latency SEI (`au_split` in `au_layout.c`), and writes one row per access unit, with its own SEI and its own `complete`, all with the buffer's arrival time. Without the split, the first access unit got the row and the slices of the second, and the second got no row at all, as if it had been lost. An access unit with its SEI and no slice is incomplete.
- **SRT:** a lost SRT packet makes `srtsrc` mark the next buffer DISCONT, and `tsdemux` then pushes the PES it was gathering, cut short, with no flag (`mpegtsbase.c:1514-1517`, `tsdemux.c:3786-3805`). The last slice of such an access unit can be partial, which its layout does not show, so the SRT subscriber also marks incomplete every access unit pushed while a DISCONT buffer is being demuxed (`subscribers/srt/srt-gstreamer/subscriber.c`). A loss right after an access unit that was whole marks it too: the SRT count errs high.
- **RTMP:** TCP delivers whole access units, so it reads 1, except perhaps the last tag before a connection drops.
- **MoQ** writes no `complete` column: libmoq hands the receiver whole objects only. The receiver leaves `streaming_objects` false, so it gets `MOQ_EVENT_OBJECT_RECEIVED` with the whole payload, and a reset in the middle of an object discards it (`core/src/session/session_receive.c:1715-1780` and `:3180-3215` in moq5 `c55be9b`). Its `frames_incomplete` is empty.

## Video/Audio Dumps

Add `dump: true` to a test YAML to capture the received stream for visual validation:

```yaml
name: "Stable Network"
dump: true
protocols: [moq-obs, srt-obs-0]
phases:
  - label: Baseline
    duration: 60
```

`MEDIA_DUMP=all` in the benchmark service's environment (`docker-compose.yml`) saves them for every test case, whatever its YAML says.

Play the captures:
```bash
ffplay -f h264 output/moq-obs/video_test1_*.h264   # raw Annex-B H.264
ffplay output/moq-obs/audio_test1_*.ogg            # OGG Opus (OBS profiles only)
```

## Watching the Stream

Metrics always come from the subscriber, which is shared by both publishers of a transport:

| Transport | Metrics | Tail |
|---|---|---|
| MOQT | `output/moq-{obs,ffmpeg}/metrics.csv` | `docker logs -f moq-receiver` |
| SRT | `output/srt-{obs,ffmpeg}-*/metrics.csv` | `docker logs -f srt-server` |
| RTMP | `output/rtmp-{obs,ffmpeg}/metrics.csv` | `docker logs -f rtmp-server` |
| WHIP | `output/webrtc-{obs,ffmpeg}/metrics.csv` | `docker logs -f webrtc-receiver` |

A failure to connect shows up in the publisher log: `docker logs -f <profile>-publisher`.
