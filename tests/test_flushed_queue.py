"""A publisher that dies in an outage and flushes its queue as it closes.

pinning-verify (2026-10-26), 5.1 and 5.2, moq-ffmpeg: FFmpeg's MoQ publisher
gets EIO 13 s into the outage, exits, and on its way out delivers the 78-80
frames it sent in the cut's first 2.6 s, 9.7 s after the restore. Nothing
else arrives. The Recovery Summary read "Recovered: Yes" with a reconnection
of ~9.7 s, because those frames were sent after the cut and received in
Recovery; and Disconnect read 0 frames lost, because nothing after the run's
last received frame was counted.
"""
import json
import unittest

from tests.test_applied_instant import MS, PROTOCOL_KEY, SECOND, OrchestratorHarness, _planned_instants
from tests.test_recovery_after_eos import FRAME_NS, GOP
from benchmark import report
from benchmark.protocols import PROTOCOLS
from benchmark.test_loader import NetworkCondition, Phase, TestCase

LANE = PROTOCOLS[PROTOCOL_KEY].name
LATENCY_NS = 400_000
LAST_FRESH_BEFORE_CUT_NS = 25 * MS
FLUSHED_SPAN_NS = 2_600 * MS
FLUSH_AFTER_RESTORE_NS = 9_700 * MS

PHASES = [
    Phase("Baseline", NetworkCondition(), 20),
    Phase("Disconnect", NetworkCondition(loss="100%"), 5),
    Phase("Recovery", NetworkCondition(), 20),
]
CASE = TestCase("5.1", "Recovery: silent loss", [PROTOCOL_KEY], PHASES, tracks="video")


def _row(seq: int, t0_ns: int, t1_ns: int) -> str:
    frame_type = "I" if seq % GOP == 0 else "P"
    return f"{t1_ns},{t0_ns},{t1_ns - t0_ns},{seq},{frame_type}\n"


class Instants:
    def __init__(self) -> None:
        (_, self.baseline_ns, _), (_, self.cut_ns, _), (_, self.restore_ns, self.run_end_ns) = \
            _planned_instants(PHASES)
        self.first_t0_ns = self.cut_ns - LAST_FRESH_BEFORE_CUT_NS - 600 * FRAME_NS


class FlushingSession:
    """One session: fresh frames up to 25 ms before the cut, then the frames
    sent in the cut's first 2.6 s, all delivered in a burst 9.7 s after the
    restore, then nothing; or, when it recovers in place, the frames sent
    from the restore on, delivered fresh, until past the run's end."""

    def __init__(self, instants: Instants, recovers_in_place: bool = False) -> None:
        self.instants = instants
        self.flushed_seqs = [
            seq for seq in range(601, 601 + FLUSHED_SPAN_NS // FRAME_NS)
            if self.t0(seq) < instants.cut_ns + FLUSHED_SPAN_NS
        ]
        self.flush_t1_ns = instants.restore_ns + FLUSH_AFTER_RESTORE_NS
        self.resumed_seqs = []
        if recovers_in_place:
            first = next(seq for seq in range(self.flushed_seqs[-1], 10**6) if self.t0(seq) >= instants.restore_ns)
            self.resumed_seqs = [seq for seq in range(first, 10**6) if self.t0(seq) < instants.run_end_ns + SECOND]

    def t0(self, seq: int) -> int:
        return self.instants.first_t0_ns + seq * FRAME_NS

    def csv(self) -> str:
        fresh = "".join(_row(seq, self.t0(seq), self.t0(seq) + LATENCY_NS) for seq in range(601))
        flushed = "".join(_row(seq, self.t0(seq), self.flush_t1_ns + k * MS // 2)
                          for k, seq in enumerate(self.flushed_seqs))
        resumed = "".join(_row(seq, self.t0(seq), self.t0(seq) + LATENCY_NS) for seq in self.resumed_seqs)
        return fresh + flushed + resumed

    def unsent_slots_between(self, start_ns: int, end_ns: int) -> int:
        """The frame slots after the last flushed frame whose t0 falls in
        [start_ns, end_ns), counted on their own clock."""
        last_t0 = self.t0(self.flushed_seqs[-1])
        return sum(1 for k in range(1, 10**5) if start_ns <= last_t0 + k * FRAME_NS < end_ns)


class PublisherThatDiesAndFlushesTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.instants = Instants()
        cls.session = FlushingSession(cls.instants)
        cls.result, _ = OrchestratorHarness(CASE, cls.session.csv()).run()
        results = {PROTOCOL_KEY: cls.result}
        cls.report_json = json.loads(report.to_json(CASE, results))
        cls.markdown = report.to_markdown(CASE, results)

    def test_the_flushed_frames_are_received_in_recovery(self):
        self.assertGreater(self.session.flush_t1_ns, self.instants.restore_ns)
        self.assertEqual(len(self.session.flushed_seqs), 78)
        self.assertEqual(self.result["phases"]["Disconnect"]["sample_count"], 78)

    def test_the_lane_did_not_recover(self):
        recovery = self.report_json["recovery"][LANE]
        self.assertIs(recovery["recovered"], False)
        self.assertIsNone(recovery["reconnection_time_ms"])
        self.assertIsNone(recovery["time_without_video_ms"])
        self.assertIn("| DNR |", next(line for line in self.markdown.splitlines() if line.startswith("| Recovered |")))

    def test_the_time_without_video_is_a_lower_bound_from_the_last_fresh_frame(self):
        last_fresh_t1_ns = self.session.t0(600) + LATENCY_NS
        expected_ms = round((self.instants.run_end_ns - last_fresh_t1_ns) / MS, 2)
        self.assertEqual(self.report_json["recovery"][LANE]["time_without_video_lower_bound_ms"], expected_ms)

    def test_the_frames_after_the_last_received_count_as_lost_in_their_phase(self):
        phases = self.result["phases"]
        expected_disconnect = self.session.unsent_slots_between(self.instants.cut_ns, self.instants.restore_ns)
        expected_recovery = self.session.unsent_slots_between(self.instants.restore_ns, self.instants.run_end_ns)
        # The flush covers the cut's first 2.6 s; the rest of it is lost.
        unsent_cut_ns = self.instants.restore_ns - self.instants.cut_ns - FLUSHED_SPAN_NS
        self.assertAlmostEqual(expected_disconnect, unsent_cut_ns / FRAME_NS, delta=1)
        self.assertEqual(phases["Disconnect"]["frames_lost"], expected_disconnect)
        self.assertEqual(phases["Recovery"]["frames_lost"], expected_recovery)
        self.assertEqual(phases["Baseline"]["frames_lost"], 0)

    def test_the_drops_of_the_phase_after_the_stop_are_unknown(self):
        self.assertIsNone(self.result["phases"]["Recovery"]["video_drop_count"])
        self.assertEqual(self.result["phases"]["Disconnect"]["video_drop_count"], 1)

    def test_the_lost_frames_are_not_between_sessions(self):
        for label in ("Disconnect", "Recovery"):
            with self.subTest(phase=label):
                self.assertEqual(self.result["phases"][label]["frames_missing_between_sessions"], 0)

    def test_the_lost_frames_take_the_session_gop(self):
        disconnect = self.result["phases"]["Disconnect"]
        self.assertEqual(disconnect["frames_lost_i"] + disconnect["frames_lost_p"], disconnect["frames_lost"])
        self.assertIsNotNone(disconnect["frames_lost_i"])

    def test_the_phases_still_add_up(self):
        accounting = self.result["frame_accounting"]
        self.assertTrue(accounting["balanced"])
        self.assertEqual(accounting["lost"]["total"], accounting["lost"]["in_phases"])


class PublisherThatRecoversInPlaceTest(unittest.TestCase):
    """webrtc-ffmpeg in a pilot run: the same session delivers its queue and then
    the frames it sends after the restore. It recovered, and the first frame
    sent after the restore is the recovery."""

    @classmethod
    def setUpClass(cls):
        cls.instants = Instants()
        cls.session = FlushingSession(cls.instants, recovers_in_place=True)
        cls.result, _ = OrchestratorHarness(CASE, cls.session.csv()).run()

    def test_the_lane_recovered_with_the_first_frame_sent_after_the_restore(self):
        recovery = self.result["recovery"]
        first_resumed_t1_ns = self.session.t0(self.session.resumed_seqs[0]) + LATENCY_NS
        self.assertIs(recovery["recovered"], True)
        self.assertAlmostEqual(
            recovery["reconnection_time_ms"], (first_resumed_t1_ns - self.instants.restore_ns) / MS, delta=0.01,
        )

    def test_nothing_is_lost_after_the_last_frame_of_a_lane_that_streams_to_the_end(self):
        accounting = self.result["frame_accounting"]
        missing_in_cut = self.session.resumed_seqs[0] - self.session.flushed_seqs[-1] - 1
        self.assertEqual(accounting["lost"]["total"], missing_in_cut)
        self.assertTrue(accounting["balanced"])


class PublisherThatReconnectsDuringTheCutTest(unittest.TestCase):
    """A publisher that opens a new session before the restore: its first
    frames, sent during the cut, wait and arrive 5 ms after the restore,
    before any frame sent after it. They are the reconnection, although they
    were sent before the restore."""

    NEW_SESSION_AFTER_CUT_NS = 3 * SECOND
    HELD_UNTIL_AFTER_RESTORE_NS = 5 * MS

    @classmethod
    def setUpClass(cls):
        cls.instants = Instants()
        old = "".join(
            _row(seq, cls.instants.first_t0_ns + seq * FRAME_NS, cls.instants.first_t0_ns + seq * FRAME_NS + LATENCY_NS)
            for seq in range(601)
        )
        new_first_t0_ns = cls.instants.cut_ns + cls.NEW_SESSION_AFTER_CUT_NS
        cls.held_t1_ns = cls.instants.restore_ns + cls.HELD_UNTIL_AFTER_RESTORE_NS
        new = "".join(
            _row(seq, t0, cls.held_t1_ns if t0 < cls.instants.restore_ns else t0 + LATENCY_NS)
            for seq in range(10**4)
            for t0 in [new_first_t0_ns + seq * FRAME_NS]
            if t0 < cls.instants.run_end_ns + SECOND
        )
        assert new_first_t0_ns < cls.instants.restore_ns
        cls.result, _ = OrchestratorHarness(CASE, old + new).run()

    def test_the_new_session_first_frame_is_the_recovery(self):
        recovery = self.result["recovery"]
        self.assertIs(recovery["recovered"], True)
        self.assertAlmostEqual(recovery["reconnection_time_ms"], self.HELD_UNTIL_AFTER_RESTORE_NS / MS, delta=0.01)


if __name__ == "__main__":
    unittest.main()
