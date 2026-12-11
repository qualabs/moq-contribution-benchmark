"""The orchestrator anchors every phase on the instant its network change took
effect (applied), not on the host clock before it was requested.

The real network.apply runs against a fake bandwidth.sh: every command takes
COMMAND_CALL_NS of fake time and reports its change COMMAND_LATENCY_NS after it
was requested, so each command of a phase's sequence (reconnect, reset, then
set or disconnect) has a distinct instant, and applied and requested are apart
by a known amount that every metric anchored on the change tells apart.
"""
import contextlib
import io
import json
import os
import pathlib
import subprocess
import tempfile
import types
import unittest
from unittest import mock

from benchmark import network, orchestrator, report, stats
from benchmark.collector import FrameRow
from benchmark.phase_window import PhaseWindow
from benchmark.test_loader import NetworkCondition, Phase, TestCase

MS = 1_000_000
SECOND = 1_000 * MS
START_NS = 1_800_000_000 * SECOND
COMMAND_CALL_NS = 200 * MS
COMMAND_LATENCY_NS = 150 * MS
PROTOCOL_KEY = "moq-obs"


class FakeClock:
    def __init__(self, now_ns: int) -> None:
        self.now_ns = now_ns

    def time_ns(self) -> int:
        return self.now_ns

    def time(self) -> float:
        return self.now_ns / SECOND

    def sleep(self, seconds: float) -> None:
        self.now_ns += int(seconds * SECOND)


TEARDOWN_RESET_ERROR = "tc qdisc del dev eth1 root failed: RTNETLINK answers: Operation not permitted"


class FakeBandwidthSh:
    """Stands in for network._run: answers each bandwidth.sh command like the
    script does, with the instant its change took effect, and models whether
    a disconnect's rules are in place so reconnect reports removing them."""

    def __init__(self, clock: FakeClock, calls: list[str], failing_phase: str | None = None,
                 failing_teardown_reset: bool = False) -> None:
        self._clock = clock
        self._calls = calls
        self._failing_phase = failing_phase
        self._failing_teardown_reset = failing_teardown_reset
        self._disconnected = False
        self.forwarding_restored_ns: list[int] = []

    def __call__(self, *args: str, label: str | None = None) -> subprocess.CompletedProcess:
        command = args[0]
        if label == self._failing_phase:
            raise PhaseFailure(label)
        if label == "teardown":
            self._calls.append(f"bandwidth.sh {command} ({label})")
            if command == "reset" and self._failing_teardown_reset:
                raise network.NetworkCommandError(
                    1, ["bandwidth.sh", command], output="", stderr=TEARDOWN_RESET_ERROR,
                )
        applied_ns = self._clock.now_ns + COMMAND_LATENCY_NS
        self._clock.now_ns += COMMAND_CALL_NS
        stdout = f"APPLIED_NS={applied_ns}\n"
        if command == "reconnect":
            stdout += f"RULES_REMOVED={int(self._disconnected)}\n"
            if self._disconnected:
                self.forwarding_restored_ns.append(applied_ns)
            self._disconnected = False
        elif command == "disconnect":
            self._disconnected = True
        return subprocess.CompletedProcess(["bandwidth.sh", *args], 0, stdout=stdout, stderr="")


def _commands_of(condition: NetworkCondition, previous: NetworkCondition | None) -> tuple[int, int]:
    """(commands network.apply runs, index of the one whose instant it
    returns) for a phase, as test_network.py pins them."""
    if condition.disconnect:
        return 3, 1
    if not network._is_unlimited(condition):
        return 2, 1
    after_a_disconnect = previous is not None and previous.disconnect
    return 2, 0 if after_a_disconnect else 1


class PhaseFailure(RuntimeError):
    pass


def _planned_instants(phases: list[Phase]) -> list[tuple[int, int, int]]:
    """(requested, applied, end) of each phase as the fake clock will produce them."""
    instants, requested_ns, previous = [], START_NS, None
    for phase in phases:
        command_count, defining = _commands_of(phase.network, previous)
        applied_ns = requested_ns + defining * COMMAND_CALL_NS + COMMAND_LATENCY_NS
        end_ns = requested_ns + command_count * COMMAND_CALL_NS + phase.duration_seconds * SECOND
        instants.append((requested_ns, applied_ns, end_ns))
        requested_ns, previous = end_ns, phase.network
    return instants


def _frames(t1_from_ns: int, t1_to_ns: int, latency_ns: int, step_ns: int = 100 * MS) -> list[tuple[int, int]]:
    return [(t1, latency_ns) for t1 in range(t1_from_ns, t1_to_ns, step_ns)]


def _metrics_csv(frames: list[tuple[int, int]]) -> str:
    return "".join(
        f"{t1},{t1 - latency},{latency},{seq},P\n"
        for seq, (t1, latency) in enumerate(sorted(frames))
    )


class FakeIpChange:
    """Switches the IP SWITCH_LATENCY_NS into the call and returns
    SWITCH_RETURN_NS after the switch, like the `docker exec` round trip."""

    def __init__(self, clock: FakeClock) -> None:
        self._clock = clock
        self.switched_ns: list[int] = []

    def simulate_ip_change(self, _container, _new_ip=None) -> int:
        switched_ns = self._clock.now_ns + SWITCH_LATENCY_NS
        self._clock.now_ns = switched_ns + SWITCH_RETURN_NS
        self.switched_ns.append(switched_ns)
        return switched_ns


SWITCH_LATENCY_NS = 10 * MS
SWITCH_RETURN_NS = 70 * MS


class OrchestratorHarness:
    """Runs orchestrator._run_protocol with docker, compose and time replaced."""

    def __init__(self, test_case: TestCase, metrics_csv: str, audio_csv: str = "", **network_faults) -> None:
        self._test_case = test_case
        self._network_faults = network_faults
        self._files = {"metrics.csv": metrics_csv, "audio_metrics.csv": audio_csv}
        self.calls: list[str] = []
        self.ip_change: FakeIpChange | None = None
        self.bandwidth_sh: FakeBandwidthSh | None = None

    def _stop_log_collection(self, _proc, log_file) -> None:
        log_file.close()
        self.calls.append("stop_log_collection")

    def run(self):
        clock = FakeClock(START_NS)
        self.ip_change = FakeIpChange(clock)
        self.bandwidth_sh = FakeBandwidthSh(clock, self.calls, **self._network_faults)
        with tempfile.TemporaryDirectory() as root, \
                contextlib.redirect_stdout(io.StringIO()), \
                mock.patch.dict(os.environ), \
                mock.patch.multiple(
                    orchestrator,
                    PROJECT_ROOT=root,
                    _host_root=root,
                    time=types.SimpleNamespace(time_ns=clock.time_ns, time=clock.time, sleep=clock.sleep),
                    ip_change=self.ip_change,
                    _stop_all=mock.DEFAULT,
                    _start=mock.DEFAULT,
                    _start_log_collection=mock.DEFAULT,
                    _wait_for_container=mock.DEFAULT,
                    _wait_for_ready=mock.DEFAULT,
                    _stop_containers=lambda profile, _log_file: self.calls.append(f"stop_containers({profile})"),
                    _stop_log_collection=self._stop_log_collection,
                    _stop_profile=lambda profile: self.calls.append(f"stop_profile({profile})"),
                    _read_file=lambda path: self._files.get(pathlib.Path(path).name, ""),
                ), \
                mock.patch.object(network, "_run", self.bandwidth_sh):
            run_dir = pathlib.Path(root) / "run"
            return orchestrator._run_protocol(
                orchestrator.PROTOCOLS[PROTOCOL_KEY], self._test_case, run_dir,
            )


def _seq_csv(frames: list[tuple[int, int, int]]) -> str:
    """metrics.csv rows from (frame_seq, t0, latency)."""
    return "".join(f"{t0 + latency},{t0},{latency},{seq},P\n" for seq, t0, latency in frames)


RECOVERY_PHASES = [
    Phase("Baseline", NetworkCondition(), 20),
    Phase("Disconnect", NetworkCondition(disconnect=True), 5),
    Phase("Recovery", NetworkCondition(), 20),
]
RECOVERY_CASE = TestCase("5.2", "Recovery", [PROTOCOL_KEY], RECOVERY_PHASES, tracks="video")


class RecoveryAnchoredOnAppliedTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        _, (disc_req, disc_app, _), (rec_req, rec_app, rec_end) = _planned_instants(RECOVERY_PHASES)
        cls.frame_before_disconnect = disc_req - 100 * MS
        # The network still forwards until the disconnect takes effect.
        cls.frame_while_disconnect_pending = disc_req + 200 * MS
        cls.first_recovery_frame = rec_app + 300 * MS
        frames = (
            _frames(START_NS + SECOND, disc_req, 50 * MS)
            + [(cls.frame_while_disconnect_pending, 50 * MS)]
            + _frames(cls.first_recovery_frame, rec_req + 5 * SECOND, 400 * MS)
            # Only a threshold anchored on requested lets these into steady state.
            + _frames(rec_req + 5 * SECOND, rec_app + 5 * SECOND, 900 * MS)
            + _frames(rec_app + 5 * SECOND, rec_end, 100 * MS)
        )
        harness = OrchestratorHarness(RECOVERY_CASE, _metrics_csv(frames))
        cls.result, cls.windows = harness.run()
        cls.forwarding_restored_ns = harness.bandwidth_sh.forwarding_restored_ns

    def test_recovery_starts_when_the_reconnect_restored_forwarding(self):
        # Not at the reset that follows the reconnect: on GCP that is three
        # docker execs, ~280 ms, later.
        recovery = self.windows[2]
        self.assertEqual(self.forwarding_restored_ns, [recovery.applied_ns])

    def test_phase_windows_carry_requested_and_applied(self):
        planned = _planned_instants(RECOVERY_PHASES)
        actual = [(w.requested_ns, w.applied_ns) for w in self.windows]
        self.assertEqual(actual, [(requested_ns, applied_ns) for requested_ns, applied_ns, _ in planned])
        for window in self.windows:
            self.assertLess(window.requested_ns, window.applied_ns)
        self.assertEqual(
            [w.apply_latency_ns for w in self.windows],
            [applied_ns - requested_ns for requested_ns, applied_ns, _ in planned],
        )

    def test_reconnection_time_is_measured_from_applied(self):
        self.assertEqual(self.result["recovery"]["reconnection_time_ms"], 300.0)

    def test_disconnection_starts_at_the_last_frame_before_applied(self):
        expected_ms = (self.first_recovery_frame - self.frame_while_disconnect_pending) / MS
        self.assertEqual(self.result["recovery"]["disconnection_time_ms"], expected_ms)

    def test_steady_state_starts_five_seconds_after_applied(self):
        self.assertEqual(self.result["recovery"]["post_recovery_latency_ms"]["avg"], 100.0)

    def test_report_json_writes_requested_applied_and_latency(self):
        payload = json.loads(report.to_json(RECOVERY_CASE, {PROTOCOL_KEY: self.result}, {PROTOCOL_KEY: self.windows}))
        for phase_json, (requested_ns, applied_ns, _) in zip(payload["phases"], _planned_instants(RECOVERY_PHASES)):
            with self.subTest(phase=phase_json["label"]):
                self.assertEqual(phase_json["requested_epoch_ms"], requested_ns // MS)
                self.assertEqual(phase_json["applied_epoch_ms"], applied_ns // MS)
                self.assertEqual(phase_json["apply_latency_ms"], (applied_ns - requested_ns) / MS)
                self.assertNotIn("apply_epoch_ms", phase_json)


CAP_PHASES = [
    Phase("Baseline", NetworkCondition(), 5),
    Phase("Capped", NetworkCondition(rate="100kbit"), 10),
]
CAP_CASE = TestCase("7.1", "Track preservation", [PROTOCOL_KEY], CAP_PHASES)


class PhasesTileTheRunTest(unittest.TestCase):
    """A phase used to end when its duration elapsed, so the frames sent
    while the next change was on its way belonged to no phase."""

    @classmethod
    def setUpClass(cls):
        planned = _planned_instants(RECOVERY_PHASES)
        cls.planned = planned
        (_, first_applied_ns, _), _, (_, _, last_end_ns) = planned
        latency_ns = 10 * MS
        cls.before = _frames(START_NS, first_applied_ns + latency_ns, latency_ns)
        cls.during = _frames(first_applied_ns + latency_ns, last_end_ns + latency_ns, latency_ns)
        cls.after = _frames(last_end_ns + latency_ns, last_end_ns + 2 * SECOND, latency_ns)
        harness = OrchestratorHarness(RECOVERY_CASE, _metrics_csv(cls.before + cls.during + cls.after))
        cls.result, cls.windows = harness.run()

    def test_each_phase_ends_at_the_next_phases_applied_instant(self):
        ends = [w.end_ns for w in self.windows]
        next_applied = [applied_ns for _, applied_ns, _ in self.planned[1:]]
        self.assertEqual(ends, next_applied + [self.planned[-1][2]])

    def test_every_frame_sent_during_the_run_is_in_exactly_one_phase(self):
        samples = sum(phase["sample_count"] for phase in self.result["phases"].values())
        self.assertEqual(samples, len(self.during))

    def test_report_json_records_that_the_phases_add_up(self):
        payload = json.loads(report.to_json(RECOVERY_CASE, {PROTOCOL_KEY: self.result}, {PROTOCOL_KEY: self.windows}))
        accounting = payload["frame_accounting"][orchestrator.PROTOCOLS[PROTOCOL_KEY].name]
        self.assertEqual(accounting["received"], {
            "total": len(self.before + self.during + self.after),
            "in_phases": len(self.during),
            "outside_phases": len(self.before + self.after),
            "balanced": True,
        })
        self.assertTrue(accounting["balanced"])


class FrameAccountingDetectsAMiscountTest(unittest.TestCase):
    """The check fails when the phases count a frame twice or not at all."""

    ROWS = [FrameRow(t1_ns=t0 + 1, t0_ns=t0, latency_ns=1, frame_seq=seq) for seq, t0 in enumerate(range(0, 100, 10))]

    def _accounting(self, bounds: list[tuple[int, int]]) -> dict:
        sessions = stats.split_sessions(self.ROWS)
        results = [
            stats.compute([r for r in self.ROWS if start <= r.t0_ns < end], window=stats.FrameWindow(sessions, start, end))
            for start, end in bounds
        ]
        return stats.account_frames(sessions, bounds, results)

    def test_tiling_phases_balance(self):
        self.assertTrue(self._accounting([(0, 50), (50, 100)])["balanced"])

    def test_a_gap_between_phases_does_not_balance(self):
        accounting = self._accounting([(0, 40), (50, 100)])
        self.assertFalse(accounting["balanced"])
        self.assertEqual(accounting["received"]["in_phases"], 9)

    def test_overlapping_phases_do_not_balance(self):
        self.assertFalse(self._accounting([(0, 60), (50, 100)])["balanced"])


class FirstPhaseStartsAtItsAppliedInstantTest(unittest.TestCase):
    """The first phase used to start at ready_ns, before its own change."""

    def test_frames_sent_before_the_first_change_belong_to_no_phase(self):
        (_, baseline_applied_ns, baseline_end_ns), _ = _planned_instants(CAP_PHASES)
        latency_ns = 10 * MS
        # _frames takes t1; the window selects by t0 = t1 - latency.
        before = _frames(START_NS, baseline_applied_ns + latency_ns, latency_ns)
        during = _frames(baseline_applied_ns + latency_ns, baseline_end_ns + latency_ns, latency_ns)
        result, windows = OrchestratorHarness(CAP_CASE, _metrics_csv(before + during)).run()
        self.assertEqual(windows[0].start_ns, baseline_applied_ns)
        self.assertEqual(result["phases"]["Baseline"]["sample_count"], len(during))

    def test_every_window_starts_at_its_applied_instant(self):
        _, windows = OrchestratorHarness(CAP_CASE, "").run()
        self.assertEqual([w.start_ns for w in windows], [w.applied_ns for w in windows])


FRAME_NS = SECOND // 30
IP_PHASES = [
    Phase("Pre-IP-change", NetworkCondition(), 30),
    Phase("Post-IP-change", NetworkCondition(), 30, action="ip_change", new_ip="10.0.1.21"),
]
IP_CASE = TestCase("6.1", "IP switch", [PROTOCOL_KEY], IP_PHASES, tracks="video")


class IpChangeAnchoredOnTheSwitchTest(unittest.TestCase):
    """A pilot run, S5, webrtc-obs r01: the last frame before the outage (936) was
    sent right before the switch, 116 frames never arrived, and the window
    starting on the host clock after the switch exec returned saw a first frame
    1053 and nothing missing."""

    LOST = range(937, 1053)

    @classmethod
    def setUpClass(cls):
        (_, _, pre_end_ns), _ = _planned_instants(IP_PHASES)
        switched_ns = pre_end_ns + 2 * COMMAND_CALL_NS + SWITCH_LATENCY_NS  # reconnect, reset
        first_t0 = switched_ns - 936 * FRAME_NS - 5 * MS
        frames = [
            (seq, first_t0 + seq * FRAME_NS, 40 * MS)
            # The publisher goes on sending past the phase, until the teardown.
            for seq in range(0, 1900) if seq not in cls.LOST
        ]
        cls.switched_ns = switched_ns
        harness = OrchestratorHarness(IP_CASE, _seq_csv(frames))
        cls.result, cls.windows = harness.run()

    def test_the_phase_is_anchored_on_the_switch_instant(self):
        post = self.windows[1]
        self.assertEqual(post.applied_ns, self.switched_ns)
        self.assertEqual(post.start_ns, self.switched_ns)

    def test_frames_lost_after_the_switch_count_in_the_post_phase(self):
        post = self.result["phases"]["Post-IP-change"]
        self.assertEqual(post["frames_lost"], len(self.LOST))
        self.assertEqual(self.result["phases"]["Pre-IP-change"]["frames_lost"], 0)

    def test_the_outage_counts_as_a_video_drop_of_the_post_phase(self):
        post = self.result["phases"]["Post-IP-change"]
        self.assertEqual(post["video_drop_count"], 1)
        self.assertAlmostEqual(post["video_drop_max_ms"], (len(self.LOST) + 1) * FRAME_NS / MS, delta=0.01)
        self.assertEqual(self.result["phases"]["Pre-IP-change"]["video_drop_count"], 0)


class ReportTimingByLaneTest(unittest.TestCase):
    """report.json used to carry one lane's timing per phase."""

    def test_every_lane_has_its_apply_latency(self):
        phase = CAP_PHASES[0]
        latency_ms = {"moq-obs": 460, "moq-ffmpeg": 406}
        windows = {
            key: [PhaseWindow(phase, START_NS, START_NS + ms * MS, START_NS + ms * MS, START_NS + 6 * SECOND)]
            for key, ms in latency_ms.items()
        }
        case = TestCase("7.1", "Two lanes", list(latency_ms), [phase])
        results = {key: {"status": "ok", "phases": {phase.label: {}}} for key in latency_ms}
        phase_json = json.loads(report.to_json(case, results, windows))["phases"][0]
        by_lane = phase_json["timing_by_lane"]
        self.assertEqual(
            {name: t["apply_latency_ms"] for name, t in by_lane.items()},
            {orchestrator.PROTOCOLS[key].name: float(ms) for key, ms in latency_ms.items()},
        )
        self.assertEqual(by_lane["MoQ OBS"]["applied_epoch_ms"], (START_NS + 460 * MS) // MS)
        # The fields #74 added stay where they were, with the first lane's values.
        self.assertEqual(phase_json["apply_latency_ms"], 460.0)
        self.assertEqual(phase_json["requested_epoch_ms"], START_NS // MS)


class TrackDropAnchoredOnAppliedTest(unittest.TestCase):
    def test_track_drop_time_is_measured_from_applied(self):
        _, (_, cap_applied_ns, _) = _planned_instants(CAP_PHASES)
        frames = _frames(cap_applied_ns - 4 * SECOND, cap_applied_ns + 2 * SECOND + 1, 50 * MS)
        audio_csv = f"{START_NS + SECOND},0\n"
        result, _ = OrchestratorHarness(CAP_CASE, _metrics_csv(frames), audio_csv).run()
        self.assertEqual(result["phases"]["Capped"]["track_drop_time_ms"], 2000.0)


class TeardownResetsBeforeStoppingTheProfileTest(unittest.TestCase):
    """`compose down` removes the interceptor, so the teardown reset has to run
    while the profile is still up; the containers are stopped and inspected
    while the logs are still collected, and removed last."""

    PROFILE = orchestrator.PROTOCOLS[PROTOCOL_KEY].profile
    TEARDOWN = [
        "bandwidth.sh reconnect (teardown)", "bandwidth.sh reset (teardown)",
        f"stop_containers({PROFILE})", "stop_log_collection", f"stop_profile({PROFILE})",
    ]

    def test_teardown_reset_runs_before_the_profile_is_stopped(self):
        harness = OrchestratorHarness(CAP_CASE, "")
        harness.run()
        self.assertEqual(harness.calls, self.TEARDOWN)

    def test_a_failing_phase_still_resets_and_stops_logs_and_profile(self):
        harness = OrchestratorHarness(CAP_CASE, "", failing_phase="Capped")
        with self.assertRaises(PhaseFailure):
            harness.run()
        self.assertEqual(harness.calls, self.TEARDOWN)

    def test_a_failed_reset_after_a_failing_phase_keeps_the_phase_error(self):
        harness = OrchestratorHarness(CAP_CASE, "", failing_phase="Capped", failing_teardown_reset=True)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(PhaseFailure):
            harness.run()
        self.assertEqual(harness.calls[-3:], self.TEARDOWN[2:])


class FailedTeardownResetKeepsTheMeasurementsTest(unittest.TestCase):
    """A lane whose phases all ran used to be reported as just an error when
    the teardown reset failed, its CSVs never read."""

    @classmethod
    def setUpClass(cls):
        (_, baseline_applied_ns, _), (_, _, capped_end_ns) = _planned_instants(CAP_PHASES)
        frames = _frames(baseline_applied_ns + 100 * MS, capped_end_ns, 50 * MS)
        cls.harness = OrchestratorHarness(CAP_CASE, _metrics_csv(frames), failing_teardown_reset=True)
        with contextlib.redirect_stderr(io.StringIO()):
            cls.result, cls.windows = cls.harness.run()

    def test_the_lane_keeps_its_phase_metrics(self):
        self.assertEqual(self.result["status"], "ok")
        self.assertEqual(list(self.result["phases"]), [phase.label for phase in CAP_PHASES])
        for label, phase in self.result["phases"].items():
            with self.subTest(phase=label):
                self.assertGreater(phase["sample_count"], 0)

    def test_the_lane_records_the_teardown_error(self):
        self.assertIn(TEARDOWN_RESET_ERROR, self.result["teardown_error"])

    def test_the_logs_and_the_profile_are_still_stopped(self):
        profile = orchestrator.PROTOCOLS[PROTOCOL_KEY].profile
        self.assertEqual(self.harness.calls[-1], f"stop_profile({profile})")

    def test_both_reports_carry_the_teardown_error(self):
        results = {PROTOCOL_KEY: self.result}
        lane = orchestrator.PROTOCOLS[PROTOCOL_KEY].name
        payload = json.loads(report.to_json(CAP_CASE, results, {PROTOCOL_KEY: self.windows}))
        self.assertIn(TEARDOWN_RESET_ERROR, payload["teardown_errors"][lane])
        self.assertIn(lane, payload["csv_dirs"])
        self.assertIn(f"- **{lane}**: ", report.to_markdown(CAP_CASE, results))


if __name__ == "__main__":
    unittest.main()
