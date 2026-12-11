import contextlib
import io
import subprocess
import unittest
from unittest import mock

from benchmark import network
from benchmark.test_loader import NetworkCondition

# The instant each bandwidth.sh command reports, distinct per command so a test
# can tell which change an apply() result came from.
APPLIED_NS_BY_COMMAND = {
    "reconnect": 1_000,
    "reset": 2_000,
    "disconnect": 3_000,
    "set": 4_000,
}


def _fake_bandwidth_sh(rules_removed: int = 0):
    """bandwidth.sh as seen by network.py; reconnect reports whether it
    removed a disconnect's rules."""
    def run(argv, **_kwargs):
        command = argv[1]
        stdout = f"Doing {command}...\nAPPLIED_NS={APPLIED_NS_BY_COMMAND[command]}\n"
        if command == "reconnect":
            stdout += f"RULES_REMOVED={rules_removed}\n"
        return subprocess.CompletedProcess(argv, 0, stdout=stdout + "Done.\n", stderr="")
    return run


def _commands(run_mock: mock.Mock) -> list[str]:
    return [c.args[0][1] for c in run_mock.call_args_list]


class ParseAppliedNsTest(unittest.TestCase):
    def test_returns_the_reported_instant(self):
        stdout = "Interception method: x\nAPPLIED_NS=1792595280151320000\nDone.\n"
        self.assertEqual(network.parse_applied_ns(stdout, "set"), 1792595280151320000)

    def test_missing_line_is_an_error(self):
        with self.assertRaises(network.AppliedInstantError):
            network.parse_applied_ns("Done.\n", "set")

    def test_malformed_value_is_an_error(self):
        for value in ("", "abc", "12.5", "-3", "123abc"):
            with self.subTest(value=value), self.assertRaises(network.AppliedInstantError):
                network.parse_applied_ns(f"APPLIED_NS={value}\n", "set")

    def test_duplicated_line_is_an_error(self):
        with self.assertRaises(network.AppliedInstantError):
            network.parse_applied_ns("APPLIED_NS=1\nAPPLIED_NS=2\n", "set")


@mock.patch("benchmark.network.subprocess.run", side_effect=_fake_bandwidth_sh())
class ApplyReturnsTheChangeInstantTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))

    def test_set_phase_returns_the_set_instant(self, run):
        applied_ns = network.apply(NetworkCondition(rate="2mbit", delay="50ms"))
        self.assertEqual(applied_ns, APPLIED_NS_BY_COMMAND["set"])
        # No reset before the set: it would leave the link unimpaired between phases.
        self.assertEqual(_commands(run), ["reconnect", "set"])

    def test_loss_only_phase_returns_the_set_instant(self, run):
        applied_ns = network.apply(NetworkCondition(loss="100%"))
        self.assertEqual(applied_ns, APPLIED_NS_BY_COMMAND["set"])

    def test_disconnect_phase_returns_the_disconnect_instant(self, run):
        applied_ns = network.apply(NetworkCondition(disconnect=True))
        self.assertEqual(applied_ns, APPLIED_NS_BY_COMMAND["disconnect"])
        # The shaping is cleared only once forwarding is blocked.
        self.assertEqual(_commands(run), ["reconnect", "disconnect", "reset"])

    def test_unimpaired_phase_with_nothing_to_reconnect_returns_the_reset_instant(self, run):
        applied_ns = network.apply(NetworkCondition())
        self.assertEqual(applied_ns, APPLIED_NS_BY_COMMAND["reset"])
        self.assertEqual(_commands(run), ["reconnect", "reset"])

    def test_reset_returns_the_last_change_instant(self, run):
        self.assertEqual(network.reset(), APPLIED_NS_BY_COMMAND["reset"])


class UnimpairedPhaseAfterADisconnectTest(unittest.TestCase):
    """Traffic comes back when reconnect removes the disconnect's rules, not
    at the reset that follows it, which has no shaping left to clear."""

    def setUp(self):
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))

    def test_returns_the_reconnect_instant(self):
        with mock.patch("benchmark.network.subprocess.run", side_effect=_fake_bandwidth_sh(rules_removed=1)) as run:
            applied_ns = network.apply(NetworkCondition())
        self.assertEqual(applied_ns, APPLIED_NS_BY_COMMAND["reconnect"])
        self.assertEqual(_commands(run), ["reconnect", "reset"])

    def test_an_impaired_phase_still_returns_its_own_change(self):
        with mock.patch("benchmark.network.subprocess.run", side_effect=_fake_bandwidth_sh(rules_removed=1)):
            self.assertEqual(network.apply(NetworkCondition(rate="2mbit")), APPLIED_NS_BY_COMMAND["set"])
            self.assertEqual(network.apply(NetworkCondition(disconnect=True)), APPLIED_NS_BY_COMMAND["disconnect"])

    def test_a_reconnect_without_the_flag_is_an_error(self):
        silent = subprocess.CompletedProcess([], 0, stdout="APPLIED_NS=1000\nDone.\n", stderr="")
        with mock.patch("benchmark.network.subprocess.run", return_value=silent):
            with self.assertRaisesRegex(network.AppliedInstantError, "RULES_REMOVED"):
                network.apply(NetworkCondition())


class ApplyWithoutInstantTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))

    def test_raises_instead_of_falling_back_to_host_time(self):
        silent = subprocess.CompletedProcess([], 0, stdout="Done.\n", stderr="")
        with mock.patch("benchmark.network.subprocess.run", return_value=silent):
            with self.assertRaises(network.AppliedInstantError):
                network.apply(NetworkCondition(rate="2mbit"))


class FailedCommandTest(unittest.TestCase):
    def test_the_error_carries_the_scripts_stderr(self):
        failure = subprocess.CalledProcessError(
            1, ["bandwidth.sh", "reconnect"], output="Restoring forwarded traffic...\n",
            stderr="iptables -D FORWARD failed: iptables: Operation not permitted.\n",
        )
        with mock.patch("benchmark.network.subprocess.run", side_effect=failure):
            with self.assertRaises(subprocess.CalledProcessError) as raised:
                network.reset()
        self.assertIsInstance(raised.exception, network.NetworkCommandError)
        self.assertIn("iptables: Operation not permitted.", str(raised.exception))
        self.assertIn("returned non-zero exit status 1", str(raised.exception))

    def test_an_empty_stderr_is_said_so(self):
        failure = subprocess.CalledProcessError(1, ["bandwidth.sh", "reset"], output="", stderr="")
        with mock.patch("benchmark.network.subprocess.run", side_effect=failure):
            with self.assertRaises(network.NetworkCommandError) as raised:
                network.reset()
        self.assertIn("stderr: (empty)", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
