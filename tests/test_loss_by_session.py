"""Gap analysis per publisher session, and phases with no samples.

A pilot run, S2, moq-obs r01: OBS reconnected and frame_seq restarted at 0 while
the old sessions kept delivering their queue, so a window held the counters
of several sessions. The range from the lowest to the highest frame_seq gave
1148 "lost" frames and 120 out of order that no session was missing; and from
the 10 % phase on, with no samples, the report said "Frames lost 0".
"""
import json
import unittest

from benchmark import report, stats
from benchmark.collector import FrameRow
from benchmark.test_loader import NetworkCondition, Phase, TestCase
from tests.test_applied_instant import (
    MS, PROTOCOL_KEY, SECOND, START_NS, OrchestratorHarness, _planned_instants, _seq_csv,
)

FRAME_NS = SECOND // 30
LATENCY_NS = 40 * MS

LOSS_PHASES = [
    Phase("baseline", NetworkCondition(delay="30ms"), 5),
    Phase("3% loss", NetworkCondition(delay="30ms", loss="3%"), 20),
]
LOSS_CASE = TestCase("2.1", "Loss", [PROTOCOL_KEY], LOSS_PHASES, tracks="video")


def _session(first_seq: int, last_seq: int, first_t0_ns: int, latency_of=lambda t0: LATENCY_NS,
             lost=()) -> list[tuple[int, int, int]]:
    return [
        (seq, first_t0_ns + seq * FRAME_NS, latency_of(first_t0_ns + seq * FRAME_NS))
        for seq in range(first_seq, last_seq + 1) if seq not in lost
    ]


class ReconnectingPublisherTest(unittest.TestCase):
    """Session A runs from the start and, from START+10 s, delivers later and
    later (up to 20 s late); OBS opens session B at START+16.5 s, with
    frame_seq from 0, and B loses frames 100-109 for real."""

    B_LOST = range(100, 110)

    @classmethod
    def setUpClass(cls):
        a_first_t0 = START_NS + 600 * MS
        a_last_seq = (16 * SECOND - 600 * MS) // FRAME_NS
        late_from = START_NS + 10 * SECOND

        def a_latency(t0):
            return LATENCY_NS + max(0, t0 - late_from) * 20 // 6

        b_first_t0 = START_NS + 16_500 * MS
        b_last_seq = (26 * SECOND - 16_500 * MS) // FRAME_NS
        frames = (
            _session(0, a_last_seq, a_first_t0, a_latency)
            + _session(0, b_last_seq, b_first_t0, lost=cls.B_LOST)
        )
        a_last_t0 = a_first_t0 + a_last_seq * FRAME_NS
        cls.switch_gap_frames = round((b_first_t0 - a_last_t0) / FRAME_NS) - 1
        cls.result, _ = OrchestratorHarness(LOSS_CASE, _seq_csv(frames)).run()
        cls.loss = cls.result["phases"]["3% loss"]

    def test_lost_are_the_frames_a_session_misses_and_the_gap_between_sessions(self):
        self.assertGreater(self.switch_gap_frames, 0)
        self.assertEqual(self.loss["frames_lost"], len(self.B_LOST) + self.switch_gap_frames)

    def test_a_late_old_session_is_not_out_of_order(self):
        self.assertEqual(self.loss["frames_out_of_order"], 0)

    def test_a_switch_while_the_old_session_still_delivers_is_no_drop(self):
        self.assertEqual(self.loss["video_drop_count"], 0)

    def test_the_reconnection_is_reported(self):
        self.assertEqual(self.loss["sessions_started"], 1)
        self.assertEqual(self.result["phases"]["baseline"]["sessions_started"], 0)


class SessionSwitchInsideAPhaseTest(unittest.TestCase):
    """OBS gives up on session A in the middle of the loss phase and, 2 s of
    reconnection wait and 15 s of outage later, opens session B: the viewer
    sees no frame for that long, which used to report no drop at all, while
    the same outage inside one session reported one."""

    OUTAGE_NS = 15 * SECOND

    @classmethod
    def setUpClass(cls):
        long_phases = [
            Phase("baseline", NetworkCondition(delay="30ms"), 5),
            Phase("3% loss", NetworkCondition(delay="30ms", loss="3%"), 40),
        ]
        cls.case = TestCase("2.1", "Loss", [PROTOCOL_KEY], long_phases, tracks="video")
        (_, base_applied_ns, _), (_, loss_applied_ns, loss_end_ns) = _planned_instants(long_phases)
        a_last_seq = (loss_applied_ns + 5 * SECOND - base_applied_ns) // FRAME_NS
        cls.a = _session(0, a_last_seq, base_applied_ns)
        b_first_t0 = cls.a[-1][1] + cls.OUTAGE_NS
        cls.b = _session(0, (loss_end_ns - b_first_t0) // FRAME_NS, b_first_t0)
        cls.result, _ = OrchestratorHarness(cls.case, _seq_csv(cls.a + cls.b)).run()
        cls.loss = cls.result["phases"]["3% loss"]

    def test_the_switch_is_one_drop_of_the_phase(self):
        self.assertEqual(self.loss["video_drop_count"], 1)
        self.assertEqual(self.loss["video_drop_max_ms"], self.OUTAGE_NS / MS)
        self.assertEqual(self.result["phases"]["baseline"]["video_drop_count"], 0)

    def test_the_loss_is_the_gap_and_says_so(self):
        expected = round(self.OUTAGE_NS / FRAME_NS) - 1
        self.assertEqual(self.loss["frames_lost"], expected)
        self.assertEqual(self.loss["frames_missing_between_sessions"], expected)
        self.assertEqual(self.loss["session_gap_ms"], self.OUTAGE_NS / MS)

    def test_it_is_still_a_reconnection(self):
        self.assertEqual(self.loss["sessions_started"], 1)


def _row(seq: int, t0_ns: int, t1_ns: int | None = None) -> FrameRow:
    t1_ns = t0_ns + LATENCY_NS if t1_ns is None else t1_ns
    return FrameRow(t1_ns=t1_ns, t0_ns=t0_ns, latency_ns=t1_ns - t0_ns, frame_seq=seq)


class SplitSessionsTest(unittest.TestCase):
    def test_a_frame_seq_that_does_not_grow_in_t0_order_opens_a_session(self):
        rows = [_row(0, 0), _row(1, 10), _row(0, 20), _row(1, 30), _row(1, 40)]
        sessions = stats.split_sessions(rows)
        self.assertEqual([[r.t0_ns for r in s] for s in sessions], [[0, 10], [20, 30], [40]])

    def test_a_repeated_frame_stays_in_its_session(self):
        rows = [_row(0, 0), _row(1, 10), _row(1, 10, t1_ns=99), _row(2, 20)]
        self.assertEqual(len(stats.split_sessions(rows)), 1)

    def test_late_arrival_does_not_interleave_sessions(self):
        old_late = [_row(seq, seq * 10, t1_ns=1_000 + seq) for seq in range(5)]
        new = [_row(seq, 100 + seq * 10) for seq in range(5)]
        sessions = stats.split_sessions(new + old_late)
        self.assertEqual([[r.frame_seq for r in s] for s in sessions], [list(range(5))] * 2)


class SessionsByTheirT0OriginTest(unittest.TestCase):
    """split_sessions used to open a session whenever frame_seq did not grow
    in t0 order, which invents sessions when two overlap in t0 and merges
    them when the new one's first received seq is above the old one's last."""

    def _split(self, frames: list[tuple[int, int, int]]) -> list[list[FrameRow]]:
        rows = [FrameRow(t1_ns=t0 + latency, t0_ns=t0, latency_ns=latency, frame_seq=seq)
                for seq, t0, latency in frames]
        return stats.split_sessions(rows)

    def test_two_sessions_that_overlap_in_t0_stay_two(self):
        # B starts 5 frames before A's last one, both arriving interleaved.
        a = _session(0, 599, START_NS)
        b = _session(0, 599, START_NS + 595 * FRAME_NS + FRAME_NS // 2)
        sessions = self._split(a + b)
        self.assertEqual([(s[0].frame_seq, s[-1].frame_seq, len(s)) for s in sessions], [(0, 599, 600)] * 2)
        loss = stats.compute(sorted(sessions[0] + sessions[1], key=lambda r: r.frame_seq),
                             window=stats.FrameWindow(sessions, float("-inf"), float("inf")))
        self.assertEqual(loss["frames_lost"], 0)

    def test_a_new_session_received_from_a_later_seq_is_not_the_old_one(self):
        # A ends at seq 40; B, opened 2 s later, is first received at seq 60
        # (a subscription that starts at the next group).
        a = _session(0, 40, START_NS)
        b_first_t0 = START_NS + 40 * FRAME_NS + 2 * SECOND
        b = _session(60, 200, b_first_t0)
        sessions = self._split(a + b)
        self.assertEqual([(s[0].frame_seq, s[-1].frame_seq) for s in sessions], [(0, 40), (60, 200)])
        window = stats.FrameWindow(sessions, float("-inf"), float("inf"))
        # Only the frames between the sessions are lost, none inside them.
        between = round((b[0][1] - a[-1][1]) / FRAME_NS) - 1
        self.assertEqual(stats.compute(sessions[0] + sessions[1], window=window)["frames_lost"], between)

    def test_a_burst_of_early_frames_stays_in_its_session(self):
        # FFmpeg at every loop of the source clip: frames 289-298 come out up
        # to 316 ms ahead of the rate, and 299 is back on it.
        frames = [
            (seq, START_NS + seq * FRAME_NS - (31_500_000 * (seq - 288) if 289 <= seq <= 298 else 0), LATENCY_NS)
            for seq in range(0, 600)
        ]
        self.assertEqual(len(self._split(frames)), 1)

    def test_the_pause_after_a_long_burst_stays_in_its_session(self):
        # FFmpeg's longer bursts: frames 281-298 come out 2 ms apart, up to
        # 564 ms ahead of the rate, and 299 is back on it, 597 ms after 298.
        def t0(seq: int) -> int:
            ahead = (seq - 280) * (FRAME_NS - 2_000_000) if 281 <= seq <= 298 else 0
            return START_NS + seq * FRAME_NS - ahead
        frames = [(seq, t0(seq), LATENCY_NS) for seq in range(0, 600)]
        self.assertEqual(len(self._split(frames)), 1)


NO_DATA_PHASES = [
    Phase("baseline", NetworkCondition(delay="30ms"), 5),
    Phase("10% loss", NetworkCondition(delay="30ms", loss="10%"), 10),
]
NO_DATA_CASE = TestCase("2.2", "Dead lane", [PROTOCOL_KEY], NO_DATA_PHASES, tracks="video")


class PhaseWithoutSamplesTest(unittest.TestCase):
    """The publisher died in the baseline: nothing was received afterwards,
    so the viewer got none of the frames the run's later phase was meant to
    show, so they count as lost."""

    @classmethod
    def setUpClass(cls):
        (_, baseline_applied_ns, baseline_end_ns), (_, cls.dead_applied_ns, cls.run_end_ns) = \
            _planned_instants(NO_DATA_PHASES)
        cls.last_seq = (baseline_end_ns - baseline_applied_ns) // FRAME_NS
        cls.last_t0_ns = baseline_applied_ns + cls.last_seq * FRAME_NS
        frames = _session(0, cls.last_seq, baseline_applied_ns)
        cls.result, _ = OrchestratorHarness(NO_DATA_CASE, _seq_csv(frames)).run()
        cls.dead = cls.result["phases"]["10% loss"]

    def test_the_phase_says_it_has_no_data(self):
        self.assertTrue(self.dead["no_data"])
        self.assertFalse(self.result["phases"]["baseline"]["no_data"])
        self.assertEqual(self.dead["sample_count"], 0)

    def test_the_frames_it_was_meant_to_show_count_as_lost(self):
        expected = sum(
            1 for k in range(1, 10**4)
            if self.dead_applied_ns <= self.last_t0_ns + k * FRAME_NS < self.run_end_ns
        )
        self.assertGreater(expected, 290)
        self.assertEqual(self.dead["frames_lost"], expected)
        self.assertEqual(self.dead["frames_missing_between_sessions"], 0)
        self.assertTrue(self.result["frame_accounting"]["balanced"])

    def test_latency_order_and_drops_are_unknown_not_zero(self):
        # The stream stopped for good: no frame after the stop ends a drop.
        for key in ("p50_latency_ms", "frames_out_of_order", "time_to_first_frame_ms", "video_drop_count"):
            with self.subTest(key=key):
                self.assertIsNone(self.dead[key])

    def test_report_md_says_no_data_and_the_loss(self):
        markdown = report.to_markdown(NO_DATA_CASE, {PROTOCOL_KEY: self.result})
        dead_section = markdown.split("## 10% loss")[1]
        self.assertIn(f"| Frames lost | {self.dead['frames_lost']} |", dead_section)
        self.assertIn("| P-50 latency (ms) | no data |", dead_section)
        self.assertIn("| Video samples | 0 |", dead_section)

    def test_report_json_carries_the_flag_and_nulls(self):
        payload = json.loads(report.to_json(NO_DATA_CASE, {PROTOCOL_KEY: self.result}))
        dead_json = payload["phases"][1]["results"]["MoQ OBS"]
        self.assertIs(dead_json["no_data"], True)
        self.assertIsNone(dead_json["p50_latency_ms"])
        self.assertEqual(dead_json["frames_lost"], self.dead["frames_lost"])


class LaneThatDeliveredNothingTest(unittest.TestCase):
    """No frame was received at all: there is no session to tell what the
    publisher would have sent, so loss and drops are unknown, not zero."""

    @classmethod
    def setUpClass(cls):
        cls.result, _ = OrchestratorHarness(NO_DATA_CASE, "").run()

    def test_loss_and_drops_are_unknown_not_zero(self):
        for label in ("baseline", "10% loss"):
            for key in ("frames_lost", "frames_lost_i", "frames_lost_p", "frames_out_of_order", "video_drop_count"):
                with self.subTest(phase=label, key=key):
                    self.assertIsNone(self.result["phases"][label][key])

    def test_report_md_says_no_data(self):
        markdown = report.to_markdown(NO_DATA_CASE, {PROTOCOL_KEY: self.result})
        dead_section = markdown.split("## 10% loss")[1]
        self.assertIn("| Frames lost | no data |", dead_section)


OUTAGE_PHASES = [
    Phase("Baseline", NetworkCondition(), 5),
    Phase("Outage", NetworkCondition(disconnect=True), 5),
    Phase("Recovery", NetworkCondition(), 10),
]
OUTAGE_CASE = TestCase("5.3", "Outage", [PROTOCOL_KEY], OUTAGE_PHASES, tracks="video")


class OutageInsideOneSessionTest(unittest.TestCase):
    """No samples in Outage, but the same session delivers on both sides of
    it, so the frames sent in it are known to be lost."""

    def test_the_frames_sent_in_the_outage_are_lost(self):
        (_, base_applied_ns, _), (_, out_applied_ns, out_end_ns), (_, rec_applied_ns, rec_end_ns) = (
            _planned_instants(OUTAGE_PHASES)
        )
        first_t0 = base_applied_ns
        last_seq = (rec_end_ns - first_t0) // FRAME_NS
        silent = range((out_applied_ns - first_t0) // FRAME_NS + 1, (rec_applied_ns - first_t0) // FRAME_NS + 1)
        frames = _session(0, last_seq, first_t0, lost=set(silent))
        result, _ = OrchestratorHarness(OUTAGE_CASE, _seq_csv(frames)).run()
        outage = result["phases"]["Outage"]
        self.assertTrue(outage["no_data"])
        # Outage ends at Recovery's applied instant, not at the end of its
        # duration: the frames sent while the restore was on its way are its.
        expected = sum(
            1 for seq in silent if out_applied_ns <= first_t0 + seq * FRAME_NS < rec_applied_ns
        )
        self.assertGreater(rec_applied_ns, out_end_ns)
        self.assertEqual(expected, len(silent))
        self.assertEqual(outage["frames_lost"], expected)
        self.assertEqual(outage["video_drop_count"], 1)


if __name__ == "__main__":
    unittest.main()
