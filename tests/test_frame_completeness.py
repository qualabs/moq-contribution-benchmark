"""The complete column of the SEI-probe receivers (RTMP, SRT and WebRTC) reaches
each phase as frames_incomplete, and leaves every older metric as it was: a
partial access unit is still a received frame."""
import unittest

from benchmark import collector, report, stats
from benchmark.protocols import PROTOCOLS, SEI_PROBE_COLUMNS

FRAME_NS = 33_333_333
LATENCY_NS = 40_000_000


def _csv(completes: list[str | None]) -> str:
    lines = ["t1_ns,t0_ns,latency_ns,frame_seq,frame_type,complete"]
    for seq, complete in enumerate(completes):
        t0 = seq * FRAME_NS
        row = f"{t0 + LATENCY_NS},{t0},{LATENCY_NS},{seq},{'I' if seq == 0 else 'P'}"
        lines.append(row if complete is None else f"{row},{complete}")
    return "\n".join(lines) + "\n"


def _rows(raw: str, columns: tuple[str, ...] = SEI_PROBE_COLUMNS) -> list[collector.FrameRow]:
    return collector.parse_rows(raw, columns, 0, 2**63)


class CompleteColumnTest(unittest.TestCase):
    def test_the_sei_probe_lanes_read_it_and_the_moq_lanes_do_not(self):
        for key, protocol in PROTOCOLS.items():
            with self.subTest(lane=key):
                reads_it = protocol.subscriber_container in ("rtmp-server", "srt-server", "webrtc-receiver")
                self.assertEqual("complete" in protocol.csv_columns, reads_it)

    def test_the_collector_reads_one_and_zero(self):
        self.assertEqual([r.complete for r in _rows(_csv(["1", "0", "1"]))], [True, False, True])

    def test_a_row_without_the_column_is_unknown(self):
        moq_columns = ("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type")
        self.assertEqual([r.complete for r in _rows(_csv([None, None]), moq_columns)], [None, None])
        self.assertEqual([r.complete for r in _rows(_csv([None]))], [None])


class FramesIncompleteTest(unittest.TestCase):
    def test_a_phase_counts_its_incomplete_frames(self):
        result = stats.compute(_rows(_csv(["1", "0", "0", "1", "1"])))
        self.assertEqual(result["frames_incomplete"], 2)

    def test_incomplete_frames_stay_received_and_in_the_latency(self):
        whole = stats.compute(_rows(_csv(["1"] * 5)))
        partial = stats.compute(_rows(_csv(["1", "0", "0", "1", "1"])))
        unknown = stats.compute(_rows(_csv([None] * 5)))
        for key in ("sample_count", "frames_lost", "p95_latency_ms", "avg_latency_ms", "frames_out_of_order"):
            with self.subTest(metric=key):
                self.assertEqual(partial[key], whole[key])
                self.assertEqual(unknown[key], whole[key])
        self.assertEqual(whole["frames_incomplete"], 0)

    def test_a_lane_that_does_not_record_it_reports_none(self):
        self.assertIsNone(stats.compute(_rows(_csv([None] * 3)))["frames_incomplete"])

    def test_the_report_labels_it(self):
        self.assertIn("frames_incomplete", dict(report.METRIC_LABELS))


if __name__ == "__main__":
    unittest.main()
