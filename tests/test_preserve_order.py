"""Jitter without reordering (suite 12): a phase with preserve_order adds a
1gbit rate to every netem it sets, in both directions, so no packet overtakes
the one sent before it; without the field the qdiscs are the same as before."""
import contextlib
import io
import pathlib
import tempfile
import unittest
from unittest import mock

from benchmark import network
from benchmark.test_loader import SUITES, NetworkCondition, _parse_test_file
from tests.test_bandwidth_sh import PUBLISHER_SIDE, StubbedDocker


def _load_phase(network_text: str) -> NetworkCondition:
    with tempfile.TemporaryDirectory() as directory:
        path = pathlib.Path(directory, "77_suite.yaml")
        path.write_text(f"name: Order\nphases:\n  - {{label: a, duration: 10, network: {network_text}}}\n")
        case, = _parse_test_file(path)
    return case.phases[0].network


class PreserveOrderLoaderTest(unittest.TestCase):
    def test_a_phase_reads_the_field(self):
        self.assertTrue(_load_phase("{jitter: 50ms, preserve_order: true}").preserve_order)

    def test_it_is_off_by_default(self):
        self.assertFalse(_load_phase("{jitter: 50ms}").preserve_order)

    def test_only_a_boolean_is_accepted(self):
        for value in ("1", "'yes'", "2.5"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                _load_phase(f"{{jitter: 50ms, preserve_order: {value}}}")


class PreserveOrderArgsTest(unittest.TestCase):
    def _set_args(self, condition: NetworkCondition) -> list[str]:
        with mock.patch.object(network, "_run_change", return_value=1) as run_change, \
                mock.patch.object(network, "_restore_forwarding", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()):
            network.apply(condition)
        return list(run_change.call_args.args)

    def test_set_carries_the_keyword(self):
        self.assertIn("preserve_order", self._set_args(NetworkCondition(jitter="50ms", preserve_order=True)))

    def test_without_the_field_set_does_not(self):
        self.assertNotIn("preserve_order", self._set_args(NetworkCondition(jitter="50ms")))


class PreserveOrderQdiscTest(unittest.TestCase):
    def setUp(self):
        self.docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))

    def _netem_calls(self, *args: str) -> list[str]:
        result = self.docker.run("set", *args)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = (self.docker.state / "calls").read_text().splitlines()
        return [c for c in calls if "qdisc replace" in c and "netem" in c]

    def test_both_directions_get_the_rate(self):
        netems = self._netem_calls("jitter", "50ms", "preserve_order", "seed", "7")
        self.assertEqual(len(netems), 2, netems)
        self.assertTrue(all("rate 1gbit" in c for c in netems), netems)
        self.assertTrue(any(PUBLISHER_SIDE in c for c in netems), netems)

    def test_the_netem_leaf_under_a_cap_gets_it_too(self):
        netems = self._netem_calls("bandwidth", "3mbit", "delay", "30ms", "jitter", "10ms", "preserve_order")
        self.assertTrue(any("parent 1:10" in c and "rate 1gbit" in c for c in netems), netems)

    def test_without_the_keyword_no_netem_has_a_rate(self):
        netems = self._netem_calls("jitter", "50ms", "seed", "7")
        self.assertTrue(netems)
        self.assertFalse(any("rate" in c for c in netems), netems)

    def test_the_change_is_logged(self):
        self._netem_calls("jitter", "50ms", "preserve_order")
        self.assertIn("preserve_order=1", (self.docker.state / "net_log").read_text())


class Suite12Test(unittest.TestCase):
    def test_it_is_suite_3_with_every_jitter_phase_in_order(self):
        suite_3, = SUITES[3]
        suite_12, = SUITES[12]
        self.assertEqual(suite_12.protocols, suite_3.protocols)
        self.assertEqual([(p.label, p.duration_seconds) for p in suite_12.phases],
                         [(p.label, p.duration_seconds) for p in suite_3.phases])
        for in_order, original in zip(suite_12.phases, suite_3.phases):
            with self.subTest(phase=original.label):
                self.assertEqual(in_order.network.jitter, original.network.jitter)
                self.assertEqual(in_order.network.preserve_order, original.network.jitter != "0ms")


if __name__ == "__main__":
    unittest.main()
