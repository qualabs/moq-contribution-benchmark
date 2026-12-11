# Architecture

How the harness is built: its layout, how each profile publishes and receives, how the orchestrator turns per-frame
records into metrics, and how the network interceptor emulates each condition. The [README](../README.md) covers
what the benchmark is for and how to run it.

## Project Overview

moq-benchmark compares streaming transports (IETF MOQT, SRT, RTMP, WebRTC/WHIP) under varying network conditions. It uses Docker containers with isolated network topologies and a network interceptor to simulate bandwidth limits, latency, and packet loss.

Every profile publishes with one of two binaries built by `moq-media-builds`: a patched **OBS** or a patched **FFmpeg**. Both stamp the same moq-x264 latency SEI at encoder output, so t0 is measured identically and the profiles differ only in transport. That gives eight profiles — four transports times two publishers.

## Project Structure

```
./
├── run.sh                       # Manual protocol launcher (single protocol, no data collection)
├── docker-compose.yml           # Docker services and network topology
├── benchmark/                   # Automated benchmark orchestrator (Python)
│   ├── __main__.py              # Entry point: python3 -m benchmark
│   ├── orchestrator.py          # Test execution, readiness detection, file-based metrics
│   ├── collector.py             # CSV window filter
│   ├── protocols.py             # Protocol registry (name, profile, container, columns, output_dir)
│   ├── test_loader.py           # Dataclasses (TestCase, Phase, NetworkCondition) + YAML loader; supports multi-test suites
│   ├── tests/                   # YAML test definitions (one file per test suite)
│   ├── network.py               # bandwidth.sh wrapper; returns the instant each change took effect
│   ├── seeding.py               # The execution's seed (--seed, suite, random) and each phase's seed
│   ├── outages.py               # Outages in time (loss_burst_ms): a phase's schedule, drawn from its seed
│   ├── phase_window.py          # PhaseWindow: requested/applied instant and data window of a phase
│   ├── stats.py                 # Percentile computation
│   ├── report.py                # Markdown + JSON report generation
│   └── Dockerfile               # Containerized runner
├── network-interceptor/         # Network emulation (tc/netem)
│   ├── bandwidth.sh             # Bandwidth/latency/loss control
│   ├── outage-toggler.pl        # Cuts the link for each outage of a schedule (loss_burst_ms)
│   ├── entrypoint.sh            # iptables forwarding setup
│   └── Dockerfile
├── publishers/                  # One directory per publisher binary, not per transport
│   ├── encoding.env             # What both publishers encode, video and audio; shared by
│   │                            # all eight profiles
│   ├── obs/                     # OBS (moq-media-builds build, headless under Xvfb); one image,
│   │                            # OBS_PROTOCOL picks MOQT (obs-moq), SRT (ffmpeg_mpegts_muxer),
│   │                            # WHIP (obs-webrtc) or RTMP (rtmp_output); packages in dist/
│   └── ffmpeg/                  # FFmpeg (moq-media-builds build); one image, FFMPEG_PROTOCOL
│                                # picks the muxer: moq, mpegts over srt, flv over rtmp, or whip;
│                                # tarball in dist/
├── subscribers/                 # One per transport, shared by both publishers
│   ├── shared/
│   │   ├── decoder/             # SEI latency decoder (C), used by the GStreamer subscribers
│   │   └── metrics/             # CSV metrics writer
│   ├── moq/                     # IETF MOQT receiver (C, libmoq picoquic server)
│   ├── srt/srt-gstreamer/       # SRT subscriber (srtsrc + tsdemux + shared decoder)
│   ├── rtmp/                    # RTMP subscriber (libav receiver in listen mode)
│   └── webrtc/webrtc-gstreamer/ # WHIP subscriber (webrtcbin; WEBRTC_SIGNALING selects the endpoint)
├── media/                       # reference.mp4, the clip both publishers loop;
│                                # checked in, mounted read-only at /media
├── tests/                       # Unit tests (stdlib unittest): python3 -m unittest discover -s tests -t .
├── infra/gcp/                   # Terraform and scripts that run rounds of replicas on GCE
├── output/                      # Per-profile metrics output (created at runtime)
└── docs/                        # This document and the provenance of the measurement rounds
```

## Architecture

All protocol profiles share the same network topology:

```
[Publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [Subscriber]
 10.0.1.20                        10.0.1.10 / 10.0.2.20                 10.0.2.10
```

Two isolated Docker networks:
- `publisher-net` (10.0.1.0/24) — between publisher and interceptor
- `server-net` (10.0.2.0/24) — between interceptor and subscriber

The network interceptor acts as a router using iptables forwarding with `tc`/`netem` for traffic shaping.

A qdisc shapes only what leaves its interface, so the netem on the interceptor's server-side interface holds
the publisher → subscriber path, and the subscriber's feedback (QUIC and TCP ACKs, SRT ACK/NAK, RTCP) leaves
through the publisher-side one. A phase's `delay` and `jitter` apply to both: `bandwidth.sh set` also puts a
netem with that delay and jitter and nothing else on the publisher-side interface. `delay: 30ms` is therefore
one way and adds 60 ms to the RTT, as on a real path (runs before this added 30 ms), and each direction draws
its own jitter, from a seed of its own (below). `rate`, `loss` and `loss_burst` shape the publisher →
subscriber path alone, which is the uplink a publisher contends with; the publisher-side netem exists only
while a phase has a delay, a jitter or outages. `disconnect` blocks forwarding in both directions, and an
outage (`loss_burst_ms`) cuts both.

Every network change is logged to the interceptor's container stdout, so it lands in the per-protocol
`run.log` (next to `metrics.csv`) interleaved with the publisher and subscriber logs:

```
network-interceptor  | 2026-10-21T15:08:00.253937671Z [netem] applied at 2026-10-21T15:08:00.193571000Z (ns=1792595280193571000) phase="Degraded 2 Mbps" rate=2mbit delay=50ms jitter=10ms loss=0% distribution=normal applied_ns=1792595280151320000
```

The leading timestamp is docker's (when the line was captured); `at ...` / `ns=` is the host clock after
the change's `docker exec` returned. `applied_ns=` is the instant the change took effect, read inside the
interceptor in the same `docker exec` that ran tc/iptables; use it to line events up against `metrics.csv`.
Grep with `[netem]`. The orchestrator tags each line with the test phase via `NET_LOG_LABEL`; events are
`applied`, `cleared`, `disconnected` and `reconnected`.

`bandwidth.sh set`, `reset`, `disconnect` and `reconnect` also print `APPLIED_NS=<ns>` on stdout, that same
instant. `benchmark/network.py` parses it and the orchestrator anchors each phase on it (`applied_epoch_ms`
in `report.json`, next to `requested_epoch_ms`, the host clock before the change was requested, and
`apply_latency_ms`, the difference). It is comparable with the receivers' `t1_ns` because the interceptor
and the subscribers share one host's kernel clock. Those three top-level fields are the first lane's; every
lane's, with its `start_epoch_ms` and `end_epoch_ms`, is in the phase's `timing_by_lane`, keyed like `results`.

The instant a phase is anchored on is the one of the change that defines it: the `disconnect`, the `set`,
or, for an unimpaired phase, the change that lifted the previous condition. After a disconnect that is the
`reconnect` that removed its rules, when traffic came back: `reconnect` also prints `RULES_REMOVED=1` (or
`0` when there was no rule to remove). Otherwise it is the `reset` that clears the shaping.

An `ip_change` phase is anchored on the IP switch instead: `benchmark/ip_change.py` reads `date +%s%N`
inside the publisher, in the same `docker exec` that moved the address, once the new address and routes
are in place. Every phase, the first included, owns the frames whose `t0` falls in `[applied, end)`, where
`end` is the next phase's applied instant (the frames sent while the next change was on its way ran under
this phase's condition) and, for the last phase, the end of its duration. The phases thus tile the run;
frames sent before the first change or after the last phase belong to no phase. Each lane's
`frame_accounting` in `report.json` checks it: the frames received in the run against the phases'
`sample_count` plus those outside every phase, the same for the frames lost by gap analysis, and `balanced`
(a lane whose phases do not add up is listed under `Frame Accounting Mismatch` in `report.md`). Gap analysis reads the
whole run, so a run of missing frames that crosses a phase boundary is split at it: each missing frame counts
in the phase that holds the `t0` it would have had (interpolated between the received frames around it). A
video drop is placed by arrival instead: it counts in the phase that holds the instant it became a drop, 500 ms
(the drop threshold) after the `t1` of the last frame received before the gap. The last frame through a cut
arrives a few tens of ms before or after the cut took effect, by chance, so a drop read at that frame's own
arrival would fall in the phase before the outage as often as not.

Suites 9, 10 and 11 are suites 3 (jitter), 5 (recovery) and 6 (IP switch) with a 30 ms delay each way in every phase but a disconnect (RTT about 60 ms, as in suites 2 and 8). In suite 9 the jitter spreads around 30 ms instead of around 0, a different condition from suite 3's. A disconnect clears the shaping and the next phase sets the delay again after the reconnect, and the IP change does not touch the interceptor's qdiscs: `tests/test_delay_across_disconnect_docker.py` checks both on real containers (`MHV_DOCKER_NET_TESTS=1`).

A phase's latency metrics (avg, min, max, P50, P95 and time to first frame) leave out its stale frames, and
`stale_frames_excluded` says how many (`Stale frames left out of latency` in `report.md`, shown after the
latency rows of any test that lists a latency metric). A frame is stale when the next phase's change stops the
traffic (`loss: 100%`, `disconnect` or `ip_change`), the frame was sent in the phase and arrived after that change
took effect, and its latency exceeds the phase's own ordinary latency, Tukey's far-out fence Q3 + 3 IQR over the
phase's frames, by more than the 500 ms drop threshold. The case is SRT's demuxer releasing the last frame before
a cut 5–8 s later, when the session ends or the next caller connects. Frames merely in flight at a boundary and a
few ms of jitter on a sub-millisecond lane stay, and so does every frame before a change that only impairs the
path: how late the transport delivers across it is part of what the test measures (in a pilot run, S2, `moq-obs`
delivered frames of 3% loss 14–17 s into 5% loss). Stale frames were received: they count in `sample_count` and
in `frame_accounting`, and in drops and out-of-order frames like any other.

Gap analysis, out-of-order frames and video drops are counted per publisher session. The CSVs carry no
session id; a publisher that reconnects restarts `frame_seq` at 0 with its own `t0` origin, and at a constant
frame rate `t0 − frame_seq × interval` is fixed within a session. In `t0` order a frame continues the session
whose last frame, or whose `t0` origin, predicts its `t0` within 500 ms (`stats.split_sessions`) and whose
`frame_seq` it exceeds, and otherwise opens a new one. FFmpeg bursts at every loop of the clip, up to 18 frames
585 ms ahead of the rate, and then pauses until the rate catches up: the last frame predicts the burst, and the
origin, the median of `t0 − frame_seq × interval` over the session's last 90 frames, the frame after the
pause, which the last frame would place up to 540 ms off. Two sessions that
overlap in `t0`, or a new one first received at a seq above the old one's last, stay apart. Seqs of different
sessions are never compared.
Between two sessions, the frames lost are the ones the publisher would have produced from the earlier
session's last received frame to the later session's first: the `t0` gap divided by the earlier session's
frame interval, each placed at its `t0` as if that session went on. That includes what the publisher sent and
never arrived and what it did not encode while it reconnected (the receiver cannot tell them apart). Both
are video the viewer did not get, so `frames_lost` counts them, and two fields
break them out: `frames_missing_between_sessions`, how many of the phase's `frames_lost` fall between two
sessions, and `session_gap_ms`, how much of those gaps' `t0` span falls in the phase (it includes OBS's ~2 s
wait before reconnecting). Both are `null` when the loss comes from `sent_frames.csv`. After the last
session's last received frame, the frames lost are the ones the publisher would have produced from that frame
to the end of the run's last phase, at that session's frame interval, placed by `t0` the same way: a lane
whose stream stops for good mid-run (FFmpeg's MoQ publisher dies in an outage and does not reconnect)
leaves the viewer without video until the run ends, and, as between sessions, the receiver cannot
tell what was sent and never arrived from what was never encoded after the publisher exited, so both count.
The end of the last phase bounds it: nothing is counted after it, and a lane that streams to the
end receives frames sent after it, so it loses nothing there. The switch is also a video drop: from the
earlier session's last frame to the later one's first, by arrival, placed like any other drop (none when the later session
starts arriving before the earlier one's last frame).
`sessions_started` gives the reconnections whose first frame falls in the phase. A phase with no samples has `no_data: true` and `null`
latency, loss and drop metrics (`no data` in `report.md`), unless frames whose `t0` falls in it are known to
be lost (one session delivered on both sides of it, two sessions surround it, or the stream stopped for good
before it): then `frames_lost` is reported, and so are the drops, except when the only loss is the one
after the stream stopped for good, since no frame after the stop ends a drop. A drop that
became one in such a phase is reported too: the video stopped during it.

The Recovery Summary of a disconnect (`loss: 100%` or `disconnect`) followed by an unimpaired phase takes as
recovery the first frame received in the recovery phase that was either sent after the restore took effect
(`t0` at or after the recovery phase's applied instant) or belongs to a publisher session that started at or
after the outage took effect (`stats.split_sessions`), which is a reconnection. A frame of the session that was
live at the cut and was sent before the restore does not count, however late it arrives: sent before the cut,
it is the SRT receiver's `tsdemux` releasing its last held frame on end of stream, ~5.1 s after the cut; sent
during the cut, it is a queue flushed on the way out, like FFmpeg's MoQ publisher delivering the 78-80 frames
of the cut's first 2.6 s as it exits, 9.7 s after the restore (pinning-verify). Such frames stay in the
disconnect phase's latency, which is what happened to what was sent during the cut. With no recovery frame
the lane is `DNR` with the lower bound below. A session that recovers in place, without reconnecting,
recovers with its first frame sent after the restore.

The time without video of an outage runs from the `t1` of the last frame the viewer saw before it (sent
before the event's applied instant and received within twice the lane's latency after it: the median latency
of the frames sent in the 5 s before the event and received before it) to the `t1` of the
first frame that shows the stream came back, received within the window: for a disconnect, the Recovery
Summary's recovery frame above; for an `ip_change`, the first frame sent at or after the switch (`t0`),
possibly from a new publisher session. Counting the frames in flight at the event keeps the lane's own latency out of the value, so a
continuous stream reads one frame interval whatever its latency; the bound keeps out a frame released much
later, like the SRT receiver's on end of stream, which neither ends nor shortens the outage. The event is the
disconnect phase's outage, with the recovery phase as the window, or the switch of an
`ip_change` phase, with that phase as the window. A lane that does not come back within the window gets only a
lower bound, from the same last frame to the window's end, and never a measured time. The fields, in each
Recovery Summary entry (`recovery` in `report.json`) and in each `ip_changes` entry:

- `time_without_video_ms`: the measured time, `null` when the lane did not come back (or had no frame before).
- `time_without_video_lower_bound_ms`: set only when the lane did not come back; `report.md` shows it as
  `>= <value> ms (no recovery in window)`.
- `recovered`: whether a frame came back within the window (`DNR` in `report.md` when not).

`disconnection_time_ms`, the Recovery Summary's original name, keeps its meaning: for a disconnect it is the same
value as `time_without_video_ms`, and `null` for a lane that did not recover. `ip_changes` in `report.json` is
keyed like `recovery`, by lane name, and holds one entry per `ip_change` phase with its `phase` label; `report.md`
shows them in the IP Change Summary.

`reset` and `reconnect` are idempotent: with no root qdisc or no disconnect rule to remove they succeed and
still print `APPLIED_NS`. Any other tc/iptables failure, or a missing interceptor container, makes them exit
non-zero without it, and the orchestrator fails the lane. The teardown reset is the exception: it runs after
the lane's phases, so when it fails the lane still reads its CSVs (they are on the host bind mount and do
not need the containers) and records the error as `teardown_error` in its result, `teardown_errors` in
`report.json` and a `Teardown Errors` section in `report.md`. It runs before `docker compose --profile X
down`, which removes the interceptor along with the rest of the project.
Between the two, the teardown runs `docker compose --profile X stop --timeout 10` while `compose logs -f` is
still collecting, so the lane's `run.log` gets what each container printed on its way out, and writes there,
for each container, a `[teardown]` line with its stop signal, exit code (with the signal that killed it, if
any), `FinishedAt`, OOM kill and error from `docker inspect`; then the log collection ends and `down` removes
the containers. A container whose `FinishedAt` is before the stop was requested reads `exited on its own
before the teardown stopped the containers` instead of a stop signal (FFmpeg exits 251 during an outage), and
one that is still running, such as the benchmark runner's own `compose run` container, reads `still running,
not stopped by this teardown (no exit code)`. A failed `compose ps` or an unreadable `docker inspect` line is
written as such and does not fail the lane.

A phase change goes from the previous condition straight to the new one. `set` replaces the shaping in place
(`tc qdisc replace`; an existing htb root is kept and only its class and netem leaf change, because the kernel
cannot replace an htb with an htb), and `network.apply()` runs no reset before a `set`; a disconnect clears
the shaping only after forwarding is blocked. Two short lapses remain: from no htb root to a rate, the new htb
forwards unshaped until its class is added by the next tc call of the same exec; and an impaired phase right
after a disconnect forwards unshaped between the reconnect and the `set`. `tests/test_bandwidth_sh_kernel.py`
runs the `set` transitions against the real tc in a user network namespace.

Under a rate cap, netem holds up to 1000 packets by default, about 5 s of a 2 Mbps link, deeper than a real
bottleneck's buffer. `queue_limit <packets>` (a phase's `queue_limit:` next to its `rate:` in the YAML)
bounds the queue behind the cap, so the packets past it are dropped instead of queued; 20 packets hold
about 100 ms at 2 Mbps. `set` takes it only with a rate, where it always installs the netem leaf, and logs it
as `queue_limit=` in the `[netem] applied` line. The bound is a pfifo child of the netem leaf (`pfifo 20:`
under `netem 10:`), not netem's own `limit`: netem's queue also holds the packets waiting out the delay (11
at the source's rate and 30 ms), and with them a 40-packet `limit` cut IDR bursts even at 100mbit.
netem hands each packet to the pfifo when its delay is over and the htb class pulls from the
pfifo at the cap's rate, so `pfifo 20:` holds only what waits for the cap and its `drops` and `backlog` in
`tc -s qdisc` are the bottleneck's; `netem 10:` keeps its default 1000-packet limit for the delay line.
`tests/test_bandwidth_sh_queue_kernel.py` checks both with traffic on a real veth pair.

### Seed and burst loss

Every execution has one seed, and the network's randomness comes from it, so every lane of a run sees the
same network and a run can be repeated. It is `--seed N`, else the suite's `seed:`, else drawn at random;
`report.md` opens with it (`**Seed:** N (drawn at random; repeat this run with --seed N)`), `report.json`
carries it as `seed` and `seed_source` (`--seed`, `suite`, `random`), and `run.log` starts with it. Each phase
draws from a seed derived from it, the test id and the phase's position (`seeding.phase_seed`), recorded as the
phase's `seed` in `report.json` and as `[seed] phase seed=...` in `run.log`.

The seed fixes every random draw netem makes for the phase: which packets are lost and how much each is
delayed by `jitter`, so test 2.1's loss and test 3's jitter are the same sequence for every lane. netem draws
per packet, so every lane gets the same sequence of draws, but on its own packets: two protocols do not lose
or delay the same data. The reverse path's jitter draws from the phase's seed with bit 31 flipped (phase seeds
are below 2^31, so it never repeats a forward sequence): the same seed in both directions would give the k-th
packet each way the same delay, which correlates request and reply. With no base delay, as in test 3, netem
draws each delay in `[-J, J]` and sends a negative one at once, so `jitter: J` delays half the packets not at
all and the rest by up to J (measured: `jitter: 20ms` one way gives an RTT of 4.5 ms on average and 20 ms at
most); `tc qdisc show` then prints neither the delay nor the jitter, though netem applies it.

`loss_burst: N` turns the phase's `loss` into netem's Gilbert-Elliott model (`loss gemodel p r`) with the same
average loss in bursts of N packets on average: `r = 1/N`, `p = loss * r / (1 - loss)`, every packet of the bad
state lost and none of the good one. `p` exceeds 100%, which tc
refuses (`Illegal "loss gemodel p"`), once `loss > N/(N+1)` (50% for bursts of 1, 83.3% for bursts of 5), so
both the test loader and `bandwidth.sh set` take a loss above 0% and at most that: a test asking for more fails
when it is loaded, not mid-run.

`loss_burst_ms: B` models outages in time instead, the way WiFi interference or a cellular fade cuts a link: the
phase's `loss` becomes the share of the phase the link is cut, in outages that last B ms on average. netem's
packet bursts move between states once per packet, so a burst stands still while the sender backs off: a QUIC
sender's probes, spaced further apart after each one lost, kept 5-packet bursts going for seconds (tcpdump on
the interceptor, test 2 with `moq-ffmpeg`). Here the outages are exponential with mean B and the gaps between
them exponential with mean `B (1 - loss) / loss`; `benchmark/outages.py` draws them from the phase's seed, so
every lane of a run gets the same outages, and `report.json` records them in the phase: `outages_ms`
(`[start, duration]` pairs from the phase's applied instant) and `time_in_outage_pct`, which in a 30 s phase can
be a few points off `loss`. The loader takes a loss above 0% and below 100%, and neither `loss_burst` nor
`disconnect` with it. Test 2.2 cuts the link 3% and 10% of the time in WiFi outages (30 ms) and then in cellular
ones (80 ms); test 2.1 keeps random, independent loss.

`bandwidth.sh set ... outages <file>` applies them; the file has one `<start_us> <duration_us>` line per
outage. An outage cuts both directions at once, as a radio cut does: `set` puts the publisher-side netem in
place, with the phase's delay or none, and starts `outage-toggler` in the interceptor, anchored on the change's
`APPLIED_NS`. At each outage's start the toggler writes one `qdisc change ... loss 100%` line per
direction to a single `tc -batch -`, and `loss 0%` ones at its end, so both directions switch microseconds
apart; it sleeps to each edge on the absolute clock. Each line repeats its netem's delay, jitter, distribution
and queue limit, which a change resets when it does not name them, and names no seed, which a change carries
on. The next `set` or `reset` stops it, restoring both directions, before touching the qdiscs; a toggler that
does not start or stop fails the change with no `APPLIED_NS` (one that already ran its whole schedule is fine).
A late edge never fails anything; every edge is logged to `run.log`, so the analysis can check each one against
the metrics:

```
[outage] cut 3/177 target_ns=<ns> sent_ns=<ns> applied_by_ns=<ns> late_ms=0.214
```

`target_ns` is the schedule's instant (the phase's `APPLIED_NS` plus the outage's start), `sent_ns` when the two
lines went to tc, and `applied_by_ns` when tc answered a `qdisc show` of the reverse netem, sent after them,
reporting the edge's loss: tc runs a batch in order, so both directions had changed by then, and the edge took
effect within `[sent_ns, applied_by_ns]` (about 20 µs on the interceptor). `applied_by_ns=none` when tc did not
confirm it within 1 s; `stopped` marks a restore the next change brought forward. The toggler ends with
`[netem] outages ended: N of M run, latest edge X ms late` (`stopped` when the next change cut it short).

`bandwidth.sh set` passes the phase's seed to netem on every change (`seed N`): naming the same seed again
restarts netem's sequence, while a `replace` that names none carries the previous one on (verified on
iproute2 6.19, kernel 7.0). netem's `seed` needs iproute2 6.x, which is why the interceptor runs Ubuntu 26.04,
and a host kernel that supports it, which the container does not control: a kernel without it drops the seed
without an error. So `set` reads the netem back in the same `docker exec`, after the change, and exits non-zero
with no `APPLIED_NS` (`netem did not keep seed N`) when the seed is not there; the orchestrator fails the lane.
A `set` with only a rate installs no netem and has no seed to check.

## Key Commands

```bash
# Automated benchmark orchestrator (recommended for data collection)
./run.sh benchmark                               # All test suites in order, all protocols
./run.sh benchmark --test 1                      # Run only test suite 1 (stable network)
./run.sh benchmark --protocols moq-obs,srt-obs-0 # Specific protocols
./run.sh benchmark --duration 30                 # Override duration per phase (seconds)
./run.sh benchmark --test 2 --seed 1234          # Repeat a run's network exactly (the seed is in report.md)
# Results: benchmark/results/test<N>_<timestamp>/{report.md,report.json,run.log}

# Manual profile runs (for development and debugging)
./run.sh moq-obs        ./run.sh moq-ffmpeg
./run.sh srt-obs        ./run.sh srt-ffmpeg
./run.sh rtmp-obs       ./run.sh rtmp-ffmpeg
./run.sh webrtc-obs     ./run.sh webrtc-ffmpeg

# Unit tests (stdlib unittest; needs pyyaml, like the orchestrator; no docker)
python3 -m unittest discover -s tests -t .

# Stop services
docker compose --profile moq-obs --profile moq-ffmpeg --profile srt-obs --profile srt-ffmpeg \
  --profile rtmp-obs --profile rtmp-ffmpeg --profile webrtc-obs --profile webrtc-ffmpeg down

# Network control (while services are running)
./network-interceptor/bandwidth.sh set <rate> [delay] [loss]
./network-interceptor/bandwidth.sh set delay 30ms loss 3% loss_burst 5 seed 42   # 3% in 5-packet bursts
./network-interceptor/bandwidth.sh set delay 30ms outages cuts.txt   # cut the link per '<start_us> <duration_us>' line
./network-interceptor/bandwidth.sh reset
./network-interceptor/bandwidth.sh status
./network-interceptor/bandwidth.sh scenario   # 5-phase degradation test (~2.5 min)
```

## Output Files

When running via the orchestrator, all output files are written to `output/<protocol>/` with a timestamped suffix so multiple runs accumulate without overwriting:

```
output/moq-obs/
  metrics_test1_20260421_143022.csv       # latency data
  audio_metrics_test1_20260421_143022.csv # audio frame timing
  log_test1_20260421_143022.log           # docker compose logs
  ready_test1_20260421_143022             # touched when first frame arrives
  video_test1_20260421_143022.h264        # video dump (if dump: true)
  audio_test1_20260421_143022.ogg         # audio dump (if dump: true)
```

When running manually (`./run.sh <protocol>`), files use the default names (`metrics.csv`, `ready`, etc.).

## Video/Audio Dumps

Add `dump: true` to a test YAML to save a video and audio capture alongside the metrics:

```yaml
name: "My Test"
dump: true          # saves video_testX_TIMESTAMP.h264 and audio_testX_TIMESTAMP.ogg
protocols: [moq-obs, srt-obs-0]
phases:
  - label: Baseline
    duration: 60
```

**Playing the dumps:**
```bash
ffplay -f h264 output/moq-obs/video_test1_*.h264   # raw Annex-B H.264
ffplay output/moq-obs/audio_test1_*.ogg            # OGG Opus (OBS profiles only)
```

The FFmpeg publishers are video only, so they produce no audio dump.

## Watching Streams

When using the orchestrator, metrics are written to `output/<protocol>/metrics.csv`. When running manually, every subscriber emits the same CSV: `t1_ns,t0_ns,latency_ns,frame_seq,frame_type`, and the RTMP, SRT and WebRTC ones add `complete` (1 when the access unit came with all its slices; README, "Complete access units"). MoQ has no `complete` column: libmoq hands over whole objects only.

Metrics always come from the subscriber, which is shared by the two publishers of a transport:

| Transport | Subscriber to tail | Publishers |
|---|---|---|
| MOQT | `docker logs -f moq-receiver` | `moq-obs-publisher`, `moq-ffmpeg-publisher` |
| SRT | `docker logs -f srt-server` | `srt-obs-publisher`, `srt-ffmpeg-publisher` |
| RTMP | `docker logs -f rtmp-server` | `rtmp-obs-publisher`, `rtmp-ffmpeg-publisher` |
| WHIP | `docker logs -f webrtc-receiver` | `webrtc-obs-publisher`, `webrtc-ffmpeg-publisher` |

The publisher log is where a failure to connect shows up; OBS also writes its own log to `output/<profile>/publisher/obs-logs/`.

## CPU Pinning

`PUBLISHER_CPUSET`, `SUBSCRIBER_CPUSET` and `HOUSEKEEPING_CPUSET` (interceptor
and orchestrator) fix which cores each container may use. Core ids, not counts;
empty is the default and means no restriction, so a tree with no `.env` behaves
as it always did. `./run.sh cpuset-suggest` prints an allocation for the host it
runs on, and `.env.example` documents the rest.

Two things worth knowing before touching it:

- `VIDEO_X264_THREADS` in `publishers/encoding.env` has to move with
  `PUBLISHER_CPUSET`: x264 takes its thread count from the affinity mask, so
  resizing the box resizes the encoder and runs stop being comparable. The
  preflight warns when one is set and the other is not.
- No cpuset reaches the shaping -- the interceptor's own processes sleep (the
  outage toggler of a `loss_burst_ms` phase wakes only to write each edge) and
  netem is dequeued in softirq -- so cores have to stay outside every set.

Each container logs the affinity it actually got as `[cpuset]`, greppable like
`[netem]`: compose drops a cpuset that never reached it without saying so.
`report.json` records the allocation in `cpu_pinning`: the three cpusets and
`VIDEO_X264_THREADS` as `publishers/encoding.env` sets it (`""` when empty,
`null` when the file cannot be read), which is the value the publishers use.

## Technologies

- **Docker & Docker Compose** — container orchestration with multi-stage builds
- **Python orchestrator** (`benchmark/`) — automates profile runs, readiness detection, data collection, and report generation
- **Reference clip** — `media/reference.mp4`, checked into the repo: 10 s of lavfi `testsrc2` at 1920x1080 and 30 fps, no audio, mounted read-only at `/media`. Both publishers loop the same file, so they encode the same pixels: OBS through the `looping` setting of its `ffmpeg_source`, FFmpeg through `-stream_loop -1`. Its geometry has to stay equal to `VIDEO_SIZE` and `VIDEO_RATE`; `media/README.md` has the command that built it. `testsrc2` and not the `testsrc` used before: under the publishers' settings `testsrc` encodes to about 1900 kbps, so half of the configured 4000 kbps never reached the wire.
- **`encoding.env`** — `publishers/encoding.env` states what both publishers encode: source, resolution, frame rate, bitrate, keyframe interval, x264 preset and tune, H.264 profile, and the audio settings. One file for the eight profiles, so the two publishers cannot drift apart and a transport never sets its own. It is bind-mounted into every publisher container, so an edit needs no rebuild, and a missing variable stops the container instead of falling back to a hidden default.
- **moq-x264 latency SEI** — the patched x264 in both publishers writes a 42-byte user-data-unregistered SEI (`benchmark-sei-ts`) before the first slice of every frame, carrying t0, a frame counter and the frame type as ASCII hex. `X264_LATENCY_SEI=0` turns it off. This is the single source of t0 for every profile.
- **Shared decoder** (`subscribers/shared/decoder/`) — C library for SEI extraction, latency computation and CSV output; used by the SRT, RTMP and WHIP subscribers. It accepts both 3- and 4-byte Annex-B start codes, which keyframes need.
- **OBS** (`publishers/obs/`) — one image for the four transports; `OBS_PROTOCOL` picks the service template and with it the output OBS selects
- **FFmpeg** (`publishers/ffmpeg/`) — one tarball for the four transports, read from `publishers/ffmpeg/dist/`
- **Audio** — the audio section of `publishers/encoding.env` (`AUDIO_CODEC`, `AUDIO_BITRATE_KBPS`, `AUDIO_SAMPLE_RATE`, `AUDIO_CHANNELS`): Opus at 128 kbps, 48 kHz mono. In practice it applies to OBS alone: the FFmpeg profiles are video only (`-an`) and ignore it. `rtmp-obs` is the one transport that overrides the codec, to AAC, because `rtmp_output` accepts nothing else.
- **GStreamer** — SRT and WHIP subscribers
- **tc/netem** — Linux kernel network emulation
- **QUIC** — MOQT transport layer (libmoq over picoquic, relay-less)

## Adding a New Protocol

1. Create `publishers/<protocol>/` with Dockerfile and entrypoint.sh
2. Create `subscribers/<protocol>/` with Dockerfile and entrypoint.sh
3. Add services to `docker-compose.yml` under a new profile; add volume mount `./output/<protocol>:/output` and env vars `METRICS_CSV_PATH=/output/metrics.csv`, `READY_SIGNAL_PATH=/output/ready` to the subscriber service
4. The publisher must connect through the network interceptor (use server-net IP 10.0.2.10)
5. The subscriber must write CSV (`t1_ns,t0_ns,latency_ns,frame_seq`) to `METRICS_CSV_PATH` and create the file at `READY_SIGNAL_PATH` when the first frame is received
6. Register the protocol in `benchmark/protocols.py` with the correct `output_dir`

## MoQ FFmpeg Profile (IETF MOQT)

`moq-ffmpeg` measures the IETF MOQT stack. There is no relay: the publisher dials the receiver directly through the interceptor.

```
[moq-ffmpeg-publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [moq-receiver]
 10.0.1.20                                    10.0.1.10 / 10.0.2.20                  10.0.2.30:4443 (moqt://)
```

- **Publisher:** the FFmpeg tarball built by `moq-media-builds`, copied into `publishers/ffmpeg/dist/` (gitignored). It runs on x86_64 Linux only: the tarball targets Ubuntu 26.04 amd64. The bundled moq-x264 stamps the latency SEI; `X264_LATENCY_SEI=0` disables it.
- **Receiver:** `subscribers/moq/`, built against the libmoq commit in `LIBMOQ_COMMIT`. Keep it equal to the `libmoq` row of the tarball's `BUILDINFO.md`.
- **No `sent_frames.csv`:** frame loss uses gap analysis.
- **Delivery timeout and group order:** the receiver states them on its media track, in the SUBSCRIBE or in its answer to the publisher's PUBLISH: `MOQ_OBJECT_DELIVERY_TIMEOUT_MS` and `MOQ_SUBGROUP_DELIVERY_TIMEOUT_MS` (MOQT 8), `MOQ_GROUP_ORDER` (`asc`, `desc`) and `MOQ_SUBSCRIBER_PRIORITY`. Unset ones are not sent. The publisher then never hands over an object older than its object timeout; this replaces moq-lite's `max-latency`, and the group order its ascending flag. The variants are the ones moq-lite had: `moq-ffmpeg-<ms>` (70, 125, 200, 500, 1000, 2000) takes the newest group first, as moq-lite did by default, `moq-ffmpeg-<ms>-asc` (all but 2000) the oldest, and `moq-ffmpeg-inf` / `moq-ffmpeg-inf-asc` ask for no timeout, newest or oldest group first. A group order only shows once the backlog spans groups, past the 2 s GOP, hence also `moq-ffmpeg-4000` / `-4000-asc`. `moq-ffmpeg` sends neither: libmoq then applies the publisher's `DEFAULT_PUBLISHER_GROUP_ORDER`, and Ascending when the track advertises none, so the descending baseline with no timeout is `moq-ffmpeg-inf`, not `moq-ffmpeg`. Test 8 compares them under a 2 Mbps cap. Those lanes set only the object timeout. The subgroup timeout has lanes of its own, marked `sg` so neither reads as the other: `moq-ffmpeg-sg<ms>` (125, 2000), newest group first like the unsuffixed object lanes, sets only `MOQ_SUBGROUP_DELIVERY_TIMEOUT_MS`. On draft-18 the publisher starts that timer once a subgroup's last object is published and resets the subgroup's stream if it is not delivered by then.
- **Transport traces (off by default):** `MOQ_BINLOG_DIR` makes the receiver write picoquic's binary log of every connection, every packet included, into that directory (`/output/binlog` lands in the lane's results directory), one `<initial-cid>.<hex>.server.log` per connection. The receiver image ships `picolog_t` from the same picoquic to convert them: `picolog_t -f qlog -o <dir> <file>.log` for qlog, `-f csv` for the congestion-control CSV (cwin, RTT, bytes in flight, pacing). It is the receiver's side of the connection: the congestion state that limits the media is the publisher's, and neither publisher can write a log without a rebuild. `MOQ_PQ_THREADED_STATS=1`, passed to the receiver and to both MoQ publishers, makes libmoq print one `MOQ_PQ_STATS` line at stop (send-queue high water and would-block count, last cwin, RTT and pacing rate) into `run.log`.

## MoQ OBS Profile (IETF MOQT)

`moq-obs` measures the same IETF MOQT stack as `moq-ffmpeg`, with OBS as the publisher: the `obs-moq` plugin publishes to the receiver directly, with no relay in between.

```
[moq-obs-publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [moq-receiver]
 10.0.1.20                                 10.0.1.10 / 10.0.2.20                  10.0.2.30:4443 (moqt://)
```

- **Publisher:** the `obs-studio-*.deb` and `obs-moq-*.deb` built by `moq-media-builds`, copied into `publishers/obs/dist/` (gitignored). The receiver service is shared with `moq-ffmpeg`, and the image with `srt-obs`.
- **t0:** stamped by the moq-x264 inside `obs-x264`, exactly as in `moq-ffmpeg`, so both profiles measure from encoder output onwards and OBS's composition time is outside the window. `X264_LATENCY_SEI=0` disables it.
- **Headless:** OBS runs under Xvfb with Mesa's software rasterizer, so no GPU or display is needed, and `--startstreaming` starts the stream with no UI interaction. The profile and scene collection are rendered at container start from the templates in `publishers/obs/config/`; `publishers/obs/README.md` documents them, including the hardcoded ids in the scene collection.
- **Video source:** a `ffmpeg_source` looping `/media/reference.mp4`, the same clip the FFmpeg publisher encodes. `ffmpeg_source` forces `is_looping` to false unless `is_local_file` is set, so the entrypoint renders the scene in local-file mode whenever `VIDEO_INPUT_FORMAT` is empty, and in `input` mode (no looping) when it names a format such as `lavfi`.
- **Audio:** OBS always streams an audio track; with no audio source in the scene it carries silence, encoded as `publishers/encoding.env` says.
- **x86_64 Linux only:** the packages are built for Ubuntu 26.04 amd64, and OBS composing under emulation is far too slow to measure anything. Run this profile on an x86_64 Linux host.
- **Cost:** composing plus encoding takes about one core more than the FFmpeg publisher. On a shared host, check that the publisher is not competing with the receiver for CPU before trusting the numbers.
- **Delivery timeout and group order:** the receiver is the one of `moq-ffmpeg` and states them the same way, in its SUBSCRIBE or in its answer to a PUBLISH, so they apply to OBS too. `moq-obs-inf` and `moq-obs-inf-asc` take the newest and the oldest group first with no timeout, `moq-obs-<ms>` (125, 2000) is `moq-ffmpeg-<ms>` with OBS, and `moq-obs-sg<ms>` (125, 2000) is `moq-ffmpeg-sg<ms>` with OBS. Like `moq-ffmpeg`, `moq-obs` sends no group order.
- **Reconnections:** OBS reconnects by opening a new session and does not always close the old one. The receiver keeps one session per announced namespace: when a newer session announces the namespace of an older one, it closes the older one (`closing publisher session N: session M announced the same namespace`), so its late queue stops reaching `metrics.csv`. It has 4 session slots and lets the transport accept 4 connections more, so that a connection that finds every slot busy reaches it, is logged with the reason (`rejecting publisher connection: ...`) and closed; picoquic would close it silently.

`publishers/encoding.env`, shared by the four OBS profiles (and, for its video half, by the four FFmpeg ones):

| Variable | Value |
|---|---|
| `VIDEO_SIZE` / `VIDEO_RATE` | `1920x1080` / `30` |
| `VIDEO_BITRATE_KBPS` | `4000` |
| `VIDEO_GOP_SECONDS` | `2` (OBS's `keyint_sec`; the service overrides it while `OBS_APPLY_SERVICE_SETTINGS` is true) |
| `VIDEO_X264_PRESET` / `VIDEO_X264_TUNE` | `ultrafast` / `zerolatency` |
| `VIDEO_PROFILE` | `baseline` (the plugin also forces `bf=0`) |
| `VIDEO_INPUT` / `VIDEO_INPUT_FORMAT` | `/media/reference.mp4` / empty (empty means a local file, which is what loops) |
| `AUDIO_CODEC` / `AUDIO_BITRATE_KBPS` | `opus` / `128` (`rtmp-obs` overrides the codec to `aac`) |
| `AUDIO_SAMPLE_RATE` / `AUDIO_CHANNELS` | `48000` / `Mono` |

`XVFB_SIZE` stays an environment variable in `docker-compose.yml`: `1280x720`, the virtual display, not the canvas, which is `VIDEO_SIZE`.

OBS's own log is written to `output/<run>/moq-obs/publisher/obs-logs/`.

## RTMP FFmpeg Profile

`rtmp-ffmpeg` measures RTMP with the same FFmpeg binary as `moq-ffmpeg` and `webrtc-ffmpeg`, so those three share the encoder and the t0 stamp and differ only in transport. It reuses `rtmp-server` unchanged.

```
[rtmp-ffmpeg-publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [rtmp-server]
 10.0.1.20                                     10.0.1.10 / 10.0.2.20                  10.0.2.10:1935 (rtmp://)
```

- **Nothing to build:** the tarball already carries FFmpeg's native RTMP (the `rtmp` protocol and the `flv` muxer need no external library), so unlike the OBS profiles this one needed no change to `moq-media-builds`. The Dockerfile asserts both are present.
- **Publisher:** the same tarball as `moq-ffmpeg`, read from `publishers/ffmpeg/dist/` rather than copied, so one tarball serves every FFmpeg profile.
- **Video only** (`-an`), matching `moq-ffmpeg` and `webrtc-ffmpeg`. The GStreamer RTMP publisher does send AAC; use `rtmp` for a run that needs audio.
- **Encoder settings** are identical to the other FFmpeg profiles, since all four read `publishers/encoding.env`. FLV would also accept a high profile, but the file sets `baseline` for every transport because WHIP needs it and, under the `ultrafast` preset, x264 emits a baseline-compatible stream anyway.

## RTMP OBS Profile

`rtmp-obs` measures the same RTMP stack as `rtmp`, with OBS as the publisher. It reuses `rtmp-server` unchanged. RTMP is OBS's native protocol, so unlike `srt-obs` it needs nothing special from the build.

```
[rtmp-obs-publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [rtmp-server]
 10.0.1.20                                  10.0.1.10 / 10.0.2.20                  10.0.2.10:1935 (rtmp://)
```

- **Service:** `rtmp_custom` with an `rtmp://` server, which `rtmp_custom_get_protocol()` reports as `RTMP` and `GetStreamOutputType()` maps to `rtmp_output`. The server is the application (`rtmp://10.0.2.10:1935/live`) and the key is the stream name (`stream`), as RTMP splits them.
- **AAC, not Opus:** `rtmp_output` declares `encoded_audio_codecs = "aac"`, so this is the one OBS profile that cannot honour the `AUDIO_CODEC` of `encoding.env`; the entrypoint forces `aac` for it. It matches the GStreamer RTMP publisher, which also sends AAC.
- **No `repeat_headers`:** `rtmp_custom_apply_settings` sets it only for non-RTMP protocols, since RTMP carries SPS/PPS in the AVC sequence header instead. The receiver converts back to Annex-B with `h264_mp4toannexb`.
- **It exposed a bug in the shared SEI scanner.** `sei_scan_annexb` matched 4-byte start codes only. The latency SEI is the first NAL of a non-keyframe access unit and gets a 4-byte code, but on a keyframe it follows SPS and PPS and gets a 3-byte one, so every keyframe was dropped silently: the profile reported zero I-frames and a gap at each GOP boundary. The scanner now accepts both lengths, which affects every subscriber that uses the shared decoder.

OBS's own log is written to `output/<run>/rtmp-obs/publisher/obs-logs/`.

## SRT FFmpeg Profile

`srt-ffmpeg` measures SRT with the same FFmpeg binary as `moq-ffmpeg`, `webrtc-ffmpeg` and `rtmp-ffmpeg`, so those four share the encoder and the t0 stamp and differ only in transport. It reuses `srt-server` unchanged.

```
[srt-ffmpeg-publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [srt-server]
 10.0.1.20                                    10.0.1.10 / 10.0.2.20                  10.0.2.10:10080 (srt://)
```

- **Needs a rebuilt tarball, unlike `rtmp-ffmpeg`:** FFmpeg reaches SRT through libsrt, which is an external library, and the build passes `--disable-autodetect`, so it has to be asked for explicitly. The tarball in use was configured with `libx264`, `libopus`, `libmoq` and `openssl` only, so its `ffmpeg -protocols` lists `srtp` (Secure RTP, unrelated) but no `srt`. The `moq-media-builds` branch that adds `libsrt-openssl-dev` and `--enable-libsrt` produces one that works; the Dockerfile fails the build with that message if the tarball lacks it.
- **Latency:** `SRT_LATENCY_MS` is appended to the URL as `latency=<µs>`, the unit libsrt's FFmpeg wrapper expects. It is the same knob and unit as `srt-obs`, which keeps the two comparable. Registered as `srt-ffmpeg-0`, `srt-ffmpeg-120`, `srt-ffmpeg-250` and `srt-ffmpeg-450`, mirroring `srt-obs-0` / `-120` / `-250` / `-450`. 120 ms is libsrt's own default and 0 ms is the floor; 250 and 450 ms give the retransmission a budget of about 4 and 7 round trips at the 60 ms RTT of suites 2 and 8. The receiver (`srt-server`) reads the same `SRT_LATENCY_MS` for its `rcv-latency`.
- **Video only** (`-an`), matching the other FFmpeg publishers. The GStreamer SRT publisher sends Opus; use `srt` for a run that needs audio.

## SRT OBS Profile

`srt-obs` measures the same SRT stack as `srt`, with OBS as the publisher instead of the GStreamer one. It reuses `srt-server` (the GStreamer subscriber) unchanged, because OBS stamps the same `benchmark-sei-ts` SEI through its bundled moq-x264.

```
[srt-obs-publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [srt-server]
 10.0.1.20                                 10.0.1.10 / 10.0.2.20                  10.0.2.10:10080 (srt://)
```

- **No new OBS build:** the stock `obs-studio-*.deb` already carries native SRT. `ENABLE_NEW_MPEGTS_OUTPUT` defaults to `ON` and OBS's own `setup_ubuntu` installs `libsrt-openssl-dev`, so `obs-ffmpeg.so` links `libsrt.so.1.5` and registers `ffmpeg_mpegts_muxer` (`protocols = "SRT;RIST"`, `h264` + `aac;opus`).
- **How OBS picks it:** the service is `rtmp_custom` with an `srt://` server. `rtmp_custom_get_protocol()` returns `SRT` from the prefix and `GetStreamOutputType()` maps that to `ffmpeg_mpegts_muxer`, so no UI interaction and no plugin are involved.
- **Shared image:** `publishers/obs/` builds one image for all four OBS profiles; `OBS_PROTOCOL` selects which `service-<protocol>.json.tmpl` is rendered. The `obs-moq` plugin is installed either way and simply goes unused outside `moq-obs`.
- **Latency:** `SRT_LATENCY_MS` is appended to the URL as `latency=<µs>`, which is the unit OBS's libsrt wrapper parses before dividing by 1000 for `SRTO_LATENCY`. The full ffmpeg option set works in the query (`mode`, `payload_size`, `maxbw`, `pbkeylen`, `tlpktdrop`, `nakreport`, …). `SRT_STREAM_ID` goes through the service `key` as the SRT streamid; `srt-server` ignores it.
- **Audio:** `StreamMultiTrackAudioMixes=1` in `basic.ini.tmpl` is required — SRT and RIST take the multitrack path in `AdvancedOutput`, which reads that key instead of `TrackIndex`. Audio is the Opus at 128 kbps `encoding.env` asks for, as in the GStreamer SRT profile.
- **Comparable to `srt`:** both encode at 4000 kbps with `ultrafast` + `zerolatency` and a 2 s keyframe interval, and both send 1316-byte SRT payloads (7 TS packets).
- **Same caveats as `moq-obs`:** x86_64 Linux only, Xvfb with the software rasterizer, and about one extra core for composition. Run it on an x86_64 Linux host.

OBS's own log is written to `output/<run>/srt-obs/publisher/obs-logs/`.

## WebRTC OBS Profile (WHIP)

`webrtc-obs` measures the same WHIP stack as `webrtc-ffmpeg`, with OBS as the publisher. It reuses `webrtc-receiver` unchanged: the `rtph264depay` path already extracts the same SEI, whatever stamped it.

```
[webrtc-obs-publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [webrtc-receiver]
 10.0.1.20                                    10.0.1.10 / 10.0.2.20                   10.0.2.30:8080/whip
```

- **Needs a rebuilt OBS, unlike `srt-obs`:** OBS's WHIP output lives in `obs-webrtc`, which the upstream `ubuntu` CMake preset disables (`ENABLE_WEBRTC: false`) because Ubuntu packages no libdatachannel. The stock `.deb` therefore has no `obs-webrtc.so`. `moq-media-builds` builds libdatachannel static and re-configures the OBS tree with `ENABLE_WEBRTC=ON`; without that, the entrypoint fails at startup with a message saying so rather than streaming nothing.
- **How OBS picks it:** the service is `whip_custom` (registered by `obs-webrtc`), whose `get_output_type` returns `whip_output` directly — no protocol-to-output lookup, no UI.
- **t0 survives the packetizer:** `WHIPOutput::Send()` hands the encoded packet to libdatachannel verbatim and `H264RtpPacketizer` with `Separator::StartSequence` splits on Annex-B start codes without filtering NAL types, so the SEI NAL is packetized like any other.
- **Encoder settings are forced:** `WHIPService::ApplyEncoderSettings` sets `bf=0` and `repeat_headers=true` for WebRTC compatibility, so `OBS_APPLY_SERVICE_SETTINGS` must stay `true` here.
- **Audio:** WHIP accepts Opus only (`encoded_audio_codecs = "opus"`), which is already the profile's encoder.
- **Jitter buffer and NACK:** `webrtc-obs-nack200` is `webrtc-ffmpeg-nack200` with OBS; see that section for what the receiver sets and how each publisher retransmits.
- **Same caveats as `moq-obs`:** x86_64 Linux only, Xvfb with the software rasterizer, about one extra core for composition. Run it on an x86_64 Linux host.

OBS's own log is written to `output/<run>/webrtc-obs/publisher/obs-logs/`.

## WebRTC FFmpeg Profile (WHIP)

`webrtc-ffmpeg` measures WebRTC with the same FFmpeg binary as `moq-ffmpeg`, so the two profiles share the encoder and the t0 stamp and differ only in transport. FFmpeg's `whip` muxer POSTs an SDP offer over HTTP and the receiver answers from `webrtcbin`: there is no signaling broker and no TURN server.

```
[webrtc-ffmpeg-publisher]  --publisher-net-->  [Network Interceptor]  --server-net-->  [webrtc-receiver]
 10.0.1.20                                       10.0.1.10 / 10.0.2.20                  10.0.2.30:8080 (POST /whip)
```

- **Publisher:** the FFmpeg tarball in `publishers/ffmpeg/dist/`, shared with `moq-ffmpeg`. The bundled moq-x264 stamps the latency SEI; `X264_LATENCY_SEI=0` disables it.
- **x86_64 Linux only:** the tarball targets Ubuntu 26.04 amd64. Run this profile on an x86_64 Linux host.
- **Receiver:** the `webrtc-gstreamer` subscriber started with `WEBRTC_SIGNALING=whip`. Pipeline, SEI decoder, metrics and dumps are the same as in WebSocket mode; only the signaling transport changes.
- **No congestion control:** FFmpeg's offer carries `nack` and RTX but neither `transport-cc` nor `goog-remb`, so the publisher sends at a fixed bitrate and its only answer to loss is a retransmission, when the receiver asks for one (below). The GStreamer WebRTC publisher also runs with its GCC bitrate adaptation off (`WEBRTC_GCC_ADAPTIVE_BITRATE=0`), so both profiles keep a constant encoder bitrate.
- **Video only:** the WHIP muxer requires Opus stereo at 48 kHz and the rest of the suite uses mono, so the publisher runs with `-an`.
- **ICE:** the receiver gathers UDP host candidates only (`ice-tcp=false` on `webrtcbin`), because the whip muxer takes the first `typ host` candidate of the answer and refuses it if it is not UDP. There are no STUN or TURN servers: media goes straight from 10.0.1.20 to 10.0.2.30 through the interceptor.
- **H.264 profile:** `baseline`, the profile WHIP implementations agree on. It comes from `publishers/encoding.env` and therefore applies to every FFmpeg profile, so the encoder matches across transports without setting anything per profile.
- **No `sent_frames.csv`:** frame loss uses gap analysis.
- **Jitter buffer and NACK:** `webrtc-ffmpeg` and `webrtc-obs` run `webrtcbin` with `latency=0` and `do-nack` off, its default: the answer drops the offer's `nack` and RTX, the jitter buffer never asks for a lost packet and gives up on it at once. `webrtc-ffmpeg-nack200` and `webrtc-obs-nack200` let the receiver repair loss with NACK, as a browser does, and wait `webrtcbin`'s default 200 ms for it (`WEBRTC_JITTER_BUFFER_MS=200`): `do-nack` on the video transceiver (`WEBRTC_NACK=1`), so the answer keeps `nack`, accepts RTX when offered and the jitter buffer sends NACKs, and `a=rtcp-rsize` in the answer when the offer has it (`WEBRTC_RTCP_RSIZE=1`). "nack" in the key marks the repair and the number is how long the jitter buffer waits for it, as `srt-<publisher>-<ms>` names SRT's latency. t1 is taken after the jitter buffer (on `rtph264depay`'s output), so the wait for a retransmission is part of the measured latency; an in-order packet is not held. Each publisher repairs differently: FFmpeg's whip muxer offers RTX (`a=rtpmap:105 rtx/90000`, `apt=96`) and resends on the RTX SSRC, but only reads a NACK that is the first and only packet of its SRTCP datagram. `webrtcbin` never answers `rtcp-rsize`, so without `WEBRTC_RTCP_RSIZE` every NACK travels after an RR and an SDES and FFmpeg ignores it; with it, an early NACK goes out alone, while one that waits for the next regular report (RFC 4585 allows one early packet per interval) is still compound and still ignored. OBS (libdatachannel) offers `nack` without RTX and resends the original packet on the media SSRC, reading NACKs anywhere in a compound packet. The receiver logs what it got: `[RECEIVER] webrtcbin latency=…`, `[SDP] offer|answer m=video: nack=… rtx=… rtcp-rsize=…`, `[TRANSCEIVER] … do-nack=…` and `[JITTERBUFFER] … latency=… do-retransmission=…`.

| Variable | Default |
|---|---|
| `WHIP_URL` | `http://10.0.2.30:8080/whip` |
| `WHIP_WAIT_SECONDS` | `60` (how long the publisher waits for the endpoint to listen) |
| `WHIP_LISTEN_PORT` / `WHIP_PATH` | `8080` / `/whip` (receiver side) |
| `WEBRTC_JITTER_BUFFER_MS` | `0` (receiver side: `webrtcbin`'s `latency`) |
| `WEBRTC_NACK` | `0` (receiver side: `1` sets `do-nack` on the video transceiver) |
| `WEBRTC_RTCP_RSIZE` | `0` (receiver side: `1` answers `a=rtcp-rsize` when offered) |

What gets encoded comes from `publishers/encoding.env`, shared by the four FFmpeg profiles (its audio section is for OBS only):

| Variable | Value |
|---|---|
| `VIDEO_SIZE` / `VIDEO_RATE` | `1920x1080` / `30` |
| `VIDEO_BITRATE_KBPS` | `4000` |
| `VIDEO_GOP_SECONDS` | `2` (turned into x264's `-g` with `VIDEO_RATE`) |
| `VIDEO_X264_PRESET` / `VIDEO_X264_TUNE` | `ultrafast` / `zerolatency` |
| `VIDEO_PROFILE` | `baseline` |
| `VIDEO_INPUT` / `VIDEO_INPUT_FORMAT` | `/media/reference.mp4` / empty (empty means a local file, looped with `-stream_loop -1`) |

## Test Suite YAML Format

Each YAML file under `benchmark/tests/` defines one test suite (numbered by filename prefix). A suite can contain either a single test case or multiple sub-tests:

```yaml
# Single test (simple form)
name: "Test Name"
protocols: [moq-obs, srt-obs-0]            # optional; defaults to all eight
dump: true                             # optional; saves video.h264 + audio.opus to output/<protocol>/
seed: 1234                             # optional; --seed wins, and without either it is drawn at random
phases:
  - label: "phase label"
    duration: 30
    network:              # optional; omit for unconstrained
      rate: "5mbit"
      queue_limit: 40     # optional, needs rate; packets queued behind the cap (netem default 1000)
      delay: "10ms"
      loss: "1%"
      loss_burst: 5       # optional; lose `loss` in bursts of 5 packets on average (netem gemodel)
      # loss_burst_ms: 30 # instead: cut the link `loss` of the time, in outages of 30 ms on average

# Multi-test suite (tests key)
protocols: [moq-obs, srt-obs-0]            # default for all sub-tests
dump: false                            # suite-level default; overridable per sub-test
tests:
  - name: "Sub-test 1"
    dump: true                         # override suite default
    phases: [...]
  - name: "Sub-test 2"
    phases: [...]
```

The suite ID comes from the filename prefix (e.g., `05_stream_recovery.yaml` -> suite 5; there is no suite 4). Sub-test IDs are `<suite>.<index>` (e.g., `5.1`, `5.2`). Running `--test 5` executes all sub-tests in suite 5 sequentially.

## Reference Specifications

The harness was written against these IETF drafts. The MOQT version on the wire is the one libmoq (qualabs/moq5)
implements: at the pinned commit it is MOQT draft-18
([draft-ietf-moq-transport-18](https://datatracker.ietf.org/doc/draft-ietf-moq-transport/18/)). The receiver's session
termination codes follow draft-ietf-moq-transport-16, section 13.4.1.

- MOQT: [draft-ietf-moq-transport-16](https://datatracker.ietf.org/doc/draft-ietf-moq-transport/16/)
- LOC: [draft-ietf-moq-loc-02](https://datatracker.ietf.org/doc/draft-ietf-moq-loc/02/)
- MSF: [draft-ietf-moq-msf-00](https://datatracker.ietf.org/doc/draft-ietf-moq-msf/00/)
- CMSF: [draft-ietf-moq-cmsf-00](https://datatracker.ietf.org/doc/draft-ietf-moq-cmsf/00/)
