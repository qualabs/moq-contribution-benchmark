# GCP measurement cells

Terraform module, startup script and orchestrator that run a round of benchmark cells on Google Cloud. A cell is a
single on-demand VM that builds the harness images, runs the round's test suites on the round's lanes, uploads the
results and provenance to a GCS bucket, and deletes itself. A round runs `replicas` cells, at most `max_parallel` at a
time.

## Before you start

- **Your own project, bucket and deployer.** Copy `terraform.tfvars.example` to `terraform.tfvars` and set
  `project_id`, `expected_project_id`, `bucket` and either `credentials_file` or `impersonate_service_account`. The
  values in the example (`my-gcp-project`, `my-bench-bucket`, `bench-deployer@...`) are placeholders.
- **Your own harness commit.** `harness_commit` is the full SHA of the commit of this repository (or your fork) that the
  cells run. `run-round.sh upload-source` archives it from your checkout into `gs://<bucket>/sources/`, so the cells
  never fetch code from GitHub. The commits named in [docs/provenance.md](../../docs/provenance.md) are those of the
  private repository our measurement rounds ran from; they do not exist in this one, whose tree is the snapshot described
  there.
- **Your own media build.** `media_build_id` names a folder under `gs://<bucket>/media-builds/` holding the FFmpeg
  tarball, its `BUILDINFO.md` and, for OBS lanes, the OBS packages. The media builds of our rounds are published as the
  `mhv27-paper-*` pre-releases of [qualabs/moq-media-builds](https://github.com/qualabs/moq-media-builds/releases) (see
  the [README](../../README.md#media-binaries)): copy a release's assets to `gs://<bucket>/media-builds/<media_build_id>/`.
  Or build one from source with `cell_mode = "media-build"` (see the end of [Running a round](#running-a-round)), which
  needs only public repositories.
- **Round names.** R1 and R2 are our two measurement campaigns: R1 ran the earlier harness release
  `v1.2.0`, which is not part of this repository, and R2 the current harness. `harness_layout = "r1-v1.2.0"` and the
  test scenarios named `r1-*` exist to re-run that earlier release; they are kept for completeness and skipped by the
  offline checks when the tag `v1.2.0` is absent. Pull request numbers in comments (`#80`, `#88`, ...) refer to that
  private repository's history.

## What it creates

Per round, shared by its cells:

- A dedicated VPC and subnet with no ingress rules except SSH from the IAP range, and a Cloud NAT when cells have no
  external IP.
- A service account for the cells, with object read and create on the results bucket.

Per cell, one entry of `var.cells` (`replica => {zone, attempt}`):

- One VM (`machine_type`, default `t2d-standard-8`), on-demand, `on_host_maintenance = TERMINATE`, and a hard
  `max_run_duration` (`max_run_seconds`) with `DELETE`, so a stuck cell cannot keep running.
- A grant that lets the cell's service account delete that instance, and nothing else.

Every name carries the `round_id` (output `names`): network `mhv27-bench-<round_id>`, subnet `mhv27-cells-<round_id>`,
firewall `mhv27-allow-iap-ssh-<round_id>`, router and NAT `mhv27-nat-router-<round_id>` and `mhv27-nat-<round_id>`,
service account `mhv27-<first 16 characters of round_id>-<7 hex digits of its sha1>`, which fits the 30-character
limit of an account ID, and VM `mhv27-<round_id>-<replica>-a<attempt>` (at most 55 characters). Every round has its
own network and none is peered, so all of them reuse the subnet range `10.128.0.0/24`. Cells are labelled
`project=mhv27-bench`, `round=<round_id>`, `replica` and `attempt`, and so are their boot disks.

The bucket is not managed by Terraform: `destroy` never touches the data.

## Inputs the cell reads from the bucket

- `sources/moq-benchmark-<sha>.tar.gz`: `git archive` of the harness commit (`harness_commit`), verified on the VM with
  `git get-tar-commit-id`. The VM needs no GitHub credentials. With R1's harness, `-with-submodules.tar.gz` (below).
- `media-builds/<media_build_id>/`: `BUILDINFO.md` and exactly one `ffmpeg-*-linux-x86_64.tar.gz` from
  `moq-media-builds`. The cell builds the MoQ receiver (`subscribers/moq/Dockerfile`, the only Dockerfile that builds
  libmoq) with the libmoq of the media build: `compose build --build-arg LIBMOQ_COMMIT=<the libmoq Commit of
  BUILDINFO.md>`, plus `--build-arg LIBMOQ_REPO=https://github.com/<owner/repo>` from its Repository column. The
  Commit must be a full 40-hex sha, since a branch or a tag names whatever commit it points at when the image is
  built; the Dockerfile must declare `ARG LIBMOQ_COMMIT`, or the build-arg would be ignored. Either failing aborts
  the cell at stage `media-build`. The Dockerfile's own default may be a branch (main's `benchmark-system` since #81):
  it is recorded, not built. The build-args go to the single `compose build` of every profile (the other Dockerfiles
  declare neither ARG and ignore them); nothing rebuilds the receiver afterwards, since the orchestrator's
  `compose up` inside the `benchmark` container does not pass `--build`. The cell cannot read back which libmoq the
  image got: the Dockerfile fetches it quietly in a builder stage and labels nothing, so the provenance records the
  build-arg passed. `run-round.sh check` stops on a receiver without `ARG LIBMOQ_COMMIT`, and its preflight on a
  `BUILDINFO.md` whose libmoq Commit is not a sha, before anything is paid. `allow_missing_buildinfo` (with a
  mandatory `buildinfo_waiver` text) lets a smoke test run when `BUILDINFO.md` is missing or its libmoq Commit is not
  a sha: no build-arg is passed and the receiver builds the Dockerfile's default. The provenance records
  `builds.libmoq_dockerfile_default`, `builds.libmoq_built` (BUILDINFO.md's Commit), `builds.libmoq_receiver` (the
  `LIBMOQ_COMMIT` build-arg passed, `null` when none), `builds.libmoq_repo` (the repository the receiver fetches),
  `builds.libmoq_verified` and `builds.libmoq_check` (`receiver built with the media build's libmoq`, or why
it was waived), and the waiver when one was used. It also records `builds.media_build_id` and
  `builds.libmoq_congestion_control`, the congestion control of libmoq's service tier that `BUILDINFO.md` declares
  on a line such as `Congestion control (libmoq service tier, build-time): cubic.` (`null` when it has none, as builds
  before 2026-10-30), and `builds.congestion_control_consistency`: `matched` or `mismatch` against the round's
  `kernel_congestion_control`, or `not compared: ...` when either is unset. They are independent knobs, so a
  mismatch never fails the cell: it logs a `WARNING` line.
- When `compose_profiles` has any `*-obs` profile, also exactly one `obs-studio-*.deb` and one `obs-moq-*.deb` from
  the same media build. The cell copies them to `publishers/obs/dist/`, where the OBS image takes them from, records
  their sha256 in the provenance (`builds.obs_packages_sha256`), and aborts at the `media-build` stage if either is
  missing.

## Tests, lanes and profiles

`tests` are suite IDs of `benchmark/tests/` (1, 2, 3, 5, 6 and 7 so far; there is no suite 4). The module takes any
number of one or two digits; `run-round.sh check` stops when `benchmark/tests/` at `harness_commit` has no YAML for
one, so a suite the team adds needs no change here. A cell runs them in order,
each as one orchestrator invocation, `run --test <id> --protocols <lanes>`, and requires a `report.json` per test
case (suite 5 has two) listing every lane with data, and a `metrics.csv` with data rows per lane; otherwise it fails
at stage `benchmark`, and `status.json` names the test. `lanes` are protocol keys of `benchmark/protocols.py`. The
module checks only their form: lowercase letters and digits in two or more dash-separated parts, at most 48
characters (`moq-ffmpeg`, `srt-obs-120`, `moq-ffmpeg-inf-asc`, a SUBGROUP lane such as `moq-obs-sdt125-desc`), which
keeps a key safe in the metadata, in `--protocols` and as a directory name. The compose profiles the cell builds
derive from them (output `compose_profiles`): the first two parts of each lane's key, `<family>-<publisher>`
(`srt-obs-0` and `srt-obs-120` both need `srt-obs`, `moq-ffmpeg-inf-asc` needs `moq-ffmpeg`), once, plus
`benchmark`. A lane's results are in the directory `report.json` gives it in `csv_dirs` (its `output_dir`), which
need not be its key. Which keys exist is `harness_commit`'s: `run-round.sh check` reads the `PROTOCOLS` table of
`benchmark/protocols.py` at that commit with Python's `ast`, whatever the file's spacing, and stops when a lane is not
one of its keys, or when the profile `protocols.py` gives a lane is not the one derived from its key. A lane the team
adds to `protocols.py` needs no change here, only a `harness_commit` that has it.

## R1's harness (`harness_layout = "r1-v1.2.0"`)

The bridge re-runs R1's harness, tag `v1.2.0`, on the same cells. `harness_layout` is `"current"` by
default, and R2 rounds do not change. With `"r1-v1.2.0"`:

- `lanes` must be keys of `benchmark/protocols.py` at `v1.2.0` (`rtmp`, `srt-0`, `webrtc`, `moq-direct-inf`, ...),
  and `lane_profiles` must give each lane its compose profile (`webrtc = "webrtc-gstreamer"`, `srt-0 = "srt"`,
  `moq-direct-inf = "moq-direct"`); `check` compares each with the `profile` field of the lane at `harness_commit`.
- There is no media build: `media_build_id` stays unset, the preflight does not look at `media-builds/`, and the
  cell neither copies an FFmpeg tarball nor passes `LIBMOQ_COMMIT`. CPU pinning must stay unset.
- `upload-source` archives the superproject, then each submodule at the commit the superproject records (from the
  checkout's own submodule repository, or fetched by SHA from its `.gitmodules` URL), under its path, and a manifest,
  `.mhv27-submodules.tsv` (path, commit, URL). `git get-tar-commit-id` still gives `harness_commit`. The object is
  `sources/moq-benchmark-<sha>-with-submodules.tar.gz`, so it never collides with a plain archive of the same commit.
- The cell fails at stage `source` unless the tarball has `moq/Cargo.toml`, `moq/Cargo.lock` and the manifest. The
  provenance records `code.harness_layout` and `code.submodules`; `builds` is `"not-applicable"`.
- `v1.2.0`'s compose takes coturn as `coturn/coturn:latest`, so which coturn R1 itself ran is unknown. The cell pins
  it to coturn `4.15.0`, `coturn/coturn@sha256:0feee4fc1f45c7c053c8fee3e1ab941b1a1b9a0429bc01e18126735410770bfd`,
  the `:latest` of 2026-07-22 to 2026-07-30 by Docker Hub's `tag_last_pushed`, the week before R1's report v1.2
  (2026-07-30). Since `4.18.0` turnserver rejects R1's `--no-dtls` (coturn/coturn#2079) and exits 255, as in
  the bridge's smoke rounds; up to `4.16.0` the flag still turns DTLS off, as in R1. At stage
  `pull`, after the compose pull, it pulls that digest and tags it `coturn/coturn:latest`, and fails unless the tag then carries the
  digest. A compose override file would not do: the orchestrator of `v1.2.0` runs `docker compose -f
  docker-compose.yml`, which reads no override, and `compose up` uses the local tag without pulling. The tarball is
  not changed. The provenance's `code.image_pins` records the pin (`{}` in the current layout), and `code.images`
  the image ID the tag had at upload. `R1_IMAGE_PINS` in `cell-startup.sh` holds it.

## Interceptor monitor

Three round-file switches, off by default, measure what the publishers put on the wire, behind each lane's
`network-interceptor`:

- `measure_interface_rate`: every second the cell reads `/proc/<pid>/net/dev` of the interceptor and appends a row
  per interface (named `publisher-net` or `server-net` by its address) to `interceptor-net.csv` in that lane's
  results directory. The send rate is the difference of `rx_bytes` of `publisher-net` between rows.
- `capture_pcap`: tcpdump, in the interceptor's network namespace, on its `publisher-net` interface, into
  `interceptor-publisher-net.pcap` in the lane's directory, `pcap_snaplen` bytes per packet (128 by default; 0 is
  whole packets, about 40 MB per lane of suite 1). Meant for a smoke round.
- `measure_queue_backlog`: every 250 ms the cell runs `tc -s -j qdisc show` in the interceptor's namespace on its
  `server-net` interface, the one that holds the rate cap, and appends the output as one JSON line
  (`{"ts_us", "interface", "qdiscs"}`) to `interceptor-qdisc.jsonl` in the lane's directory: the backlog in bytes
  and packets and the drops of the `htb` and its `netem` leaf. Meant for suite 8, the capacity drop.

The cell gives each interceptor container to the lane whose `run.log` was written last. The provenance's
`run.interceptor_monitor` says what was on and how many lanes got each file. TLS key logging for QUIC decryption is
not wired: `v1.2.0`'s compose passes no `SSLKEYLOGFILE` to the MoQ containers.

## Send-rate check

`rate-check` (Python 3, standard library only) turns the counters into the validity check: a
run is repeated when its send rate in the first phase without impairment of a test case is more than 10 % off its
lane's reference, and the reference of each lane is its send rate in the `Baseline` of suite 5 (cases 5.1 and 5.2) in
the round that verifies the build (`build-verify` below). A rate cap of 50 Mbps or more, ten times what any lane sends,
counts as no impairment: suite 8's baseline caps at `100mbit` only to set up the `htb` its steps change, and is the
phase checked there.

```bash
# references: per lane, the median of the Baseline send rates of cases 5.1 and 5.2 of every replica
python3 -I rate-check references --results round-state/build-verify/results --output rates.json
# check: every succeeded attempt, test case and lane against rates.json
python3 -I rate-check check --results round-state/official/results --references rates.json \
  --ledger round-state/official/ledger.json --tests 1,2,3,5,6 --json rate-check.json
# or inside the summary
RATE_REFERENCES=$PWD/rates.json ./run-round.sh summary rounds/official.tfvars
```

- **Send rate**: `rx_bytes` of `publisher-net` in the lane's `interceptor-net.csv` (L2: audio, headers and
  retransmissions included), from the first to the last sample inside the phase window, over the time between them,
  in Mbps. The samples have to span half the window at least, and a counter that goes back (a new interceptor) gives
  no rate.
- **Phase window**: the lane's entry in `timing_by_lane` of `report.json`, from `start_epoch_ms` (where the phase's
  network change was applied) to `end_epoch_ms` (where the next one was). R1's harness writes no `timing_by_lane`, so
  the window comes from the lane's `Collecting data ... start_ns=` and `end_ns=` lines in the case's `run.log`. The
  top-level timing of a phase is the first lane's and is never used.
- **Reference**: at `ad0c010`, `benchmark/tests/05_stream_recovery.yaml` has two cases, `Stream Recovery: Packet Loss
  (Silent)` and `Stream Recovery: Network Unreachable`, whose first phase is a 20 s `Baseline` with no `network`
  (lines 17-18 and 28-29), so 0 ms and no impairment (`test_loader.py`, line 70). The harness numbers them 5.1 and
  5.2 (`test_loader.py`, line 118), in `report.json`'s `test_id` and in the case directories `test5-1_<ts>` and
  `test5-2_<ts>` of each attempt. Per lane, `references` pools the `Baseline` send rate of both cases of every
  replica and takes the median of all of them (`values` keyed `rNN/aN/<case>`). It also records each case's median
  (`cases`) and their spread, `|a - b| / min(a, b)` (`case_spread_pct`); over 2 % it sets `case_spread_flag` and
  prints a `WARNING` line, and the reference is still the pooled median. A replica that lacks one of the cases is
  `NO-DATA`. `--test` takes another test (`2`, all its cases) or one case (`5.1`). In the bridge round, suite 2's 30 ms
  `baseline` sends 0.4-1.9 % less than these references (median per lane), within the tolerance.
- **Without impairment**: loss 0, jitter 0, no rate limit, no disconnect, and the delay equal to the smallest delay of
  the case's phases. Suite 2 emulates 30 ms in every phase, so its `baseline` qualifies; at `ad0c010` the checked
  phase is the first phase of every suite (`Baseline` of 1 and 5, `baseline` of 2 and 3, `Pre-IP-change` of 6).
  `report.json` does not record a phase's `action`, so an `ip_change` phase with no network change would also
  qualify.
- **Verdict**: `PASS` within +-`--tolerance` % (10), `REPEAT` outside, `NO-DATA` when the reference, the report, the
  lane, the window, the counters or enough samples are missing; nothing passes without a rate. A test of `--tests`
  with no case in an attempt is `NO-DATA` for every lane of `--lanes` (default: the lanes of `rates.json`). The exit
  code is 1 when any row is `REPEAT` or `NO-DATA`, unless `--report-only` (what the summary uses), and 2 on bad input.
- **For information**: the offered rate and delivered/offered (`server-net` `tx_bytes` over `publisher-net`
  `rx_bytes`) of every phase, median over the replicas, which do not decide a repeat: under loss the offered rate
  rises with retransmissions or falls with the congestion controller, and delivered/offered falls to 1 - p.
- **Attempts**: the succeeded ones of `--ledger`, else the highest-numbered attempt of each replica.

On the bridge round (R1's harness, windows from `run.log`) the references of test 1 give 0.347 Mbps for every MoQ lane,
0.500 for `rtmp` and 0.418 and 0.419 for the SRT lanes, as an independent script measured.

## Image pull and container deaths

In every layout, right after the build, the cell runs `compose <profiles> pull --ignore-buildable` (stage `pull`), so
the images the profiles take from a registry are on the VM before the first lane, instead of being pulled inside
it. In `v1.2.0` that is coturn (and nginx, of the `dashboard` profile no round builds); the current harness has no
such service, so there it pulls nothing and R2 runs do not change.

From the benchmark stage to the upload, the cell follows `docker events` for container `die` events. For each
container that exits with a non-zero code it saves `docker logs --timestamps` (stdout and stderr) at once, before the
orchestrator takes the lane down, into `container-deaths/<UTC time>_<case dir>.<lane dir>_<container>_exit<code>.log`
at the run's prefix, with an index, `container-deaths/deaths.csv` (`at,lane,container,exit_code,log_saved,log_file`).
The lane is the one whose `run.log` was written last (`before-any-lane` before the first), so a container that dies
while the next lane starts may carry the previous lane's name; the time tells them apart. A container stopped by
`compose down` that exits 143 or 137 is recorded as well. When docker cannot give the log (the container is already
removed), the index says `log_saved` false; the watcher never fails the run. The provenance's
`run.container_deaths` counts the deaths; without any, there is no `container-deaths/`.

libmoq prints `MOQ_CC congestion_control=<algo>` on stderr at every connect (qualabs/moq5#9; `MOQ_CC_LOG=0` turns
it off), and the MoQ publishers (FFmpeg `-f moq`, obs-moq) and the MoQ receiver link it, so the orchestrator's
compose logs put those lines, prefixed `<container> | `, in each lane's `run.log`. At upload time (after a failure
too) the cell reads them from every `results/<case>/<lane>/run.log` whose lane directory starts with `moq`, skips
the other lanes, and records `run.congestion_control_observed`: `libmoq_declared` (the
`builds.libmoq_congestion_control` of above), `moq_lanes`, `counts` per status, the `publisher_values` and `receiver_values`
seen, and one entry per MoQ lane with `case`, `lane`, `status`, `publisher_values`, `receiver_values` and
`containers` (`container`, `role`, `values`, `lines`). A container named `*-publisher` is a publisher; one with
`receiver` in its name, the receiver. The status compares only the publishers' values with `libmoq_declared`:
`matched`; `mismatch`, which logs a `WARNING` line in `cell.log`; `not logged`, a MoQ lane with no publisher line
(a libmoq before #9, or `MOQ_CC_LOG=0`); or `not compared` when `BUILDINFO.md` declares none. The receiver's libmoq is
built by the harness, at the media build's commit but with moq5's CMake default (bbr), so its values are recorded
apart and compared with nothing. None of this fails the cell; if the logs cannot be read, the field is `null` and `cell.log`
says so.

## CPU pinning

Four round-file variables, all unset by default, pin the harness containers to CPUs: `publisher_cpuset`,
`subscriber_cpuset` and `housekeeping_cpuset` (the harness's `PUBLISHER_CPUSET`, `SUBSCRIBER_CPUSET` and
`HOUSEKEEPING_CPUSET`, in docker's `--cpuset-cpus` syntax, like `"1-5"` or `"0,2-3"`) and `video_x264_threads`
(`VIDEO_X264_THREADS` of `publishers/encoding.env`). Pinning is all or none: Terraform rejects a round file that sets
some of the four and not the others, a malformed or backwards range, and a thread count that is not a whole number
of at least 1. Set the thread count to the number of publisher CPUs: x264 otherwise counts the CPUs of its affinity
mask, so the encoder would change with the box.

- `run-round.sh check` (and `run`) compares the CPU ids with the CPUs a cell of `machine_type` has, the vCPUs of the
  type, halved by `threads_per_core = 1`, and stops before anything is paid when one is beyond them. It logs the CPUs
  left out of every set, which is where dockerd and the softirq that dequeues netem run, and warns when there are
  none.
- The cell, at stage `pinning` (right after `source`, before the media build and the image build), fails when a
  CPU id is not in `/sys/devices/system/cpu/online`. Otherwise it writes the three cpusets into the checkout's
  `.env`, which compose reads for the `compose run` that starts the orchestrator; the `benchmark` service passes them
  on, through its environment, to the compose the orchestrator runs for each lane. It writes the thread count into
  the `VIDEO_X264_THREADS=` line of `publishers/encoding.env`, which must exist exactly once.
- The provenance's `run.cpu_pinning` holds the requested sets, the thread count, the sha256 of the
  `encoding.env` the publishers read and the host's online CPUs; it is `"unpinned"` when the four are unset. What
  each container actually got is in its `[cpuset]` log line, and `report.json` repeats the sets as `cpu_pinning`.

## Netem seeds

`seed_base` (a whole number from 0 to 2^31 − 1, or `null`, the default) makes every cell pass `--seed` to the
orchestrator for each suite. The seed of replica `rNN` and suite `T` is the first 8 hex digits of
`sha256("mhv27-seed:<seed_base>:rNN:T")`, as a number, modulo 2^31 (the range `benchmark/seeding.py` accepts). It
depends on nothing else: not on the round, the attempt, the zone or the order of `tests`. So a retry runs each suite
with the same seed, two rounds with the same `seed_base` (for example a CUBIC and a BBR round) give replica rK
the same seeds, and the replicas differ from one another. Within one orchestrator run every lane shares the seed,
and the orchestrator derives each phase's from it.

- With `null` no `--seed` is passed: each run takes the suite's `seed:` or draws its own, as before.
- `run-round.sh check` stops when `benchmark/runner.py` at `harness_commit` takes no `--seed` (main has it since #80)
  and prints the seeds of every replica and suite. The cell checks the same at stage `source`, before anything is
  built, and fails when the metadata lacks a seed for one of its suites.
- The provenance records `run.seed_base` and each suite's `seed` in `run.test_timeline` (`null` without
  `seed_base`); the orchestrator also writes it in `report.md` and `report.json`.
- `harness_layout = "r1-v1.2.0"` rejects `seed_base`: R1's harness has no `--seed`.

## Kernel TCP congestion control

`kernel_congestion_control` (`"cubic"`, `"bbr"` or `null`, the default) sets the kernel's
`net.ipv4.tcp_congestion_control` on every cell of the round, for the RTMP lanes: only TCP traffic uses
it, that is, the RTMP publishers' (the interceptor forwards packets and terminates no TCP); MoQ, SRT and WebRTC run
over UDP with their own control. moq5's control is chosen when its media build is compiled, not here.

- The value is per network namespace since Linux 4.15, and a new namespace starts with the initial namespace's
  (`tcp_sk_init` in `net/ipv4/tcp_ipv4.c`). So the cell sets it at stage `congestion-control`, right after
  `qdiscs` and before anything of the harness is fetched, built or started: every container of the round starts with
  it. When the algorithm is not in `tcp_available_congestion_control` it loads `tcp_<cc>`, from
  `linux-modules-extra` when the base modules lack it, as for the qdiscs. It also adds the algorithm to
  `tcp_allowed_congestion_control`, which a namespace other than the initial one needs to choose it itself
  (`net/ipv4/tcp_cong.c`). It fails the stage when the host does not read the value back.
- At stage `congestion-probe`, after `pull` and before the first lane, the benchmark image, which every round
  builds, runs `cat /proc/sys/net/ipv4/tcp_congestion_control` once in a container of its own (`compose run --rm -T
  --no-deps --entrypoint cat benchmark`): a network namespace made by the same docker as the publishers'. The cell
  fails when it does not read the requested value.
- The provenance's `run.kernel_congestion_control` holds `requested` (`null` when unset), what the kernel reads back at
  the upload on the host (`host`) and what the probe read (`container`, `null` without a probe), and the
  `available` and `allowed` lists. With `null` the kernel is left as the image boots it (CUBIC on `ubuntu-2604`), and
  the provenance still records it.
- `run-round.sh check` logs the value and the RTMP lanes it applies to.

## Outputs

`runs/<round_id>/<replica>/a<attempt>/`: the harness results, `container-deaths/` (above), `provenance.json` (commits, build, machine, CPU platform,
pinning, waivers, the round, replica and attempt, the tests and when each started and ended), `cell.log` and
`status.json` (`stage`, `outcome`, and `test` when a test failed). The attempt is in the path because the cell's
`objectCreator` role cannot overwrite: a retry writes next to the failed attempt, not over it.

## Running a round

A round is defined in `rounds/<round_id>.tfvars` (gitignored; start from `rounds/example.tfvars.example`):
`round_id`, `harness_commit`, `media_build_id`, `tests`, `lanes`, `machine_type`, `threads_per_core`, `replicas`,
`region`, `zones` (an ordered fallback list), `max_parallel`, `max_attempts` (default 2) and `max_round_hours`
(default 4), plus the cell knobs (`allow_missing_buildinfo` with its `buildinfo_waiver`, `assign_external_ip`,
`cpu_sample_seconds`...). `terraform.tfvars` keeps what every round shares: project, deployer identity and bucket.
The round has its own Terraform workspace, named after `round_id`. `run-round.sh` drives it:

```bash
cp terraform.tfvars.example terraform.tfvars            # once
cp rounds/example.tfvars.example rounds/<round_id>.tfvars
terraform init
./run-round.sh upload-source rounds/<round_id>.tfvars --yes   # once per harness_commit; without --yes, only shows it
./run-round.sh check         rounds/<round_id>.tfvars         # validate, preflight, estimate, quota; spends nothing
./run-round.sh run           rounds/<round_id>.tfvars         # creates the workspace, plans the first batch, stops
./run-round.sh run           rounds/<round_id>.tfvars --yes   # runs the round, destroys it, writes the summary
./run-round.sh summary       rounds/<round_id>.tfvars         # rebuilds the summary from the bucket
./run-round.sh destroy       rounds/<round_id>.tfvars         # destroy and inventory check, after an interrupted run
```

`upload-source` makes the source tarball the cells fetch: `git archive --format=tar.gz <harness_commit>` from
`HARNESS_REPO` (default: the checkout `run-round.sh` is in), checks with `git get-tar-commit-id` that it carries that
commit, and copies it to `gs://<bucket>/sources/moq-benchmark-<harness_commit>.tar.gz` with `--no-clobber`. A commit
the checkout does not have is refused (fetch it first). It never overwrites: when the object exists, it downloads it
and checks its commit instead, and stops if it is another one, since a cell may be reading it and the bucket may keep
versions. It writes to the bucket, so without `--yes` it prints what it would upload and stops.

What it does:

1. **Validates** the round file through `terraform console`, so every variable validation applies (an unknown test
   such as 4, a zone outside the region, a waiver missing), checks that `harness_commit` is in this repository and
   has the YAML of every test and every lane in `benchmark/protocols.py`.
2. **Preflights the bucket**, read-only (`gcloud storage ls` and `cat`), for what every cell fetches before its first
   test: `sources/moq-benchmark-<harness_commit>.tar.gz`; in `media-builds/<media_build_id>/`, exactly one
   `ffmpeg-*-linux-x86_64.tar.gz`, exactly one `obs-studio-*.deb` and one `obs-moq-*.deb` when a compose profile is
   `*-obs`, `BUILDINFO.md` with a libmoq commit sha unless `allow_missing_buildinfo` (then it logs the waiver),
   and, when the build has a `status.json`, that it says `succeeded`. The URIs are the module's locals and the file names the constants of
   `cell-startup.sh`, so it looks for what the cell will. It lists every missing or ambiguous object with what fixes
   it (for the source, `run-round.sh upload-source`) and stops before any plan; a listing that fails for another
   reason (permissions) stops it too, since it proves nothing.
3. **Estimates** each cell's hard cap: `max_run_seconds = (600 s of build + per test: the phase durations of its YAML
   x lanes + its test cases x the lanes' overhead of 30 s per FFmpeg lane and 50 s per OBS lane) x 1.5`. It refuses
   the round, before any plan, when that exceeds `max_round_hours`. For instance, suite 1 on the ten lanes is
   `(600 + 45 x 10 + 400) x 1.5 = 2175 s`; all six suites on the ten lanes come to about 4.1 hours and need a
   higher `max_round_hours` or two rounds.
4. **Checks the quota** with `gcloud compute regions describe` (the machine family's quota, such as `T2D_CPUS` or
   `C2D_CPUS`, `CPUS`, and `IN_USE_ADDRESSES` with external IPs) and `gcloud compute project-info describe`
   (`CPUS_ALL_REGIONS`), counting the machine type's vCPUs (16 for `c2d-standard-16`, also with
   `threads_per_core = 1`), and lowers `max_parallel` to what fits. The round's one shared network must also fit the
   project's `NETWORKS` quota (the default network already takes one), unless it exists from a resumed run.
5. **Plans** the first batch and stops, unless `--yes` is given: a round spends money, and the owner approves it.
6. **Runs** the round: it writes the cells map to `round-state/<round_id>/cells.tfvars.json` and applies it with
   `TF_WORKSPACE=<round_id>`; when a cell finishes, the next replica takes its slot in a new apply. When a zone has
   no capacity for a cell (`ZONE_RESOURCE_POOL_EXHAUSTED`, "does not have enough resources", a zonal quota), only
   that cell moves to the next zone of `zones`; when the list is exhausted, the replica is reported and the round
   goes on. It polls each cell's `status.json` (every `POLL_SECONDS`, default 60) and retries, as a new attempt and
   up to `max_attempts`, only infrastructure failures: the VM was not created, the VM is gone without a
   `status.json`, or the cell failed at stage `install` or `qdiscs`. A failure at `congestion-control`, `source`,
   `pinning`, `media-build`, `build`, `pull`, `congestion-probe` or `benchmark` is reported and not retried. An apply error counts only for a replica of the cells map just applied:
   one on a replica outside it (one already done, say) leaves that replica's state as it is and stops the round,
   which `run --yes` resumes or `destroy` ends.
   A cell deletes its own VM when it ends, while its instance and IAM member stay in the Terraform state. The google
   provider drops a resource whose read answers 404 during the refresh, so a VM already gone stops nothing; but the
   next apply would create it again, under the same name, for a replica whose `status.json` the poll has not read
   yet. So before the first plan, each later apply and the destroy, the orchestrator asks Compute Engine
   (`gcloud compute instances describe`, read-only) about every cell instance in the state and runs
   `terraform state rm` on the instance and its IAM member only when the answer is "not found"; it logs each removal
   and records the VM in `round-state/<round_id>/self-deleted-vms`, which keeps the replica out of the cells map. Any
   other answer (a permission error, say) stops the round and leaves the state as it is. A VM still running, such as
   one kept by `keep_vm_on_failure`, stays in the state and is destroyed as usual.
   A VM gone between that check and the refresh would still be created again, so every apply is of a saved plan
   (`terraform plan -out`), checked first with `terraform show -json`: a create of `google_compute_instance.cell`
   for a replica whose current attempt already started (in the ledger, running with a `started_at`) is not applied.
   When Compute Engine reports that VM not found, the replica leaves the cells map as above and the map is planned
   again; its `status.json` gives its outcome at the next poll. Otherwise (the state lost a VM that still runs, or
   the replica is not running) nothing is applied and the round stops. A saved plan does not refresh again, so what
   was checked is what runs.
   A VM still deleting itself when Terraform reads it is gone when Terraform deletes it, and the delete fails with
   `Error deleting instance: googleapi: Error 404 ... was not found` (a pilot round, 2026-10-23). When an apply or the
   destroy fails so on a cell's instance or IAM member, the orchestrator forgets the self-deleted cells, with the
   same check, and runs it once more. Terraform 1.17 sends that 404 without the resource's address (two
   earlier rounds); such a diagnostic counts only when the VM it names, by name and zone, is a cell
   instance in the round's state, and is a failure of the round otherwise. A second such failure, or a 404 for a VM that Compute Engine still describes,
   stops the round; any other destroy error stops it without a retry.
7. **Destroys** the workspace and checks the inventory: no instance or disk labelled with the round, and no network,
   subnet, firewall, router or service account with its names. The same listing must first find the `default`
   network (`INVENTORY_CONTROL_NETWORK`), or an empty answer would prove nothing.
8. **Summarises** in `round-state/<round_id>/summary.md`: a line under the header with the media build, the libmoq
   congestion control its `BUILDINFO.md` declares (from the provenance of the succeeded attempts: their common
   value, `not declared`, or `mixed` when they differ) and the one their MoQ publishers logged
   (`observed: cubic in 9/9 MoQ lanes`, one entry per set of values, `not logged` for lanes without the line, `not
   recorded` when no provenance has `run.congestion_control_observed`), the round's `kernel_congestion_control` and `seed_base`; one
   row per attempt with its zone, outcome, real duration
   (from the apply that created it to its `status.json`) and approximate cost (real hours x the on-demand price of
   the machine type, with disk and external IP), and one row per test case, phase, lane and replica with P50, P95
   and frames lost from each `report.json`. With `RATE_REFERENCES` set to a `rates.json`, it appends the send-rate
   check of the succeeded attempts (see [Send-rate check](#send-rate-check)) and writes `rate-check.json` next to
   the summary; unset, the summary says the check was skipped. It builds all this from a copy of the round's
   `*.json`, `*.csv`, `*.log` and `*.md` in `round-state/<round_id>/results/` (`gcloud storage rsync` with an
   `--exclude` of every other path); the `video.h264` and `audio.ogg` of each replica, like any other file, stay
   in the bucket.

`round-state/<round_id>/` (gitignored) keeps the ledger of every replica and attempt, so `run --yes` resumes an
interrupted round, and the plan, apply and destroy logs (`destroy-retry.log` too, after a self-deleted VM). Every
`gcloud` call carries `--project`, and `--impersonate-service-account` when the deployer is impersonated. A cell left
by `keep_vm_on_failure` is still destroyed by the next apply of the round or by its final destroy: to debug one, run
it outside a round.

A media-build VM (`cell_mode = "media-build"`) is not run by `run-round.sh`: plan and apply it by hand in its own
workspace with a one-cell map, for instance `-var 'cells={r01={zone="us-west1-a",attempt=1}}'`. It reads
qualabs/moq-media-builds at `media_build_commits.builder` as a `git archive` from `gs://<bucket>/sources/`, and its
build clones every other source from public GitHub (qualabs/moq-x264, openmoq/FFmpeg, qualabs/moq5, picoquic, OBS)
through the cell's egress, without credentials. The paper's builds used x264 `648699ee2cd3fa57b4387aee9adaf6660cbc7fa1`,
FFmpeg `b30809d120253c004eda83ed4a6df18bfa34394d` (tree-identical to the private commit their `BUILDINFO.md` records)
and libmoq `c55be9bc681cc356c748d9b95884e56beca82d98`. Upload the builder first:

```bash
git clone https://github.com/qualabs/moq-media-builds.git && cd moq-media-builds
git archive --format=tar.gz <builder sha> | gcloud storage cp - gs://<bucket>/sources/moq-media-builds-<builder sha>.tar.gz
```

Offline checks, which never call GCP:

```bash
terraform test                        # mocked provider; its values override terraform.tfvars
bash tests/dry-run.sh                 # the cell's startup script against stubs
bash tests/run-round-dry-run.sh       # run-round.sh against a stubbed terraform and gcloud
python3 -I tests/rate-check-test.py   # rate-check on synthetic rounds, and on round-state/bridge-r1 when present

The `r1-*` scenarios of both dry runs need the tag `v1.2.0` in the checkout (R1's harness); without it they are
skipped. Both dry runs also need the checkout's `HEAD~1`, as a commit other than `HEAD`.
`run-round-dry-run.sh` sets each scenario's `TMPDIR` to a directory under yours, where Terraform's provider plugin
opens its Unix socket: keep `TMPDIR` short (the default `/tmp` is), or the socket path passes the 108-byte limit and
the scenarios with the longest names fail with `Failed to read any lines from plugin's stdout`.
```

`TF_WORKSPACE` picks the workspace per command; `terraform workspace select` would change it for every shell working
in this directory at once.

## Deploying from your own account

Instead of a key file, an operator can deploy with their own Google account by impersonating the deployer service
account. It needs `roles/iam.serviceAccountTokenCreator` on that service account, granted by the project owner, and
no key is shared.

1. Install the Google Cloud CLI and Terraform (`>= 1.9`).
2. Sign in, for `gcloud` and for Terraform's application-default credentials:

   ```bash
   gcloud auth login
   gcloud auth application-default login
   ```

3. Check that the impersonation works before planning:

   ```bash
   gcloud auth print-access-token --impersonate-service-account=<deployer-sa-email> > /dev/null && echo ok
   ```

4. In `terraform.tfvars`, set `impersonate_service_account = "<deployer-sa-email>"` and leave `credentials_file` out:
   exactly one of the two must be set, and `plan` fails otherwise.
5. Every `gcloud` command that reads or writes the project (`gcloud storage …`, `gcloud compute …`) takes
   `--impersonate-service-account=<deployer-sa-email>` and `--project=<project_id>`, so it acts as the deployer and
   not as your own account.

On a GCE VM, skipping step 2 leaves Terraform with the VM's own service account as application-default credentials;
the impersonation then fails, unless that account was also granted the role, and nothing is created.

## Guards

- No default project: `project_id` must equal `expected_project_id`, typed by hand. The deployer identity is always
  explicit: a key file (`credentials_file`) or the impersonated deployer (`impersonate_service_account`), exactly one
  of them, never plain ambient credentials.
- `max_run_seconds` must be at most `max_round_hours`, and a cells map can hold at most `max_parallel` cells, each
  in one of `zones` and with an attempt up to `max_attempts`.
- `terraform.tfvars`, `rounds/` (except the example), `round-state/`, `run-vars/`, state (`terraform.tfstate*`,
  `terraform.tfstate.d/`), plans and `.terraform/` are git-ignored.

## Cost

A `t2d-standard-8` on-demand in `us-central1` is about USD 0.35/h with its disk and external IP. The first smoke run
(suite 1, `moq-ffmpeg`, images built on the VM) took under 4 minutes from boot to self-delete, about USD 0.02; the
`max_run_duration` cap bounds a stuck run at about USD 0.70.

## Validated on GCP

The first smoke run (2026-10-22, `t2d-standard-8`, suite 1, `moq-ffmpeg`) succeeded end to end: `sch_netem` and
`sch_htb` load on the Ubuntu 26.04 GCE kernel, the images built in about 1 minute, the lane recorded data, the
results and provenance reached the bucket, the VM deleted itself and `terraform destroy` left an empty state. That run
and the rounds up to 2026-10-23 were unpinned (`cpu_pinning: unpinned`).

T2D capacity varies by zone: the first apply failed in `us-central1-b` with "zone does not have enough resources" and
succeeded in `us-central1-c`. On 2026-10-22, T2D was out of stock in every zone of `us-central1` (11 failed attempts)
while `us-west1-a` and `us-west1-b` worked; `zones` and the orchestrator's zone fallback exist for this.
