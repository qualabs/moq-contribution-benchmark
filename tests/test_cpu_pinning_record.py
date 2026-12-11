"""report.json's cpu_pinning records the x264 thread count next to the
cpusets. In pinning-verify (2026-10-26) the cells ran with
VIDEO_X264_THREADS=5, but report.json's cpu_pinning carried only the three
cpusets: the thread count, which changes the encoder, was only in the cell's
provenance."""
import json
import os
import pathlib
import tempfile
import unittest
from unittest import mock

from benchmark import cpuset, report
from benchmark.test_loader import NetworkCondition, Phase, TestCase
from tests.test_applied_instant import PROTOCOL_KEY

CASE = TestCase("1", "Baseline", [PROTOCOL_KEY], [Phase("Baseline", NetworkCondition(), 5)], tracks="video")
PINNED_ENV = {"PUBLISHER_CPUSET": "1-5", "SUBSCRIBER_CPUSET": "6", "HOUSEKEEPING_CPUSET": "7"}


def _project_with_encoding_env(directory: str, text: str) -> str:
    config = pathlib.Path(directory, cpuset.ENCODING_CONFIG)
    config.parent.mkdir(parents=True)
    config.write_text(text)
    return directory


class CpuPinningRecordTest(unittest.TestCase):
    def _cpu_pinning(self, project_root: str) -> dict:
        with mock.patch.dict(os.environ, {**PINNED_ENV, "PROJECT_ROOT": project_root}):
            payload = json.loads(report.to_json(CASE, {PROTOCOL_KEY: {"status": "ok", "phases": {}}}))
        return payload["cpu_pinning"]

    def test_the_thread_count_set_in_encoding_env_is_recorded(self):
        with tempfile.TemporaryDirectory() as root:
            _project_with_encoding_env(root, "VIDEO_RATE=30\nVIDEO_X264_THREADS=5\n")
            self.assertEqual(self._cpu_pinning(root), {**PINNED_ENV, "VIDEO_X264_THREADS": "5"})

    def test_an_empty_thread_count_is_recorded_as_empty(self):
        with tempfile.TemporaryDirectory() as root:
            _project_with_encoding_env(root, "VIDEO_X264_THREADS=\n")
            self.assertEqual(self._cpu_pinning(root)["VIDEO_X264_THREADS"], "")

    def test_an_unreadable_encoding_env_is_recorded_as_null(self):
        with tempfile.TemporaryDirectory() as root:
            self.assertIsNone(self._cpu_pinning(root)["VIDEO_X264_THREADS"])

    def test_the_preflight_still_warns_when_only_the_cpuset_is_set(self):
        with tempfile.TemporaryDirectory() as root, \
                mock.patch.dict(os.environ, PINNED_ENV), \
                mock.patch.object(cpuset, "host_cpu_count", return_value=8):
            _project_with_encoding_env(root, "VIDEO_X264_THREADS=\n")
            self.assertTrue(any("VIDEO_X264_THREADS is empty" in w for w in cpuset.check(root)))
            pathlib.Path(root, cpuset.ENCODING_CONFIG).write_text("VIDEO_X264_THREADS=5\n")
            self.assertFalse(any("VIDEO_X264_THREADS" in w for w in cpuset.check(root)))


if __name__ == "__main__":
    unittest.main()
