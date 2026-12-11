"""The capacity drop (suite 8): a phase bounds the queue behind its rate cap
with queue_limit, the loader checks it, network.py hands it to bandwidth.sh,
and the suite steps the cap down below the source and back up."""
import contextlib
import io
import pathlib
import tempfile
import unittest
from unittest import mock

from benchmark import network
from benchmark.test_loader import SUITES, NetworkCondition, TestCase, _parse_test_file

SUITE_8_LANES = [
    "moq-obs-inf-asc", "moq-ffmpeg-inf-asc", "moq-obs-sg125", "moq-ffmpeg-sg125",
    "moq-obs-sg2000", "moq-ffmpeg-sg2000", "moq-obs-125", "moq-ffmpeg-125", "moq-obs-500", "moq-ffmpeg-500", "moq-obs-inf", "moq-ffmpeg-inf",
    "rtmp-obs", "rtmp-ffmpeg", "srt-obs-120", "srt-ffmpeg-120", "srt-obs-0", "srt-ffmpeg-0",
    "webrtc-obs-nack200", "webrtc-ffmpeg-nack200",
]


def _load(text: str) -> list[TestCase]:
    with tempfile.TemporaryDirectory() as directory:
        path = pathlib.Path(directory, "77_suite.yaml")
        path.write_text(text)
        return _parse_test_file(path)


def _one_phase(network_text: str) -> str:
    return f"name: Queue\nphases:\n  - {{label: a, duration: 10, network: {network_text}}}\n"


class QueueLimitLoaderTest(unittest.TestCase):
    def test_a_phase_reads_its_queue_limit(self):
        case, = _load(_one_phase("{rate: 2mbit, delay: 30ms, queue_limit: 40}"))
        self.assertEqual(case.phases[0].network.queue_limit, 40)

    def test_a_phase_without_one_keeps_netems_default(self):
        case, = _load(_one_phase("{rate: 2mbit}"))
        self.assertIsNone(case.phases[0].network.queue_limit)

    def test_bad_limits_fail_at_load(self):
        for network_text in ("{rate: 2mbit, queue_limit: 0}", "{rate: 2mbit, queue_limit: 2.5}",
                             "{rate: 2mbit, queue_limit: '40'}", "{delay: 30ms, queue_limit: 40}"):
            with self.subTest(network=network_text), self.assertRaises(ValueError):
                _load(_one_phase(network_text))


class QueueLimitArgsTest(unittest.TestCase):
    def _set_args(self, condition: NetworkCondition) -> list[str]:
        with mock.patch.object(network, "_run_change", return_value=1) as run_change, \
                mock.patch.object(network, "_restore_forwarding", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()):
            network.apply(condition)
        return list(run_change.call_args.args)

    def test_set_carries_the_limit_after_the_rate(self):
        args = self._set_args(NetworkCondition(rate="2mbit", delay="30ms", queue_limit=40))
        self.assertEqual(args[:3], ["set", "bandwidth", "2mbit"])
        self.assertIn("queue_limit", args)
        self.assertEqual(args[args.index("queue_limit") + 1], "40")

    def test_set_names_no_limit_without_one(self):
        self.assertNotIn("queue_limit", self._set_args(NetworkCondition(rate="2mbit")))


class CapacityDropSuiteTest(unittest.TestCase):
    """Suite 8 as its design fixes it."""

    def setUp(self):
        self.case, = SUITES[8]

    def test_the_cap_steps_below_the_source_and_back_above_it(self):
        self.assertEqual(
            [(p.label, p.duration_seconds, p.network.rate) for p in self.case.phases],
            [("baseline", 20, "100mbit"), ("4 Mbps", 30, "4mbit"), ("3 Mbps", 30, "3mbit"),
             ("2 Mbps", 30, "2mbit"), ("recovery", 60, "6mbit")],
        )

    def test_every_phase_keeps_the_htb_root_so_no_change_flushes_the_queue(self):
        """A phase without a rate would replace the htb root (bandwidth.sh)."""
        self.assertTrue(all(p.network.rate for p in self.case.phases))

    def test_every_capped_phase_has_the_short_buffer_and_the_s2_delay(self):
        """The baseline bounds no queue: at 100mbit there is no bottleneck, and
        a 40-packet bound cut the IDR bursts."""
        for phase in self.case.phases:
            with self.subTest(phase=phase.label):
                expected_limit = None if phase.label == "baseline" else 40
                self.assertEqual((phase.network.queue_limit, phase.network.delay), (expected_limit, "30ms"))
                self.assertEqual((phase.network.loss, phase.network.jitter), ("0%", "0ms"))

    def test_it_lists_the_lanes_of_the_pilot(self):
        self.assertEqual(self.case.protocols, SUITE_8_LANES)

    def test_it_measures_video_latency_and_loss(self):
        self.assertEqual(self.case.tracks, "video")
        self.assertIn("p95_latency_ms", self.case.metrics)
        self.assertIn("frames_lost", self.case.metrics)


if __name__ == "__main__":
    unittest.main()
