"""Time without video around an outage, in report.json and report.md.

The report gives the time without video in ms next to the frames lost. The
Recovery Summary had it for a disconnect (disconnection_time_ms) but left it
empty for a lane that never came back, and the IP switch of suite 6 had none:
in one verification run srt-obs-0 went 7.27 s without video after the switch
and the report did not say so.
"""
import json
import unittest

from tests.test_applied_instant import (
    COMMAND_CALL_NS, MS, PROTOCOL_KEY, SWITCH_LATENCY_NS, OrchestratorHarness, _planned_instants,
)
from tests.test_recovery_after_eos import (
    FRAME_NS, IP_CASE, IP_PHASES, LATENCY_NS, SILENT_CASE, EosSession, SilentCutInstants, _new_session,
)
from benchmark import report
from benchmark.protocols import PROTOCOLS

LANE = PROTOCOLS[PROTOCOL_KEY].name
SESSION_GAP_NS = 7_260 * MS


class IpSwitchInstants:
    def __init__(self) -> None:
        (_, self.pre_applied_ns, pre_end_ns), (_, _, self.post_end_ns) = _planned_instants(IP_PHASES)
        # The phase's reconnect and reset, then FakeIpChange switches 10 ms
        # into its call, like the real exec.
        self.switched_ns = pre_end_ns + 2 * COMMAND_CALL_NS + SWITCH_LATENCY_NS


def _reports(test_case, result) -> tuple[dict, str]:
    results = {PROTOCOL_KEY: result}
    return json.loads(report.to_json(test_case, results)), report.to_markdown(test_case, results)


def _md_row(markdown: str, label: str) -> str:
    return next(line for line in markdown.splitlines() if line.startswith(f"| {label} |"))


class IpSwitchWithANewSessionTest(unittest.TestCase):
    """srt-obs-0 in srt-relisten-verify: the switch ends OBS's session, the
    receiver releases the last frame it held on EOS, and OBS comes back with
    frame_seq 0 7.26 s after its last frame."""

    @classmethod
    def setUpClass(cls):
        instants = IpSwitchInstants()
        cls.old = EosSession(instants.pre_applied_ns, instants.switched_ns)
        cls.new_first_t0_ns = cls.old.last_t0_ns + SESSION_GAP_NS
        csv = cls.old.csv() + _new_session(cls.new_first_t0_ns, instants.post_end_ns - LATENCY_NS)
        result, _ = OrchestratorHarness(IP_CASE, csv).run()
        cls.json, cls.markdown = _reports(IP_CASE, result)

    def test_the_time_without_video_runs_to_the_new_session_first_frame(self):
        # The frame released on EOS was sent before the switch: it neither
        # ends nor shortens the time without video.
        expected_ms = (self.new_first_t0_ns + LATENCY_NS - self.old.last_t1_seen_before_cut_ns) / MS
        [outage] = self.json["ip_changes"][LANE]
        self.assertEqual(outage["phase"], "Post-IP-change")
        self.assertIs(outage["recovered"], True)
        self.assertAlmostEqual(outage["time_without_video_ms"], expected_ms, delta=0.01)
        self.assertIsNone(outage["time_without_video_lower_bound_ms"])
        self.assertIn(f"| {round(expected_ms, 2)} |",
                      _md_row(self.markdown, "Time without video (ms), Post-IP-change"))


class FramesInFlightAtTheEventTest(unittest.TestCase):
    """A continuous 30 fps stream with no loss and no stall through an IP
    switch: the frames in flight at the switch were seen, so the time without
    video is one frame interval whatever the lane's latency. It used to start
    at the last frame received before the switch, one latency earlier."""

    def test_the_time_without_video_does_not_grow_with_the_latency(self):
        instants = IpSwitchInstants()
        first_t0_ns = instants.pre_applied_ns
        count = (instants.post_end_ns - first_t0_ns) // FRAME_NS - 10
        for latency_ms in (0, 40, 120, 200):
            with self.subTest(latency_ms=latency_ms):
                latency_ns = latency_ms * MS
                csv = "".join(
                    f"{first_t0_ns + seq * FRAME_NS + latency_ns},{first_t0_ns + seq * FRAME_NS},{latency_ns},{seq},P\n"
                    for seq in range(count)
                )
                result, _ = OrchestratorHarness(IP_CASE, csv).run()
                [outage] = result["ip_changes"]
                self.assertAlmostEqual(outage["time_without_video_ms"], FRAME_NS / MS, delta=0.01)


class IpSwitchTheLaneDoesNotSurviveTest(unittest.TestCase):
    """webrtc-ffmpeg, rtmp-* and srt-ffmpeg-0 in suite 6: no frame sent after
    the switch arrives before the phase ends."""

    @classmethod
    def setUpClass(cls):
        cls.instants = IpSwitchInstants()
        cls.old = EosSession(cls.instants.pre_applied_ns, cls.instants.switched_ns)
        result, windows = OrchestratorHarness(IP_CASE, cls.old.csv()).run()
        # The switch's exec round trip moves the phase's end past the plan.
        cls.post_end_ns = windows[1].end_ns
        cls.json, cls.markdown = _reports(IP_CASE, result)

    def test_only_a_lower_bound_up_to_the_phase_end_is_reported(self):
        expected_ms = round((self.post_end_ns - self.old.last_t1_seen_before_cut_ns) / MS, 2)
        [outage] = self.json["ip_changes"][LANE]
        self.assertIs(outage["recovered"], False)
        self.assertIsNone(outage["time_without_video_ms"])
        self.assertEqual(outage["time_without_video_lower_bound_ms"], expected_ms)
        self.assertIn(f"| >= {expected_ms} ms (no recovery in window) |",
                      _md_row(self.markdown, "Time without video (ms), Post-IP-change"))
        self.assertIn("| DNR |", _md_row(self.markdown, "Recovered, Post-IP-change"))


class DisconnectTheLaneDoesNotRecoverTest(unittest.TestCase):
    """srt-ffmpeg-0 in S4: FFmpeg exits with the session."""

    def test_only_a_lower_bound_up_to_the_recovery_phase_end_is_reported(self):
        instants = SilentCutInstants()
        session = EosSession(instants.baseline_applied_ns, instants.cut_ns)
        result, _ = OrchestratorHarness(SILENT_CASE, session.csv()).run()
        report_json, markdown = _reports(SILENT_CASE, result)
        recovery = report_json["recovery"][LANE]
        expected_ms = round((instants.recovery_end_ns - session.last_t1_seen_before_cut_ns) / MS, 2)
        self.assertIsNone(recovery["disconnection_time_ms"])
        self.assertIsNone(recovery["time_without_video_ms"])
        self.assertEqual(recovery["time_without_video_lower_bound_ms"], expected_ms)
        self.assertIn(f"| >= {expected_ms} ms (no recovery in window) |",
                      _md_row(markdown, "Time without video (ms)"))
        self.assertIn("| N/A |", _md_row(markdown, "Disconnection time (ms)"))


class DisconnectTheLaneRecoversTest(unittest.TestCase):
    """srt-obs-0 in S4: OBS's new session arrives 2.1 s after the EOS."""

    def test_the_time_without_video_is_the_unchanged_disconnection_time(self):
        instants = SilentCutInstants()
        old = EosSession(instants.baseline_applied_ns, instants.cut_ns)
        new_first_t0_ns = old.eos_t1_ns + 2_100 * MS
        csv = old.csv() + _new_session(new_first_t0_ns, instants.recovery_end_ns - LATENCY_NS)
        result, _ = OrchestratorHarness(SILENT_CASE, csv).run()
        report_json, markdown = _reports(SILENT_CASE, result)
        recovery = report_json["recovery"][LANE]
        expected_ms = round((new_first_t0_ns + LATENCY_NS - old.last_t1_seen_before_cut_ns) / MS, 2)
        self.assertEqual(recovery["disconnection_time_ms"], expected_ms)
        self.assertEqual(recovery["time_without_video_ms"], expected_ms)
        self.assertIsNone(recovery["time_without_video_lower_bound_ms"])
        self.assertIn(f"| {expected_ms} |", _md_row(markdown, "Time without video (ms)"))
        self.assertIn(f"| {expected_ms} |", _md_row(markdown, "Disconnection time (ms)"))


class ReportRenderingTest(unittest.TestCase):
    def test_two_ip_change_phases_with_one_label_get_a_row_each(self):
        outages = [
            {"phase": "Switch", "recovered": True, "time_without_video_ms": 240.0, "time_without_video_lower_bound_ms": None},
            {"phase": "Switch", "recovered": False, "time_without_video_ms": None, "time_without_video_lower_bound_ms": 9000.0},
        ]
        rows = report._render_ip_change_table([PROTOCOL_KEY], {PROTOCOL_KEY: {"ip_changes": outages}})
        times = [row for row in rows if row.startswith("| Time without video (ms), Switch |")]
        self.assertEqual(times, [
            "| Time without video (ms), Switch | 240.0 |",
            "| Time without video (ms), Switch | >= 9000.0 ms (no recovery in window) |",
        ])

    def test_several_disconnect_cycles_render_their_average(self):
        aggregated = {
            "cycle_count": 2, "recovery_success_count": 1,
            "time_without_video_ms": {"avg": 7250.0, "min": 7250.0, "max": 7250.0, "p50": None, "p95": None},
        }
        self.assertEqual(report._render_time_without_video(aggregated), "avg 7250.0, 1 of 2 cycles DNR")


if __name__ == "__main__":
    unittest.main()
