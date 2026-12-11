"""A video drop counts in the phase where it became a drop, by arrival.

srt-relisten-verify2, srt-obs-0: the last frame that got through before each
cut arrived 13-30 ms before the cut took effect, and OBS's frames sent in the
last ~110 ms before it were in flight and never arrived. The drop used to count
in the phase holding the t0 of the first frame that did not arrive, so the
whole 7.2-8.2 s outage was a drop of Baseline (or Pre-IP-change) and
Disconnect reported none.
"""
import unittest

from tests.test_applied_instant import (
    MS, PROTOCOL_KEY, RECOVERY_CASE, RECOVERY_PHASES, OrchestratorHarness, _planned_instants, _seq_csv,
)
from tests.test_loss_by_session import FRAME_NS, _session

LATENCY_NS = 90 * MS
# OBS sent its last frames this long before the cut; they were in flight.
IN_FLIGHT_NS = 110 * MS


def _instants():
    (_, base_applied_ns, _), (_, cut_ns, _), (_, rec_applied_ns, rec_end_ns) = _planned_instants(RECOVERY_PHASES)
    return base_applied_ns, cut_ns, rec_applied_ns, rec_end_ns


def _until(first_t0_ns: int, last_t0_ns: int) -> int:
    return (last_t0_ns - first_t0_ns) // FRAME_NS


class OutageWithASessionSwitchTest(unittest.TestCase):
    """The publisher's session ends at the cut and a new one starts 2 s after
    the network comes back; the last frame received arrives 20 ms before the
    cut took effect."""

    @classmethod
    def setUpClass(cls):
        base_applied_ns, cut_ns, rec_applied_ns, rec_end_ns = _instants()
        a = _session(0, _until(base_applied_ns, cut_ns - IN_FLIGHT_NS), base_applied_ns,
                     latency_of=lambda t0: LATENCY_NS)
        b_first_t0 = rec_applied_ns + 2_000 * MS
        b = _session(0, _until(b_first_t0, rec_end_ns), b_first_t0, latency_of=lambda t0: LATENCY_NS)
        cls.last_arrival_before_cut_ns = cut_ns - (a[-1][1] + LATENCY_NS)
        cls.gap_ms = ((b_first_t0 + LATENCY_NS) - (a[-1][1] + LATENCY_NS)) / MS
        cls.result, _ = OrchestratorHarness(RECOVERY_CASE, _seq_csv(a + b)).run()

    def test_the_last_frame_arrived_before_the_cut(self):
        self.assertGreater(self.last_arrival_before_cut_ns, 0)

    def test_the_drop_counts_in_disconnect(self):
        disconnect = self.result["phases"]["Disconnect"]
        self.assertEqual(disconnect["video_drop_count"], 1)
        self.assertAlmostEqual(disconnect["video_drop_max_ms"], self.gap_ms, delta=0.01)

    def test_baseline_and_recovery_have_no_drop(self):
        self.assertEqual(self.result["phases"]["Baseline"]["video_drop_count"], 0)
        self.assertEqual(self.result["phases"]["Recovery"]["video_drop_count"], 0)


class OutageInsideOneSessionTest(unittest.TestCase):
    """The same outage, with the session going on after it (MoQ, WebRTC)."""

    @classmethod
    def setUpClass(cls):
        base_applied_ns, cut_ns, rec_applied_ns, rec_end_ns = _instants()
        last_seq = _until(base_applied_ns, rec_end_ns)
        silent = {
            seq for seq in range(last_seq + 1)
            if cut_ns - IN_FLIGHT_NS < base_applied_ns + seq * FRAME_NS < rec_applied_ns
        }
        frames = _session(0, last_seq, base_applied_ns, latency_of=lambda t0: LATENCY_NS, lost=silent)
        cls.in_flight = sum(1 for seq in silent if base_applied_ns + seq * FRAME_NS < cut_ns)
        cls.result, _ = OrchestratorHarness(RECOVERY_CASE, _seq_csv(frames)).run()

    def test_the_drop_counts_in_disconnect(self):
        self.assertEqual(self.result["phases"]["Disconnect"]["video_drop_count"], 1)
        self.assertEqual(self.result["phases"]["Baseline"]["video_drop_count"], 0)

    def test_the_frames_lost_still_count_by_t0(self):
        # The in-flight frames were sent in Baseline and count there.
        self.assertGreater(self.in_flight, 0)
        self.assertEqual(self.result["phases"]["Baseline"]["frames_lost"], self.in_flight)
        self.assertTrue(self.result["frame_accounting"]["balanced"])


class DropInsideAPhaseTest(unittest.TestCase):
    """A stall in the middle of Baseline stays in Baseline."""

    def test_it_counts_in_its_own_phase(self):
        base_applied_ns, cut_ns, _, _ = _instants()
        lost = set(range(240, 261))
        frames = _session(0, _until(base_applied_ns, cut_ns - IN_FLIGHT_NS), base_applied_ns,
                          latency_of=lambda t0: LATENCY_NS, lost=lost)
        result, _ = OrchestratorHarness(RECOVERY_CASE, _seq_csv(frames)).run()
        baseline = result["phases"]["Baseline"]
        self.assertEqual(baseline["video_drop_count"], 1)
        self.assertAlmostEqual(baseline["video_drop_max_ms"], (len(lost) + 1) * FRAME_NS / MS, delta=0.01)

if __name__ == "__main__":
    unittest.main()
