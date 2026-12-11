import datetime
import os
import pathlib
import re
import signal
import subprocess
import sys
import time
from dataclasses import dataclass

from benchmark import collector, ip_change, network, offloads, outages, recovery_stats, seeding, stats, track_stats
from benchmark.phase_window import PhaseWindow
from benchmark.protocols import PROTOCOLS, Protocol
from benchmark.test_loader import TestCase


PROJECT_ROOT = str(pathlib.Path(os.environ.get("PROJECT_ROOT", ".")).resolve())
RESULTS_ROOT = os.path.join(PROJECT_ROOT, "benchmark", "results")

# When running inside Docker, compose volume mounts use the host path.
# HOST_PROJECT_ROOT lets the orchestrator pass the correct host-side path
# to docker compose so volume binds resolve correctly.
_host_root = os.environ.get("HOST_PROJECT_ROOT", PROJECT_ROOT)
COMPOSE_CMD = [
    "docker", "compose",
    "-f", os.path.join(PROJECT_ROOT, "docker-compose.yml"),
    "--project-directory", _host_root,
]

ALL_PROFILES = [p.profile for p in PROTOCOLS.values()]
CONTAINER_POLL_INTERVAL = 2
CONTAINER_READY_TIMEOUT = 300
READY_POLL_INTERVAL = 0.5
READY_TIMEOUT = 60
STOP_TIMEOUT_SECONDS = 10
LOG_DRAIN_TIMEOUT_SECONDS = 2


def make_run_dir(test_case: TestCase) -> pathlib.Path:
    timestamp = datetime.datetime.now().strftime("%b%d_%H%M")
    test_id = test_case.id.replace(".", "-")
    run_dir = pathlib.Path(RESULTS_ROOT) / f"test{test_id}_{timestamp}"
    run_dir.mkdir(parents=True, exist_ok=True)
    return run_dir


def run_test(
    test_case: TestCase,
    run_dir: pathlib.Path | None = None,
) -> tuple[dict[str, dict], pathlib.Path, dict[str, list[PhaseWindow]]]:
    if run_dir is None:
        run_dir = make_run_dir(test_case)

    results: dict[str, dict] = {}
    phase_windows_by_protocol: dict[str, list[PhaseWindow]] = {}

    for protocol_key in test_case.protocols:
        protocol = PROTOCOLS[protocol_key]
        print(f"\n{'=' * 60}")
        print(f"  {protocol.name}")
        print(f"{'=' * 60}")

        try:
            result, phase_windows = _run_protocol(protocol, test_case, run_dir)
            results[protocol_key] = result
            phase_windows_by_protocol[protocol_key] = phase_windows
        except Exception as e:
            print(f"  FAILED: {e}", file=sys.stderr)
            results[protocol_key] = {"status": "error", "error": str(e)}

    return results, run_dir, phase_windows_by_protocol


def _run_protocol(
    protocol: Protocol,
    test_case: TestCase,
    run_dir: pathlib.Path,
) -> tuple[dict, list[PhaseWindow]]:
    _stop_all()

    protocol_dir = run_dir / protocol.output_dir
    protocol_dir.mkdir(parents=True, exist_ok=True)
    publisher_dir = protocol_dir / "publisher"
    publisher_dir.mkdir(parents=True, exist_ok=True)

    log_path = protocol_dir / "run.log"
    log_file = open(log_path, "w")

    os.environ["PUBLISHER_TRACKS"]       = test_case.tracks
    os.environ["METRICS_CSV_PATH"]       = "/output/metrics.csv"
    os.environ["AUDIO_METRICS_CSV_PATH"] = "/output/audio_metrics.csv"
    os.environ["READY_SIGNAL_PATH"]      = "/output/ready"
    os.environ["SENT_FRAMES_CSV_PATH"]   = "/output/sent_frames.csv"
    if test_case.dump:
        os.environ["VIDEO_DUMP_PATH"] = "/output/video.h264"
        os.environ["AUDIO_DUMP_PATH"] = "/output/audio.ogg"
    else:
        os.environ.pop("VIDEO_DUMP_PATH", None)
        os.environ.pop("AUDIO_DUMP_PATH", None)

    os.environ["HOST_OUTPUT_DIR"] = str(pathlib.Path(_host_root) / run_dir.relative_to(PROJECT_ROOT) / protocol.output_dir)
    os.environ["HOST_PUBLISHER_OUTPUT_DIR"] = str(pathlib.Path(_host_root) / run_dir.relative_to(PROJECT_ROOT) / protocol.output_dir / "publisher")
    for key, value in protocol.env.items():
        os.environ[key] = value

    # Every later compose run inherits these, so they go however the lane
    # ends: left behind, they would configure the next lane too.
    try:
        _start(protocol, log_file)
        log_proc = _start_log_collection(protocol, log_file)
        try:
            _wait_for_container(protocol.subscriber_container)
            offloads_record = offloads.disable_for_lane(protocol, protocol_dir) if offloads.is_requested() else None
            _wait_for_ready(str(protocol_dir / "ready"), protocol.ready_timeout_seconds)
            phase_windows = _run_phases(protocol, test_case)
            if offloads_record is not None:
                offloads.verify_at_end(protocol_dir, offloads_record)
        except BaseException:
            _tear_down(protocol, log_proc, log_file, lane_failed=True)
            raise
        teardown_error = _tear_down(protocol, log_proc, log_file)
    finally:
        os.environ.pop("HOST_OUTPUT_DIR", None)
        os.environ.pop("HOST_PUBLISHER_OUTPUT_DIR", None)
        for key in protocol.env:
            os.environ.pop(key, None)

    raw_csv       = _read_file(str(protocol_dir / "metrics.csv"))
    raw_audio_csv = _read_file(str(protocol_dir / "audio_metrics.csv"))
    raw_sent_csv  = _read_file(str(publisher_dir / "sent_frames.csv"))

    sessions = stats.split_sessions(collector.parse_rows(raw_csv, protocol.csv_columns, 0, 2**63))
    phases_result = {}
    path_breaks_after = [following.phase.breaks_the_path for following in phase_windows[1:]] + [False]
    run_end_ns = phase_windows[-1].end_ns if phase_windows else None
    for (phase, _, applied_ns, start_ns, end_ns), path_breaks_at_end in zip(phase_windows, path_breaks_after):
        rows = collector.parse_rows(raw_csv, protocol.csv_columns, start_ns, end_ns)
        sent_rows = collector.parse_sent_rows(raw_sent_csv, start_ns, end_ns)
        window = stats.FrameWindow(sessions, start_ns, end_ns, path_breaks_at_end, run_end_ns)
        computed = stats.compute(rows, sent_rows, window=window)
        print(f"  [{phase.label}] Samples: {computed['sample_count']} | "
              f"Lost: {computed['frames_lost']} | "
              f"Drops: {computed['video_drop_count']}")
        if computed["avg_latency_ms"] is not None:
            print(f"  [{phase.label}] Avg: {computed['avg_latency_ms']}ms | "
                  f"P50: {computed['p50_latency_ms']}ms | "
                  f"P95: {computed['p95_latency_ms']}ms")

        if raw_audio_csv:
            audio_rows = track_stats.parse_audio_rows(raw_audio_csv, start_ns, end_ns)
            computed["audio_sample_count"] = len(audio_rows)
            audio_stalls = track_stats.compute_audio_stalls(audio_rows)
            computed.update({f"audio_drop_{k}": v for k, v in audio_stalls.items()})
            computed["track_drop_time_ms"] = track_stats.compute_track_drop_time_ms(
                rows, applied_ns, end_ns
            )
            computed["bandwidth_mbps"] = track_stats.parse_bandwidth_mbps(phase.network.rate)

        phases_result[phase.label] = computed

    result = {
        "status": "ok",
        "phases": phases_result,
        "frame_accounting": stats.account_frames(
            sessions, [(w.start_ns, w.end_ns) for w in phase_windows],
            list(phases_result.values()), loss_from_gaps=not raw_sent_csv,
        ),
    }
    if teardown_error is not None:
        result["teardown_error"] = teardown_error

    if _is_recovery_test(test_case):
        recovery = recovery_stats.compute_recovery_cycles(
            raw_csv, protocol.csv_columns, phase_windows,
        )
        if recovery:
            result["recovery"] = recovery

    ip_changes = recovery_stats.compute_ip_change_outages(raw_csv, protocol.csv_columns, phase_windows)
    if ip_changes:
        result["ip_changes"] = ip_changes

    return result, phase_windows


def _run_phases(protocol: Protocol, test_case: TestCase) -> list[PhaseWindow]:
    phase_windows = []
    for index, phase in enumerate(test_case.phases):
        print(f"\n  --- {phase.label} ---")
        seed = phase_seed(test_case, index)
        if seed is not None:
            print(f"  [seed] phase seed={seed} (run seed {test_case.seed})")
        phase_outages = outages.for_phase(phase.network, phase.duration_seconds, seed)
        if phase_outages:
            print(f"  [outages] {len(phase_outages)} outages, mean {phase.network.loss_burst_ms} ms,"
                  f" {outages.time_in_outage_percent(phase_outages, phase.duration_seconds):.2f}% of the phase")
        requested_ns = time.time_ns()
        applied_ns = network.apply(phase.network, label=phase.label, seed=seed, outages=phase_outages)

        if phase.action == "ip_change":
            print(f"  Changing publisher IP ({protocol.publisher_container})...")
            applied_ns = ip_change.simulate_ip_change(protocol.publisher_container, phase.new_ip)

        # Every phase, the first included, owns the frames sent from the instant
        # its change took effect: what was sent before it ran under the previous
        # condition (or, for the first phase, before any condition was set).
        start_ns = applied_ns
        print(f"  Collecting data ({phase.duration_seconds}s)... start_ns={start_ns} ({_clock(start_ns)})")
        time.sleep(phase.duration_seconds)
        end_ns = time.time_ns()
        print(f"  Collecting data done. end_ns={end_ns} ({_clock(end_ns)})")
        phase_windows.append(PhaseWindow(phase, requested_ns, applied_ns, start_ns, end_ns))
    return _end_each_phase_at_the_next_change(phase_windows)


def phase_seed(test_case: TestCase, index: int) -> int | None:
    """The seed a phase draws its randomness from, or None when the run has
    no seed (only outside the runner)."""
    if test_case.seed is None:
        return None
    return seeding.phase_seed(test_case.seed, test_case.id, index)


def _end_each_phase_at_the_next_change(phase_windows: list[PhaseWindow]) -> list[PhaseWindow]:
    """Moves each phase's end to the next phase's applied instant; the last
    keeps the end of its duration. See PhaseWindow."""
    ends = [following.applied_ns for following in phase_windows[1:]]
    return [
        window._replace(end_ns=end_ns)
        for window, end_ns in zip(phase_windows, ends)
    ] + phase_windows[-1:]


def _tear_down(protocol: Protocol, log_proc: subprocess.Popen, log_file, lane_failed: bool = False) -> str | None:
    """Resets the network while the interceptor still exists (`compose down`
    removes it with the rest of the project), then stops the containers and
    records how each one ended, then stops the log collection and the
    profile, whatever the reset did. Returns the reset's error, or None: a
    failed reset does not throw away the measurements of a lane that ran,
    since its CSVs are on the host bind mount and do not need the containers.
    When the lane already failed, its own error is the one that propagates
    and the reset's is only printed."""
    teardown_error = None
    try:
        network.reset(label="teardown")
    except Exception as error:
        teardown_error = str(error)
        also = " too" if lane_failed else ""
        print(f"  Teardown reset failed{also}: {error}", file=sys.stderr)
    finally:
        try:
            _stop_containers(protocol.profile, log_file)
        finally:
            _stop_log_collection(log_proc, log_file)
            _stop_profile(protocol.profile)
    return teardown_error


def _stop_containers(profile: str, log_file) -> None:
    """Stops the profile's containers, the interceptor included, while
    `compose logs -f` still collects, so the lane's run.log gets what each one
    printed on its way out, and writes there the stop signal and the exit
    state of each one. `compose down` would remove them before anyone could
    read their exit code. A failure here is recorded, not raised: the lane's
    data are already collected."""
    stop = [*COMPOSE_CMD, "--profile", profile, "stop", "--timeout", str(STOP_TIMEOUT_SECONDS)]
    stop_requested_ns = time.time_ns()
    started_ns = time.monotonic_ns()
    result = subprocess.run(stop, capture_output=True, text=True)
    elapsed_ms = round((time.monotonic_ns() - started_ns) / 1_000_000)
    _log_teardown(log_file, f"compose stop --timeout {STOP_TIMEOUT_SECONDS} exited {result.returncode}"
                            f" after {elapsed_ms} ms")
    for line in (result.stdout + result.stderr).splitlines():
        _log_teardown(log_file, f"compose stop: {line.strip()}")
    for line in _describe_exits(profile, stop_requested_ns):
        _log_teardown(log_file, line)


def _describe_exits(profile: str, stop_requested_ns: int) -> list[str]:
    listing = subprocess.run(
        [*COMPOSE_CMD, "--profile", profile, "ps", "--all", "--quiet"],
        capture_output=True, text=True,
    )
    if listing.returncode != 0:
        return [f"compose ps exited {listing.returncode}: {listing.stderr.strip()}"]
    ids = listing.stdout.split()
    if not ids:
        return ["no containers to inspect"]
    result = subprocess.run(
        ["docker", "inspect", "--format", ContainerExit.INSPECT_FORMAT, *ids],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        return [f"docker inspect exited {result.returncode}: {result.stderr.strip()}"]
    return [_describe_exit(line, stop_requested_ns) for line in result.stdout.splitlines() if line.strip()]


def _describe_exit(inspect_line: str, stop_requested_ns: int) -> str:
    try:
        return ContainerExit.parse(inspect_line).describe(stop_requested_ns)
    except ValueError as error:
        return f"unreadable docker inspect line {inspect_line.strip()!r}: {error}"


@dataclass(frozen=True)
class ContainerExit:
    """How a container ended, from `docker inspect`. compose stop sends the
    container's stop signal (SIGTERM unless the service or image sets one)
    and SIGKILL STOP_TIMEOUT_SECONDS later if it is still running."""

    INSPECT_FORMAT = (
        "{{.Name}}|{{.Config.StopSignal}}|{{.State.ExitCode}}|{{.State.OOMKilled}}"
        "|{{.State.FinishedAt}}|{{.State.Running}}|{{.State.Error}}"
    )

    name: str
    stop_signal: str
    exit_code: int
    oom_killed: bool
    finished_at: str
    running: bool
    error: str

    @classmethod
    def parse(cls, line: str) -> "ContainerExit":
        name, stop_signal, exit_code, oom_killed, finished_at, running, error = line.strip().split("|", 6)
        return cls(name.lstrip("/"), stop_signal or "SIGTERM", int(exit_code), oom_killed == "true",
                   finished_at, running == "true", error)

    def describe(self, stop_requested_ns: int | None = None) -> str:
        """A container that ended before the teardown asked compose to stop
        it, such as srt-ffmpeg-publisher exiting 251 during an outage, is said
        to have exited on its own: the stop signal never reached it. One the
        teardown did not stop, such as the benchmark runner's own `compose
        run` container, has no exit code yet: docker reports 0 and a zero
        FinishedAt, which must not read as a clean exit."""
        if self.running:
            return f"{self.name}: still running, not stopped by this teardown (no exit code)"
        finished_ns = _rfc3339_ns(self.finished_at)
        if stop_requested_ns is not None and finished_ns is not None and finished_ns < stop_requested_ns:
            how = f"{self.name}: exited on its own before the teardown stopped the containers"
        else:
            how = f"{self.name}: stop signal {self.stop_signal} (SIGKILL after {STOP_TIMEOUT_SECONDS} s)"
        parts = [
            how,
            f"exit code {self.exit_code}{self._killed_by()}",
            f"finished at {self.finished_at}",
        ]
        if self.oom_killed:
            parts.append("OOM killed")
        if self.error:
            parts.append(f"error {self.error!r}")
        return ", ".join(parts)

    def _killed_by(self) -> str:
        if self.exit_code <= 128:
            return ""
        try:
            return f" (killed by {signal.Signals(self.exit_code - 128).name})"
        except ValueError:
            return ""


_RFC3339 = re.compile(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?Z")


def _rfc3339_ns(timestamp: str) -> int | None:
    """docker's UTC timestamp, at its nanosecond resolution; None when it is
    not one."""
    match = _RFC3339.fullmatch(timestamp)
    if not match:
        return None
    seconds = datetime.datetime.strptime(match.group(1), "%Y-%m-%dT%H:%M:%S").replace(tzinfo=datetime.timezone.utc)
    fraction_ns = int((match.group(2) or "0").ljust(9, "0"))
    return int(seconds.timestamp()) * 1_000_000_000 + fraction_ns


def _log_teardown(log_file, message: str) -> None:
    log_file.write(f"[teardown] {message}\n")
    log_file.flush()


def _clock(t_ns: int) -> str:
    return datetime.datetime.fromtimestamp(t_ns / 1e9).strftime("%H:%M:%S.%f")


def _stop_all() -> None:
    for profile in set(ALL_PROFILES):
        subprocess.run(
            [*COMPOSE_CMD, "--profile", profile, "down"],
            capture_output=True,
            text=True,
        )


def _stop_profile(profile: str) -> None:
    subprocess.run(
        [*COMPOSE_CMD, "--profile", profile, "down"],
        capture_output=True,
        text=True,
    )


def _start_log_collection(protocol: Protocol, log_file) -> subprocess.Popen:
    return subprocess.Popen(
        [*COMPOSE_CMD, "--profile", protocol.profile, "logs", "-f", "--no-color", "--timestamps"],
        stdout=log_file,
        stderr=log_file,
    )


def _stop_log_collection(proc: subprocess.Popen, log_file) -> None:
    """Lets `compose logs -f` drain and end on its own, as it does once every
    container it follows has stopped, and terminates it otherwise."""
    try:
        proc.wait(timeout=LOG_DRAIN_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
    log_file.close()


def _start(protocol: Protocol, log_file) -> None:
    inside_docker = os.path.exists("/.dockerenv")
    up_args = ["up", "-d"] if inside_docker else ["up", "--build", "-d"]

    print(f"  Starting {protocol.profile}{'...' if inside_docker else ' (building containers)...'}")
    result = subprocess.run(
        [*COMPOSE_CMD, "--profile", protocol.profile, *up_args],
        stdout=log_file,
        stderr=log_file,
    )
    if result.returncode != 0:
        raise RuntimeError(
            f"Failed to start {protocol.profile}: see {protocol.output_dir}.log"
        )


def _wait_for_container(container: str) -> None:
    print(f"  Waiting for {container}...")
    deadline = time.time() + CONTAINER_READY_TIMEOUT
    while time.time() < deadline:
        result = subprocess.run(
            ["docker", "inspect", "-f", "{{.State.Running}}", container],
            capture_output=True,
            text=True,
        )
        if result.stdout.strip() == "true":
            return
        time.sleep(CONTAINER_POLL_INTERVAL)
    raise TimeoutError(f"Container {container} did not start within {CONTAINER_READY_TIMEOUT}s")


def _wait_for_ready(ready_path: str, timeout_seconds: int = READY_TIMEOUT) -> None:
    print(f"  Waiting for first frame...")
    deadline = time.time() + timeout_seconds
    while time.time() < deadline:
        if os.path.exists(ready_path):
            print(f"  Stream ready!")
            return
        time.sleep(READY_POLL_INTERVAL)
    raise TimeoutError(f"Subscriber did not produce frames within {timeout_seconds}s")


def _is_recovery_test(test_case: TestCase) -> bool:
    return any(
        p.network.loss == "100%" or p.network.disconnect
        for p in test_case.phases
    )


def _read_file(path: str) -> str:
    if not os.path.exists(path):
        return ""
    with open(path) as f:
        return f.read()
