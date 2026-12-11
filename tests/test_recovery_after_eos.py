"""Recovery and loss of a lane whose receiver ends the session with EOS.

srt-relisten-verify (2026-10-23), S4 and S5: when libsrt drops the peer, about
5.1 s after the cut, the SRT receiver's tsdemux releases the PES it was
holding, a frame sent before the cut. The Recovery Summary took that frame as
the recovery when it arrived after the restore: srt-ffmpeg-0, whose publisher
exits and never comes back, read "Recovered: Yes"; srt-obs-0 read a
reconnection of 13-19 ms and 2 attempts, when OBS's new session arrived
2.1 s later. OBS restarts frame_seq at 0 with each session, and the ~154
frames it sent during the cut, which never arrived, counted as 0 lost.
"""
import unittest

from tests.test_applied_instant import (
    COMMAND_CALL_NS, MS, PROTOCOL_KEY, SECOND, SWITCH_LATENCY_NS, OrchestratorHarness, _planned_instants,
)
from benchmark.test_loader import NetworkCondition, Phase, TestCase

FRAME_NS = SECOND // 30
LATENCY_NS = 80 * MS
GOP = 60
EOS_AFTER_CUT_NS = 5_090 * MS
STALE_LATENCY_NS = 5_190 * MS
OBS_RECONNECT_NS = 2_100 * MS
# A publisher that streams to the end goes on sending after the last phase,
# until the teardown stops it.
TEARDOWN_NS = SECOND

SILENT_PHASES = [
    Phase("Baseline", NetworkCondition(), 20),
    Phase("Disconnect", NetworkCondition(loss="100%"), 4),
    Phase("Recovery", NetworkCondition(), 20),
]
SILENT_CASE = TestCase("5.1", "Recovery: silent loss", [PROTOCOL_KEY], SILENT_PHASES, tracks="video")

IP_PHASES = [
    Phase("Pre-IP-change", NetworkCondition(), 30),
    Phase("Post-IP-change", NetworkCondition(), 30, action="ip_change", new_ip="10.0.1.21"),
]
IP_CASE = TestCase("6", "IP switch", [PROTOCOL_KEY], IP_PHASES, tracks="video")


def _frame(seq: int, t0_ns: int, latency_ns: int = LATENCY_NS) -> str:
    frame_type = "I" if seq % GOP == 0 else "P"
    return f"{t0_ns + latency_ns},{t0_ns},{latency_ns},{seq},{frame_type}\n"


class EosSession:
    """A session that runs from first_t0 until the cut and whose last frame,
    sent right before it, is released by EOS_AFTER_CUT_NS after the cut."""

    def __init__(self, first_t0_ns: int, cut_ns: int) -> None:
        self.first_t0_ns = first_t0_ns
        self.last_seq = (cut_ns - first_t0_ns) // FRAME_NS
        if first_t0_ns + self.last_seq * FRAME_NS >= cut_ns:
            self.last_seq -= 1
        self.last_t0_ns = first_t0_ns + self.last_seq * FRAME_NS
        self.eos_t1_ns = cut_ns + EOS_AFTER_CUT_NS
        # The last frame the viewer saw before the outage: every fresh frame
        # sent before the cut arrives one LATENCY_NS later, so it was in
        # flight at the cut; the stale one, released on EOS, was not.
        self.last_t1_seen_before_cut_ns = first_t0_ns + (self.last_seq - 1) * FRAME_NS + LATENCY_NS

    def csv(self) -> str:
        fresh = "".join(_frame(seq, self.first_t0_ns + seq * FRAME_NS) for seq in range(self.last_seq))
        return fresh + _frame(self.last_seq, self.last_t0_ns, self.eos_t1_ns - self.last_t0_ns)


def _new_session(first_t0_ns: int, until_ns: int) -> str:
    """A session whose frames are sent from first_t0_ns until until_ns."""
    count = (until_ns - first_t0_ns) // FRAME_NS
    return "".join(_frame(seq, first_t0_ns + seq * FRAME_NS) for seq in range(count))


class SilentCutInstants:
    def __init__(self) -> None:
        (_, self.baseline_applied_ns, _), (_, self.cut_ns, self.cut_end_ns), \
            (_, self.restore_ns, self.recovery_end_ns) = _planned_instants(SILENT_PHASES)
        # The 4 s Disconnect plus the apply latency put the restore before the
        # EOS, as a disconnect phase shorter than libsrt's 5 s peer timeout does.
        assert self.restore_ns < self.cut_ns + EOS_AFTER_CUT_NS


class PublisherThatNeverComesBackTest(unittest.TestCase):
    """srt-ffmpeg-0: FFmpeg exits with the session; only the stale frame
    arrives after the restore."""

    def test_the_lane_did_not_recover(self):
        instants = SilentCutInstants()
        session = EosSession(instants.baseline_applied_ns, instants.cut_ns)
        result, _ = OrchestratorHarness(SILENT_CASE, session.csv()).run()
        recovery = result["recovery"]
        self.assertIs(recovery["recovered"], False)
        self.assertIsNone(recovery["reconnection_time_ms"])


class PublisherThatReconnectsTest(unittest.TestCase):
    """srt-obs-0: OBS opens a new session from frame_seq 0 2.1 s after the
    EOS."""

    @classmethod
    def setUpClass(cls):
        instants = SilentCutInstants()
        cls.instants = instants
        cls.old = EosSession(instants.baseline_applied_ns, instants.cut_ns)
        cls.new_first_t0_ns = cls.old.eos_t1_ns + OBS_RECONNECT_NS
        csv = cls.old.csv() + _new_session(cls.new_first_t0_ns, instants.recovery_end_ns + TEARDOWN_NS)
        cls.result, _ = OrchestratorHarness(SILENT_CASE, csv).run()

    def test_the_reconnection_is_the_new_session_first_frame(self):
        expected_ms = (self.new_first_t0_ns + LATENCY_NS - self.instants.restore_ns) / MS
        self.assertAlmostEqual(self.result["recovery"]["reconnection_time_ms"], expected_ms, delta=0.01)

    def test_the_disconnection_runs_from_the_last_frame_before_the_cut_to_the_new_session(self):
        expected_ms = (self.new_first_t0_ns + LATENCY_NS - self.old.last_t1_seen_before_cut_ns) / MS
        self.assertAlmostEqual(self.result["recovery"]["disconnection_time_ms"], expected_ms, delta=0.01)

    def test_the_stale_frame_is_no_reconnection_attempt(self):
        self.assertEqual(self.result["recovery"]["reconnection_attempts"], 1)

    def test_the_frames_of_the_gap_count_as_lost_in_the_phase_that_holds_their_t0(self):
        gap_t0s = self._gap_t0s()
        phases = self.result["phases"]
        # Disconnect ends where Recovery starts, at the restore.
        for label, start_ns, end_ns in (
            ("Disconnect", self.instants.cut_ns, self.instants.restore_ns),
            ("Recovery", self.instants.restore_ns, self.instants.recovery_end_ns),
        ):
            with self.subTest(phase=label):
                expected = sum(1 for t0 in gap_t0s if start_ns <= t0 < end_ns)
                self.assertGreater(expected, 0)
                self.assertEqual(phases[label]["frames_lost"], expected)
        self.assertEqual(phases["Baseline"]["frames_lost"], 0)

    def test_the_gap_frames_take_the_old_session_gop(self):
        gap_seqs = range(self.old.last_seq + 1, self.old.last_seq + 1 + len(self._gap_t0s()))
        disconnect = self.result["phases"]["Disconnect"]
        in_disconnect = [
            seq for seq in gap_seqs
            if self.instants.cut_ns <= self.old.last_t0_ns + (seq - self.old.last_seq) * FRAME_NS
            < self.instants.restore_ns
        ]
        self.assertEqual(disconnect["frames_lost_i"], sum(1 for seq in in_disconnect if seq % GOP == 0))
        self.assertEqual(disconnect["frames_lost_p"], disconnect["frames_lost"] - disconnect["frames_lost_i"])

    def test_the_breakdown_says_the_loss_is_between_sessions(self):
        # frames_lost stays the total (frames not encoded while
        # reconnecting count as lost); the breakdown names the part between
        # sessions and how long the gap is.
        phases = self.result["phases"]
        for label in ("Disconnect", "Recovery"):
            with self.subTest(phase=label):
                self.assertEqual(phases[label]["frames_missing_between_sessions"], phases[label]["frames_lost"])
        gap_ms = sum(phase["session_gap_ms"] for phase in phases.values())
        self.assertAlmostEqual(gap_ms, (self.new_first_t0_ns - self.old.last_t0_ns) / MS, delta=0.02)
        self.assertEqual(phases["Baseline"]["frames_missing_between_sessions"], 0)
        self.assertEqual(phases["Baseline"]["session_gap_ms"], 0)

    def _gap_t0s(self) -> list[int]:
        count = round((self.new_first_t0_ns - self.old.last_t0_ns) / FRAME_NS) - 1
        return [self.old.last_t0_ns + k * FRAME_NS for k in range(1, count + 1)]


class IpChangeThatRestartsTheSessionTest(unittest.TestCase):
    """srt-relisten-verify S5, srt-obs-0: the switch ends OBS's session and
    OBS comes back with frame_seq 0 7.26 s later; the frames in between were
    counted as 0 lost."""

    def test_the_gap_counts_as_lost_in_the_post_phase(self):
        (_, pre_applied_ns, pre_end_ns), (_, post_applied_ns, post_end_ns) = _planned_instants(IP_PHASES)
        # The phase's reconnect and reset, then FakeIpChange switches 10 ms
        # into its call, like the real exec.
        switched_ns = pre_end_ns + 2 * COMMAND_CALL_NS + SWITCH_LATENCY_NS
        old = EosSession(pre_applied_ns, switched_ns)
        new_first_t0_ns = old.last_t0_ns + 7_260 * MS
        csv = old.csv() + _new_session(new_first_t0_ns, post_end_ns + TEARDOWN_NS)
        result, windows = OrchestratorHarness(IP_CASE, csv).run()
        self.assertEqual(windows[1].applied_ns, switched_ns)
        post = result["phases"]["Post-IP-change"]
        expected = round((new_first_t0_ns - old.last_t0_ns) / FRAME_NS) - 1
        self.assertEqual(post["frames_lost"], expected)
        self.assertEqual(post["sessions_started"], 1)
        self.assertEqual(result["phases"]["Pre-IP-change"]["frames_lost"], 0)


if __name__ == "__main__":
    unittest.main()
