"""Suites 9, 10 and 11 are suites 3, 5 and 6 with a 30 ms base delay, and the
SRT lanes at 250 and 450 ms mirror the 120 ms ones."""
import unittest

from benchmark.protocols import PROTOCOLS
from benchmark.test_loader import SUITES

BASE_DELAY = "30ms"
DELAYED_COPIES = {9: 3, 10: 5, 11: 6}


class DelayedSuitesTest(unittest.TestCase):
    def test_each_delayed_suite_keeps_the_phases_of_its_original(self):
        for delayed, original in DELAYED_COPIES.items():
            with self.subTest(suite=delayed):
                copies, originals = SUITES[delayed], SUITES[original]
                self.assertEqual(len(copies), len(originals))
                for copy, case in zip(copies, originals):
                    self.assertEqual(
                        [(p.label, p.duration_seconds, p.action, p.new_ip) for p in copy.phases],
                        [(p.label, p.duration_seconds, p.action, p.new_ip) for p in case.phases])
                    for p, q in zip(copy.phases, case.phases):
                        self.assertEqual((p.network.jitter, p.network.loss, p.network.disconnect),
                                         (q.network.jitter, q.network.loss, q.network.disconnect))

    def test_every_phase_but_a_disconnect_carries_the_base_delay(self):
        for delayed in DELAYED_COPIES:
            for case in SUITES[delayed]:
                for phase in case.phases:
                    with self.subTest(suite=delayed, phase=phase.label):
                        expected = "0ms" if phase.network.disconnect else BASE_DELAY
                        self.assertEqual(phase.network.delay, expected)


class SrtLatencyLanesTest(unittest.TestCase):
    def test_the_250_and_450_ms_lanes_mirror_the_120_ms_ones(self):
        for publisher in ("obs", "ffmpeg"):
            reference = PROTOCOLS[f"srt-{publisher}-120"]
            for latency in ("250", "450"):
                with self.subTest(publisher=publisher, latency=latency):
                    lane = PROTOCOLS[f"srt-{publisher}-{latency}"]
                    self.assertEqual(lane.env, {"SRT_LATENCY_MS": latency})
                    self.assertEqual(lane.output_dir, f"srt-{publisher}-{latency}")
                    self.assertEqual(
                        (lane.profile, lane.publisher_container, lane.subscriber_container,
                         lane.csv_columns, lane.ready_timeout_seconds),
                        (reference.profile, reference.publisher_container, reference.subscriber_container,
                         reference.csv_columns, reference.ready_timeout_seconds))


if __name__ == "__main__":
    unittest.main()
