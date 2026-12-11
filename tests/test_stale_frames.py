"""A frame a later change held back does not count in its phase's latency.

srt-relisten-verify2, srt-obs-0, 5.1: the demuxer released the last frame
sent before the cut 8.2 s after it, when OBS's next session connected, with a
latency of 8334.51 ms. Its t0 is in Baseline, so it was Baseline's max latency
in a lane whose P50 is 113.68 ms.
"""
import json
import statistics
import unittest

from benchmark import report
from benchmark.test_loader import NetworkCondition, Phase, TestCase
from tests.test_applied_instant import (
    COMMAND_CALL_NS, IP_CASE, IP_PHASES, MS, PROTOCOL_KEY, RECOVERY_CASE, RECOVERY_PHASES, SECOND,
    SWITCH_LATENCY_NS, OrchestratorHarness, _planned_instants, _seq_csv,
)
from tests.test_loss_by_session import FRAME_NS, _session

IN_FLIGHT_NS = 110 * MS


def _srt_latency_ns(t0_ns: int) -> int:
    """95-125 ms, around srt-obs-0's Baseline P50, never reordering frames."""
    return (95 + (t0_ns // FRAME_NS) * 7 % 31) * MS


class FrameReleasedAfterAnOutageTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        (_, base_applied_ns, _), (_, cut_ns, _), (_, rec_applied_ns, rec_end_ns) = _planned_instants(RECOVERY_PHASES)
        a = _session(0, (cut_ns - IN_FLIGHT_NS - base_applied_ns) // FRAME_NS, base_applied_ns,
                     latency_of=_srt_latency_ns)
        stale_seq, stale_t0, _ = a[-1]
        cls.stale_latency_ns = rec_applied_ns + 2 * SECOND - stale_t0
        a[-1] = (stale_seq, stale_t0, cls.stale_latency_ns)
        b_first_t0 = rec_applied_ns + 2 * SECOND
        b = _session(0, (rec_end_ns - b_first_t0) // FRAME_NS, b_first_t0, latency_of=lambda t0: 75 * MS)
        cls.received_in_baseline = len(a)
        cls.ordinary_max_ms = max(latency for _, _, latency in a[:-1]) / MS
        cls.result, _ = OrchestratorHarness(RECOVERY_CASE, _seq_csv(a + b)).run()
        cls.baseline = cls.result["phases"]["Baseline"]

    def test_it_is_left_out_of_the_latency(self):
        self.assertGreater(self.stale_latency_ns, 5 * SECOND)
        self.assertEqual(self.baseline["max_latency_ms"], self.ordinary_max_ms)
        self.assertLess(self.baseline["avg_latency_ms"], 150)

    def test_it_is_counted_as_left_out(self):
        self.assertEqual(self.baseline["stale_frames_excluded"], 1)
        self.assertEqual(self.result["phases"]["Recovery"]["stale_frames_excluded"], 0)
        self.assertIsNone(self.result["phases"]["Disconnect"]["stale_frames_excluded"])

    def test_it_is_still_received(self):
        self.assertEqual(self.baseline["sample_count"], self.received_in_baseline)
        self.assertTrue(self.result["frame_accounting"]["balanced"])

    def test_report_md_shows_the_count_even_when_the_test_does_not_list_it(self):
        listed = TestCase("5.1", "Recovery", [PROTOCOL_KEY], RECOVERY_PHASES, tracks="video",
                          metrics=["p50_latency_ms", "max_latency_ms", "frames_lost"])
        for case in (RECOVERY_CASE, listed):
            with self.subTest(metrics=case.metrics):
                baseline = report.to_markdown(case, {PROTOCOL_KEY: self.result}).split("## Baseline")[1]
                self.assertIn("| Max latency (ms) | %s |" % self.ordinary_max_ms, baseline)
                self.assertIn("| Stale frames left out of latency | 1 |", baseline)

    def test_report_json_carries_the_count(self):
        payload = json.loads(report.to_json(RECOVERY_CASE, {PROTOCOL_KEY: self.result}))
        self.assertEqual(payload["phases"][0]["results"]["MoQ OBS"]["stale_frames_excluded"], 1)


def _switch_ns() -> int:
    """The instant the fake IP switch takes effect (see FakeIpChange)."""
    (_, _, pre_end_ns), _ = _planned_instants(IP_PHASES)
    return pre_end_ns + 2 * COMMAND_CALL_NS + SWITCH_LATENCY_NS


class OrdinaryFramesAcrossAnIpSwitchTest(unittest.TestCase):
    """MoQ migrates on an IP switch: the frames in flight when it took effect
    arrive with their ordinary latency and keep counting in Pre-IP-change."""

    def _assert_none_left_out(self, latency_of) -> None:
        (_, pre_applied_ns, _), (_, _, post_end_ns) = _planned_instants(IP_PHASES)
        switch_ns = _switch_ns()
        frames = _session(0, (post_end_ns - pre_applied_ns) // FRAME_NS, pre_applied_ns, latency_of=latency_of)
        result, windows = OrchestratorHarness(IP_CASE, _seq_csv(frames)).run()
        self.assertEqual(windows[1].applied_ns, switch_ns)
        latencies = [latency for _, t0, latency in frames if t0 < switch_ns]
        crossing = [t0 for _, t0, latency in frames if t0 < switch_ns <= t0 + latency]
        pre = result["phases"]["Pre-IP-change"]
        self.assertGreater(len(crossing), 0)
        self.assertEqual(pre["stale_frames_excluded"], 0)
        self.assertEqual(pre["max_latency_ms"], round(max(latencies) / MS, 2))
        self.assertEqual(pre["avg_latency_ms"], round(statistics.fmean(latencies) / MS, 2))

    def test_a_steady_lane(self):
        self._assert_none_left_out(_srt_latency_ns)

    def test_a_sub_millisecond_lane_with_jitter_at_the_boundary(self):
        switch_ns = _switch_ns()

        def jittery(t0_ns: int) -> int:
            return 30 * MS if switch_ns - 2 * FRAME_NS <= t0_ns < switch_ns else MS // 3

        self._assert_none_left_out(jittery)


LOSS_PHASES = [
    Phase("3% loss", NetworkCondition(loss="3%"), 10),
    Phase("5% loss", NetworkCondition(loss="5%"), 10),
]
LOSS_CASE = TestCase("2.1", "Loss", [PROTOCOL_KEY], LOSS_PHASES, tracks="video")


class FrameHeldAcrossAnImpairmentChangeTest(unittest.TestCase):
    """A pilot run, S2, moq-obs: the frames of 3% loss sent in its last 2 s
    arrived 14-17 s after 5% loss started, with 15.9-16.7 s of latency in a
    session of 0.7 s median. 5% loss does not stop the traffic, so that is
    how the transport took the change, and it stays in the latency."""

    def test_it_is_not_left_out(self):
        (_, first_applied_ns, _), (_, second_applied_ns, last_end_ns) = _planned_instants(LOSS_PHASES)
        held_from_ns = second_applied_ns - 2 * SECOND

        def held(t0_ns: int) -> int:
            return 16 * SECOND if held_from_ns <= t0_ns < second_applied_ns else 700 * MS

        frames = _session(0, (last_end_ns - first_applied_ns) // FRAME_NS, first_applied_ns, latency_of=held)
        result, _ = OrchestratorHarness(LOSS_CASE, _seq_csv(frames)).run()
        first = result["phases"]["3% loss"]
        self.assertEqual(first["stale_frames_excluded"], 0)
        self.assertEqual(first["max_latency_ms"], 16 * SECOND / MS)

if __name__ == "__main__":
    unittest.main()
