"""A lane that fails leaves nothing of its own behind for the next lane.

The orchestrator exports a lane's Protocol.env before `compose up`, and every
later compose run inherits it. When the lane raised, those variables used to
stay set, so the next lane ran with them: a lane without a timeout after a
failed moq-ffmpeg-sg125 asked the publisher for a 125 ms subgroup timeout.
"""
import contextlib
import io
import os
import pathlib
import tempfile
import unittest
from unittest import mock

from benchmark import orchestrator
from benchmark.test_loader import NetworkCondition, Phase, TestCase

FAILING_LANE = "moq-ffmpeg-sg125"
NEXT_LANE = "moq-ffmpeg"
LANE_VARIABLES = ("MOQ_SUBGROUP_DELIVERY_TIMEOUT_MS", "MOQ_GROUP_ORDER")
OUTPUT_VARIABLES = ("HOST_OUTPUT_DIR", "HOST_PUBLISHER_OUTPUT_DIR")


class FailingLaneHarness:
    """Runs orchestrator.run_test with docker and compose replaced. The first
    lane fails where `fail_at` says; every lane records the environment its
    `compose up` inherits and the teardown steps it went through."""

    def __init__(self, fail_at: str) -> None:
        self._fail_at = fail_at
        self.environment_at_start: dict[str, dict[str, str]] = {}
        self.calls: list[str] = []

    def _start(self, protocol, _log_file) -> None:
        self.environment_at_start[protocol.output_dir] = dict(os.environ)
        self.calls.append(f"start({protocol.profile})")
        if self._fail_at == "start" and protocol.output_dir == FAILING_LANE:
            raise RuntimeError(f"Failed to start {protocol.profile}")

    def _wait_for_ready(self, ready_path: str, _timeout_seconds: int) -> None:
        if self._fail_at == "phase" and FAILING_LANE in ready_path:
            raise TimeoutError("Subscriber did not produce frames")
        pathlib.Path(ready_path).touch()

    def _stop_log_collection(self, _proc, log_file) -> None:
        log_file.close()
        self.calls.append("stop_log_collection")

    def run(self, protocols: list[str]) -> dict[str, dict]:
        test_case = TestCase("1.1", "Lane cleanup", protocols, [Phase("Baseline", NetworkCondition(), 0)])
        with tempfile.TemporaryDirectory() as root, \
                contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()), \
                mock.patch.dict(os.environ), \
                mock.patch.multiple(
                    orchestrator,
                    PROJECT_ROOT=root,
                    _host_root=root,
                    _stop_all=mock.DEFAULT,
                    _start=self._start,
                    _start_log_collection=mock.DEFAULT,
                    _wait_for_container=mock.DEFAULT,
                    _wait_for_ready=self._wait_for_ready,
                    _run_phases=lambda _protocol, _test_case: [],
                    _stop_containers=lambda profile, _log_file: self.calls.append(f"stop_containers({profile})"),
                    _stop_log_collection=self._stop_log_collection,
                    _stop_profile=lambda profile: self.calls.append(f"stop_profile({profile})"),
                ), \
                mock.patch.object(orchestrator.network, "reset"):
            for name in LANE_VARIABLES + OUTPUT_VARIABLES:
                os.environ.pop(name, None)
            results, _, _ = orchestrator.run_test(test_case, pathlib.Path(root) / "run")
            self.environment_after = dict(os.environ)
        return results


class FailedLaneEnvironmentTest(unittest.TestCase):
    def _assert_next_lane_starts_clean(self, fail_at: str) -> None:
        harness = FailingLaneHarness(fail_at)
        results = harness.run([FAILING_LANE, NEXT_LANE])
        self.assertEqual(results[FAILING_LANE]["status"], "error")
        self.assertEqual(results[NEXT_LANE]["status"], "ok")
        failing = harness.environment_at_start[FAILING_LANE]
        following = harness.environment_at_start[NEXT_LANE]
        for name in LANE_VARIABLES:
            with self.subTest(variable=name):
                self.assertTrue(name in failing, f"{name} is not set")
                self.assertFalse(name in following, f"{name} is set")

    def test_a_lane_whose_phase_failed_leaves_its_variables_to_no_later_lane(self):
        self._assert_next_lane_starts_clean("phase")

    def test_a_lane_whose_compose_up_failed_leaves_its_variables_to_no_later_lane(self):
        self._assert_next_lane_starts_clean("start")

    def test_a_failed_lane_leaves_neither_its_variables_nor_its_output_dirs_set(self):
        for fail_at in ("phase", "start"):
            harness = FailingLaneHarness(fail_at)
            harness.run([FAILING_LANE])
            for name in LANE_VARIABLES + OUTPUT_VARIABLES:
                with self.subTest(fail_at=fail_at, variable=name):
                    self.assertFalse(name in harness.environment_after, f"{name} is set")

    def test_a_lane_that_ran_leaves_neither_its_variables_nor_its_output_dirs_set(self):
        harness = FailingLaneHarness("nowhere")
        results = harness.run([FAILING_LANE])
        self.assertEqual(results[FAILING_LANE]["status"], "ok")
        for name in LANE_VARIABLES + OUTPUT_VARIABLES:
            with self.subTest(variable=name):
                self.assertTrue(name in harness.environment_at_start[FAILING_LANE], f"{name} is not set")
                self.assertFalse(name in harness.environment_after, f"{name} is set")


class FailedLaneTeardownTest(unittest.TestCase):
    def test_a_lane_whose_phase_failed_stops_its_log_collection_and_its_profile(self):
        harness = FailingLaneHarness("phase")
        harness.run([FAILING_LANE])
        self.assertEqual(harness.calls, [
            "start(moq-ffmpeg)",
            "stop_containers(moq-ffmpeg)",
            "stop_log_collection",
            "stop_profile(moq-ffmpeg)",
        ])


if __name__ == "__main__":
    unittest.main()
