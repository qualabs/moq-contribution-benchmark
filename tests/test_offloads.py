"""NETWORK_OFFLOADS=off turns the segmentation and receive offloads off on a
lane's interfaces before its first phase, records `ethtool -k` before, after
and at the end of the lane, and fails the lane when a watched feature stays
on. Unset, the orchestrator does what it did before."""
import contextlib
import io
import json
import os
import pathlib
import subprocess
import tempfile
import unittest
from unittest import mock

from benchmark import offloads, orchestrator
from benchmark.protocols import PROTOCOLS
from benchmark.test_loader import NetworkCondition, Phase, TestCase

VETH_DEFAULT = """Features for eth0:
rx-checksumming: on
tx-checksumming: on
\ttx-checksum-ip-generic: on
tcp-segmentation-offload: on
\ttx-tcp-segmentation: on
\ttx-tcp-ecn-segmentation: on
\ttx-tcp-mangleid-segmentation: on
\ttx-tcp6-segmentation: on
generic-segmentation-offload: on
generic-receive-offload: on
large-receive-offload: off [fixed]
tx-gre-segmentation: on
tx-udp-segmentation: on
rx-gro-list: off
rx-udp-gro-forwarding: off
"""
VETH_OFF = (VETH_DEFAULT
            .replace("tcp-segmentation-offload: on", "tcp-segmentation-offload: off")
            .replace("\ttx-tcp-segmentation: on", "\ttx-tcp-segmentation: off")
            .replace("\ttx-tcp-ecn-segmentation: on", "\ttx-tcp-ecn-segmentation: off")
            .replace("\ttx-tcp-mangleid-segmentation: on", "\ttx-tcp-mangleid-segmentation: off")
            .replace("\ttx-tcp6-segmentation: on", "\ttx-tcp6-segmentation: off")
            .replace("generic-segmentation-offload: on", "generic-segmentation-offload: off")
            .replace("generic-receive-offload: on", "generic-receive-offload: off")
            .replace("tx-udp-segmentation: on", "tx-udp-segmentation: off"))

LANE = PROTOCOLS["moq-ffmpeg"]
# netns -> [(iface, ifindex, iflink)]: each container's eth* and, in the
# host namespace, the veth peers.
TOPOLOGY = {
    "network-interceptor": [("eth0", 2, 11), ("eth1", 3, 12)],
    LANE.publisher_container: [("eth0", 2, 13)],
    LANE.subscriber_container: [("eth0", 2, 14)],
    "host": [("veth11", 11, 2), ("veth12", 12, 3), ("veth13", 13, 2), ("veth14", 14, 2)],
}


def _helper_output(netns: str, apply: bool, after: str) -> str:
    lines = []
    for name, ifindex, iflink in TOPOLOGY[netns]:
        lines.append(f"@@iface {name} {ifindex} {iflink}")
        if apply:
            lines += ["@@read before", VETH_DEFAULT, "@@read after", after]
        else:
            lines += ["@@read after", after]
    return "\n".join(lines) + "\n"


class FakeDocker:
    """Stands in for `docker inspect` and the `docker run` of the ethtool
    helper; `after` is what ethtool -k reads once the features were set."""

    def __init__(self, after: str = VETH_OFF, at_end: str = VETH_OFF, fail_netns: str | None = None,
                 exited: dict[str, int] | None = None) -> None:
        self.after = after
        self.at_end = at_end
        self.fail_netns = fail_netns
        self.exited = exited or {}
        self.runs: list[list[str]] = []

    def __call__(self, argv, **_kwargs):
        if argv[:2] == ["docker", "inspect"]:
            if "{{.State.Running}} {{.State.ExitCode}}" in argv:
                container = argv[-1]
                state = f"false {self.exited[container]}" if container in self.exited else "true 0"
                return subprocess.CompletedProcess(argv, 0, stdout=state + "\n", stderr="")
            return subprocess.CompletedProcess(argv, 0, stdout="sha256:interceptor\n", stderr="")
        self.runs.append(argv)
        network = argv[argv.index("--network") + 1]
        netns = "host" if network == "host" else network.removeprefix("container:")
        if netns == self.fail_netns:
            raise subprocess.CalledProcessError(1, argv, output="", stderr="ethtool: not found")
        script = argv[-1]
        apply = "ethtool -K" in script
        stdout = _helper_output(netns, apply, self.after if apply else self.at_end)
        return subprocess.CompletedProcess(argv, 0, stdout=stdout, stderr="")


class ParseFeaturesTest(unittest.TestCase):
    def test_reads_every_feature_with_its_note(self):
        features = offloads.parse_features(VETH_DEFAULT)
        self.assertEqual(features["generic-segmentation-offload"], "on")
        self.assertEqual(features["tx-tcp-segmentation"], "on")
        self.assertEqual(features["large-receive-offload"], "off [fixed]")
        self.assertNotIn("Features for eth0", features)

    def test_the_default_veth_has_segmentation_and_gro_on(self):
        self.assertEqual(offloads.still_on(offloads.parse_features(VETH_DEFAULT)), [
            "generic-receive-offload", "generic-segmentation-offload", "tcp-segmentation-offload",
            "tx-tcp-ecn-segmentation", "tx-tcp-mangleid-segmentation", "tx-tcp-segmentation",
            "tx-tcp6-segmentation", "tx-udp-segmentation",
        ])

    def test_tunnel_segmentation_is_not_watched(self):
        self.assertEqual(offloads.still_on(offloads.parse_features(VETH_OFF)), [])

    def test_a_fixed_on_feature_counts_as_on(self):
        features = offloads.parse_features(VETH_OFF.replace("rx-gro-list: off", "rx-gro-list: on [fixed]"))
        self.assertEqual(offloads.still_on(features), ["rx-gro-list"])


class RequestedModeTest(unittest.TestCase):
    def test_unset_and_empty_are_the_default(self):
        for value in (None, "", " "):
            env = {} if value is None else {offloads.MODE_ENV: value}
            with self.subTest(value=value), mock.patch.dict(os.environ, env, clear=True):
                self.assertEqual(offloads.requested_mode(), offloads.MODE_DEFAULT)
                self.assertFalse(offloads.is_requested())

    def test_off_is_requested(self):
        with mock.patch.dict(os.environ, {offloads.MODE_ENV: "off"}):
            self.assertTrue(offloads.is_requested())

    def test_anything_else_is_refused(self):
        with mock.patch.dict(os.environ, {offloads.MODE_ENV: "on"}), self.assertRaises(offloads.OffloadsError):
            offloads.requested_mode()


class DisableForLaneTest(unittest.TestCase):
    def _disable(self, docker: FakeDocker) -> tuple[dict, pathlib.Path]:
        directory = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.enterContext(mock.patch.dict(os.environ, {"HOUSEKEEPING_CPUSET": "7"}))
        self.enterContext(mock.patch("benchmark.offloads.subprocess.run", side_effect=docker))
        return offloads.disable_for_lane(LANE, directory), directory

    def test_reaches_the_interceptor_the_publisher_the_subscriber_and_their_host_peers(self):
        docker = FakeDocker()
        record, _ = self._disable(docker)
        keys = [f"{i['netns']}/{i['name']}" for i in record["interfaces"]]
        self.assertEqual(keys, [
            "network-interceptor/eth0", "network-interceptor/eth1",
            "moq-ffmpeg-publisher/eth0", "moq-receiver/eth0",
            "host/veth11", "host/veth12", "host/veth13", "host/veth14",
        ])
        host_script = docker.runs[-1][-1]
        for peer in (11, 12, 13, 14):
            self.assertIn(f" {peer}", host_script)

    def test_runs_ethtool_from_the_interceptor_image_off_the_measured_cores(self):
        docker = FakeDocker()
        self._disable(docker)
        for argv in docker.runs:
            self.assertIn("sha256:interceptor", argv)
            self.assertEqual(argv[argv.index("--cpuset-cpus") + 1], "7")
            self.assertIn("NET_ADMIN", argv)

    def test_writes_before_and_after_to_the_lane_directory(self):
        record, directory = self._disable(FakeDocker())
        written = json.loads((directory / offloads.RECORD_FILE).read_text())
        self.assertEqual(written, record)
        self.assertEqual(written["requested"], "off")
        publisher = written["interfaces"][2]
        self.assertEqual(publisher["before"]["generic-segmentation-offload"], "on")
        self.assertEqual(publisher["after"]["generic-segmentation-offload"], "off")

    def test_a_feature_that_stays_on_fails_the_lane_after_writing_the_record(self):
        stuck = VETH_OFF.replace("generic-segmentation-offload: off", "generic-segmentation-offload: on")
        with self.assertRaisesRegex(offloads.OffloadsError, "generic-segmentation-offload"):
            self._disable(FakeDocker(after=stuck))

    def test_a_helper_that_fails_fails_the_lane(self):
        with self.assertRaisesRegex(offloads.OffloadsError, "moq-receiver.*ethtool: not found"):
            self._disable(FakeDocker(fail_netns="moq-receiver"))

    def test_a_namespace_without_interfaces_fails_the_lane(self):
        with self.assertRaisesRegex(offloads.OffloadsError, "no interface"):
            offloads.parse_script_output("host", "")


class VerifyAtEndTest(unittest.TestCase):
    def _record(self, docker: FakeDocker, directory: pathlib.Path) -> dict:
        with mock.patch("benchmark.offloads.subprocess.run", side_effect=docker), \
                contextlib.redirect_stdout(io.StringIO()):
            return offloads.disable_for_lane(LANE, directory)

    def test_adds_the_reading_at_the_end(self):
        with tempfile.TemporaryDirectory() as root:
            directory = pathlib.Path(root)
            docker = FakeDocker()
            record = self._record(docker, directory)
            with mock.patch("benchmark.offloads.subprocess.run", side_effect=docker), \
                    contextlib.redirect_stdout(io.StringIO()):
                offloads.verify_at_end(directory, record)
            written = json.loads((directory / offloads.RECORD_FILE).read_text())
            self.assertIn("verified_at_end_ns", written)
            for interface in written["interfaces"]:
                self.assertEqual(interface["at_end"]["generic-receive-offload"], "off")
            self.assertNotIn("ethtool -K", docker.runs[-1][-1])

    def test_a_feature_back_on_at_the_end_fails_the_lane(self):
        with tempfile.TemporaryDirectory() as root:
            directory = pathlib.Path(root)
            docker = FakeDocker(at_end=VETH_DEFAULT)
            record = self._record(docker, directory)
            with mock.patch("benchmark.offloads.subprocess.run", side_effect=docker), \
                    contextlib.redirect_stdout(io.StringIO()), \
                    self.assertRaisesRegex(offloads.OffloadsError, "at_end"):
                offloads.verify_at_end(directory, record)


    def test_an_exited_publisher_and_its_host_peer_say_so_and_do_not_fail_the_lane(self):
        with tempfile.TemporaryDirectory() as root:
            directory = pathlib.Path(root)
            record = self._record(FakeDocker(), directory)
            docker = FakeDocker(exited={LANE.publisher_container: 251})
            with mock.patch("benchmark.offloads.subprocess.run", side_effect=docker), \
                    contextlib.redirect_stdout(io.StringIO()):
                offloads.verify_at_end(directory, record)
            written = json.loads((directory / offloads.RECORD_FILE).read_text())
            at_end = {f"{i['netns']}/{i['name']}": i["at_end"] for i in written["interfaces"]}
            self.assertEqual(at_end[f"{LANE.publisher_container}/eth0"], "container exited (251)")
            self.assertEqual(at_end["host/veth13"], "container exited (251)")
            self.assertEqual(at_end["network-interceptor/eth0"]["generic-receive-offload"], "off")
            self.assertEqual(at_end["host/veth14"]["generic-receive-offload"], "off")
            joined = [run[run.index("--network") + 1] for run in docker.runs]
            self.assertNotIn(f"container:{LANE.publisher_container}", joined)

    def test_a_live_interface_back_on_still_fails_the_lane_when_another_container_exited(self):
        with tempfile.TemporaryDirectory() as root:
            directory = pathlib.Path(root)
            record = self._record(FakeDocker(), directory)
            docker = FakeDocker(at_end=VETH_DEFAULT, exited={LANE.publisher_container: 146})
            with mock.patch("benchmark.offloads.subprocess.run", side_effect=docker), \
                    contextlib.redirect_stdout(io.StringIO()), \
                    self.assertRaisesRegex(offloads.OffloadsError, "network-interceptor/eth0"):
                offloads.verify_at_end(directory, record)


class OrchestratorOffloadsTest(unittest.TestCase):
    """Where the lane turns them off: after its containers run, before the
    first phase; and the lane fails when they do not stay off."""

    def _run(self, env: dict[str, str], disable=None, verify=None) -> tuple[dict, list[str]]:
        calls: list[str] = []
        test_case = TestCase("1.1", "Offloads", ["moq-ffmpeg"], [Phase("Baseline", NetworkCondition(), 0)])

        def wait_for_ready(path, _timeout):
            calls.append("wait_for_ready")
            pathlib.Path(path).touch()

        def run_phases(_protocol, _test_case):
            calls.append("run_phases")
            return []

        with tempfile.TemporaryDirectory() as root, \
                contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()), \
                mock.patch.dict(os.environ, env), \
                mock.patch.multiple(
                    orchestrator,
                    PROJECT_ROOT=root,
                    _host_root=root,
                    _stop_all=mock.DEFAULT,
                    _start=lambda _protocol, _log: calls.append("start"),
                    _start_log_collection=mock.DEFAULT,
                    _wait_for_container=lambda _container: calls.append("wait_for_container"),
                    _wait_for_ready=wait_for_ready,
                    _run_phases=run_phases,
                    _stop_containers=lambda _profile, _log: calls.append("stop_containers"),
                    _stop_log_collection=lambda _proc, log_file: log_file.close(),
                    _stop_profile=mock.DEFAULT,
                ), \
                mock.patch.object(orchestrator.network, "reset"), \
                mock.patch.object(orchestrator.offloads, "disable_for_lane",
                                  side_effect=disable or (lambda *_: calls.append("disable") or {})), \
                mock.patch.object(orchestrator.offloads, "verify_at_end",
                                  side_effect=verify or (lambda *_: calls.append("verify_at_end"))):
            if offloads.MODE_ENV not in env:
                os.environ.pop(offloads.MODE_ENV, None)
            results, _, _ = orchestrator.run_test(test_case, pathlib.Path(root) / "run")
        return results["moq-ffmpeg"], calls

    def test_unset_touches_no_offload(self):
        result, calls = self._run({})
        self.assertEqual(result["status"], "ok")
        self.assertNotIn("disable", calls)
        self.assertNotIn("verify_at_end", calls)

    def test_off_disables_before_the_first_phase_and_verifies_after_the_last(self):
        result, calls = self._run({offloads.MODE_ENV: "off"})
        self.assertEqual(result["status"], "ok")
        self.assertEqual(calls[:5], ["start", "wait_for_container", "disable", "wait_for_ready", "run_phases"])
        self.assertEqual(calls[5], "verify_at_end")

    def test_offloads_that_do_not_go_off_fail_the_lane(self):
        def stuck(*_):
            raise offloads.OffloadsError("offloads still on after: moq-receiver/eth0: generic-receive-offload")

        result, calls = self._run({offloads.MODE_ENV: "off"}, disable=stuck)
        self.assertEqual(result["status"], "error")
        self.assertIn("generic-receive-offload", result["error"])
        self.assertNotIn("run_phases", calls)
        self.assertIn("stop_containers", calls)


if __name__ == "__main__":
    unittest.main()
