"""ip_change reads the switch instant inside the publisher, in the same
`docker exec` that moved the address, instead of the host clock after it."""
import subprocess
import unittest
from unittest import mock

from benchmark import ip_change
from benchmark.network import NetworkCommandError

SWITCHED_NS = 1_800_000_031_210_000_000


def _fake_docker(argv, **_kwargs):
    if argv[3:5] == ["ip", "route"]:
        return subprocess.CompletedProcess(argv, 0, stdout="default via 10.0.1.10 dev eth0\n", stderr="")
    return subprocess.CompletedProcess(argv, 0, stdout=f"{SWITCHED_NS}\n", stderr="")


@mock.patch("benchmark.ip_change.subprocess.run", side_effect=_fake_docker)
class SimulateIpChangeTest(unittest.TestCase):
    def test_returns_the_instant_read_after_the_switch(self, run):
        self.assertEqual(ip_change.simulate_ip_change("pub"), SWITCHED_NS)

    def test_the_instant_is_read_last_in_the_switch_exec(self, run):
        ip_change.simulate_ip_change("pub", "10.0.1.21")
        script = run.call_args_list[-1].args[0][-1]
        steps = script.split(" && ")
        self.assertEqual(steps[0], "ip addr del 10.0.1.20/24 dev eth0")
        self.assertIn("ip route add default via 10.0.1.10 dev eth0", steps)
        self.assertEqual(steps[-1], "date +%s%N")


class ParseSwitchedNsTest(unittest.TestCase):
    def test_takes_the_last_line(self):
        self.assertEqual(ip_change.parse_switched_ns("noise\n123\n"), 123)

    def test_no_valid_instant_is_an_error(self):
        for stdout in ("", "\n", "%N\n", "1792595280%N\n", "12.5\n"):
            with self.subTest(stdout=stdout), self.assertRaises(ip_change.IpChangeInstantError):
                ip_change.parse_switched_ns(stdout)


class FailedSwitchTest(unittest.TestCase):
    def test_the_error_carries_the_execs_stderr(self):
        failure = subprocess.CalledProcessError(2, ["docker", "exec"], output="", stderr="RTNETLINK answers: File exists\n")
        with mock.patch("benchmark.ip_change.subprocess.run", side_effect=[_fake_docker(["d", "e", "p", "ip", "route"]), failure]):
            with self.assertRaises(NetworkCommandError) as raised:
                ip_change.simulate_ip_change("pub")
        self.assertIn("RTNETLINK answers: File exists", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
