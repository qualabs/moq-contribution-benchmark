"""The teardown records in the lane's run.log how each container ended.

srt-relisten-verify (2026-10-23): the orchestrator stopped `compose logs -f`
before `compose down` and dropped the down's output, so no run.log had the
receiver's shutdown lines or any exit code, and whether srt-server ended
cleanly on SIGTERM could only be guessed from the CPU sampling.

The orchestrator's real teardown runs here against the stubbed `docker` of
test_bandwidth_sh, with only the network reset replaced.
"""
import os
import pathlib
import tempfile
import time
import unittest
from unittest import mock

from benchmark import orchestrator
from benchmark.protocols import PROTOCOLS
from tests.test_bandwidth_sh import StubbedDocker

PROTOCOL = PROTOCOLS["srt-obs-0"]
CONTAINERS = ["network-interceptor", "srt-server", "srt-obs-publisher"]
EXITS = {"network-interceptor": "0", "srt-server": "0 SIGINT", "srt-obs-publisher": "137"}
FINISHED_AT_STOP = r"finished at \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{9}Z"


class RecordingNetwork:
    def __init__(self, calls_path: pathlib.Path, failing: bool = False) -> None:
        self._calls_path = calls_path
        self._failing = failing

    def reset(self, label=None) -> int:
        with open(self._calls_path, "a") as calls:
            calls.write(f"network.reset({label})\n")
        if self._failing:
            raise RuntimeError("reset failed")
        return 0


class StubbedTeardown:
    """Runs the orchestrator's teardown against the stubbed docker, with the
    containers and exit codes of EXITS."""

    EXITS = EXITS

    def setUp(self):
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.docker = StubbedDocker(root)
        (self.docker.state / "containers").write_text("".join(f"{name}\n" for name in CONTAINERS))
        (self.docker.state / "exits").write_text("".join(f"{name} {code}\n" for name, code in self.EXITS.items()))
        self.enterContext(mock.patch.dict(os.environ, {
            key: self.docker.env[key] for key in ("PATH", "STUB_STATE", "STUB_CONTAINER_BIN")
        }))
        self.calls_path = self.docker.state / "docker_calls"
        self.log_path = root / "run.log"

    def _tear_down(self, failing_reset: bool = False, lane_failed: bool = False) -> str:
        network = RecordingNetwork(self.calls_path, failing=failing_reset)
        with mock.patch.object(orchestrator, "network", network):
            log_file = open(self.log_path, "w")
            log_proc = orchestrator._start_log_collection(PROTOCOL, log_file)
            try:
                self._wait_for_log_collection()
                orchestrator._tear_down(PROTOCOL, log_proc, log_file, lane_failed=lane_failed)
            finally:
                if log_proc.poll() is None:
                    log_proc.kill()
                    log_proc.wait()
        return self.log_path.read_text()

    def _wait_for_log_collection(self) -> None:
        """The lane ran with the logs already collected."""
        deadline = time.monotonic() + 5
        while "started" not in self.log_path.read_text():
            if time.monotonic() > deadline:
                self.fail("compose logs -f did not start")
            time.sleep(0.01)

    def _calls(self) -> list[str]:
        return self.calls_path.read_text().splitlines()


class TeardownRecordsHowContainersEndedTest(StubbedTeardown, unittest.TestCase):
    def test_the_containers_last_lines_reach_the_run_log(self):
        log = self._tear_down()
        for name in CONTAINERS:
            with self.subTest(container=name):
                self.assertIn(f"{name}  | stop signal received, exiting", log)

    def test_each_container_stop_signal_and_exit_code_are_recorded(self):
        log = self._tear_down()
        finished = FINISHED_AT_STOP
        self.assertRegex(
            log, rf"\[teardown\] network-interceptor: stop signal SIGTERM \(SIGKILL after 10 s\), exit code 0, {finished}",
        )
        self.assertRegex(log, rf"\[teardown\] srt-server: stop signal SIGINT \(SIGKILL after 10 s\), exit code 0, {finished}")
        self.assertRegex(
            log,
            r"\[teardown\] srt-obs-publisher: stop signal SIGTERM \(SIGKILL after 10 s\),"
            rf" exit code 137 \(killed by SIGKILL\), {finished}",
        )
        self.assertIn("[teardown] compose stop --timeout 10 exited 0", log)
        self.assertIn("[teardown] compose stop: Container srt-server  Stopped", log)

    def test_containers_are_stopped_and_inspected_before_compose_down_removes_them(self):
        log = self._tear_down()
        self.assertEqual(
            self._calls(),
            ["compose logs", "network.reset(teardown)", "compose stop", "compose ps", "inspect", "compose down"],
        )
        self.assertNotIn("No such object", log)

    def test_a_lane_that_failed_with_a_failing_reset_still_records_the_exits(self):
        log = self._tear_down(failing_reset=True, lane_failed=True)
        self.assertIn("[teardown] srt-obs-publisher: stop signal SIGTERM", log)
        self.assertEqual(self._calls()[-1], "compose down")


class ContainerThatExitedOnItsOwnTest(StubbedTeardown, unittest.TestCase):
    """srt-ffmpeg-publisher exits 251 during the outage, ~20 s before the
    teardown; its line used to name a stop signal that never reached it."""

    EXITS = {**EXITS, "srt-obs-publisher": "251 SIGTERM 2026-10-23T15:42:21.123456789Z"}

    def test_its_line_says_it_exited_on_its_own(self):
        log = self._tear_down()
        self.assertIn(
            "[teardown] srt-obs-publisher: exited on its own before the teardown stopped the containers,"
            " exit code 251, finished at 2026-10-23T15:42:21.123456789Z",
            log,
        )
        self.assertRegex(log, rf"\[teardown\] srt-server: stop signal SIGINT \(SIGKILL after 10 s\), exit code 0, {FINISHED_AT_STOP}")


class FailedListingIsRecordedTest(StubbedTeardown, unittest.TestCase):
    def test_a_failed_compose_ps_is_not_read_as_no_containers(self):
        with mock.patch.dict(os.environ, {"STUB_PS_FAIL": "permission denied"}):
            log = self._tear_down()
        self.assertIn("[teardown] compose ps exited 1: permission denied", log)
        self.assertNotIn("no containers to inspect", log)


class ContainerExitTest(unittest.TestCase):
    def test_an_unreadable_inspect_line_is_recorded_not_raised(self):
        line = orchestrator._describe_exit("/srt-server||not-a-code|false|2026-10-23T15:42:21Z|false|", 0)
        self.assertTrue(line.startswith("unreadable docker inspect line '/srt-server||not-a-code"), line)

    def test_docker_timestamps_keep_their_nanoseconds(self):
        self.assertEqual(orchestrator._rfc3339_ns("1970-01-01T00:00:01.000000002Z"), 1_000_000_002)
        self.assertEqual(orchestrator._rfc3339_ns("1970-01-01T00:00:01.5Z"), 1_500_000_000)
        self.assertIsNone(orchestrator._rfc3339_ns("yesterday"))

    def test_an_oom_kill_and_a_docker_error_are_named(self):
        state = orchestrator.ContainerExit.parse("/srt-server||137|true|2026-10-23T15:42:21Z|false|cannot kill: busy")
        self.assertEqual(
            state.describe(),
            "srt-server: stop signal SIGTERM (SIGKILL after 10 s), exit code 137 (killed by SIGKILL),"
            " finished at 2026-10-23T15:42:21Z, OOM killed, error 'cannot kill: busy'",
        )

    def test_a_container_still_running_has_no_exit_code(self):
        state = orchestrator.ContainerExit.parse(
            "/moq-benchmark-benchmark-run-0123abcd|SIGTERM|0|false|0001-01-01T00:00:00Z|true|"
        )
        description = state.describe()
        self.assertEqual(
            description,
            "moq-benchmark-benchmark-run-0123abcd: still running, not stopped by this teardown (no exit code)",
        )
        self.assertNotIn("exit code 0", description)
        self.assertNotIn("0001-01-01", description)


if __name__ == "__main__":
    unittest.main()
