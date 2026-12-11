"""One seed per execution: it is resolved once, recorded in the report, and
every phase's netem sequence (loss, jitter) derives from it, so every lane of
a run sees the same network and a run can be repeated."""
import contextlib
import io
import json
import pathlib
import tempfile
import unittest
from unittest import mock

from benchmark import network, orchestrator, report, seeding
from benchmark.test_loader import NetworkCondition, Phase, TestCase, _parse_test_file
from tests.test_applied_instant import PROTOCOL_KEY

BURSTS = NetworkCondition(delay="30ms", loss="3%", loss_burst=5)


class SeedTest(unittest.TestCase):
    def test_the_command_line_wins_then_the_suite_then_the_draw(self):
        self.assertEqual(seeding.resolve(5, 6, 7), (5, seeding.CLI))
        self.assertEqual(seeding.resolve(None, 6, 7), (6, seeding.SUITE))
        self.assertEqual(seeding.resolve(None, None, 7), (7, seeding.RANDOM))

    def test_a_phase_seed_depends_on_the_run_the_test_and_the_phase(self):
        seed = seeding.phase_seed(42, "9", 1)
        self.assertEqual(seed, seeding.phase_seed(42, "9", 1))
        self.assertNotEqual(seed, seeding.phase_seed(42, "9", 2))
        self.assertNotEqual(seed, seeding.phase_seed(42, "9.1", 1))
        self.assertNotEqual(seed, seeding.phase_seed(43, "9", 1))
        self.assertLess(seed, seeding.SEED_LIMIT)

    def test_the_description_says_how_to_repeat_the_run(self):
        self.assertIn("--seed 1234", seeding.describe(1234, seeding.RANDOM))


class LoaderTest(unittest.TestCase):
    def _load(self, text: str) -> list[TestCase]:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory, "77_suite.yaml")
            path.write_text(text)
            return _parse_test_file(path)

    def test_the_suite_seed_and_the_burst_loss_are_read(self):
        case, = self._load(
            "name: Bursts\nseed: 1234\nphases:\n"
            "  - {label: a, duration: 10, network: {delay: 30ms, loss: 3%, loss_burst: 5}}\n"
        )
        self.assertEqual((case.seed, case.seed_source), (1234, seeding.SUITE))
        self.assertEqual(case.phases[0].network.loss_burst, 5)

    def test_a_burst_takes_a_loss_up_to_where_tc_takes_it(self):
        """netem's gemodel p = loss / (N (1 - loss)) reaches 100% at loss = N/(N+1)."""
        for network_text in ("{loss: 50%, loss_burst: 1}", "{loss: 83.3%, loss_burst: 5}"):
            with self.subTest(network=network_text):
                self._load(f"name: Edge\nphases:\n  - {{label: a, duration: 10, network: {network_text}}}\n")

    def test_a_suite_without_a_seed_leaves_it_to_the_runner(self):
        case, = self._load("name: Plain\nphases:\n  - {label: a, duration: 10}\n")
        self.assertIsNone(case.seed)

    def test_bad_values_fail_at_load(self):
        for network_text in ("{loss: 3%, loss_burst: 0}", "{loss_burst: 5}", "{loss: 3%, loss_burst: 2.5}",
                             "{loss: 3, loss_burst: 5}", "{loss: 100%, loss_burst: 5}",
                             "{loss: 90%, loss_burst: 5}", "{loss: 50.1%, loss_burst: 1}"):
            with self.subTest(network=network_text), self.assertRaises(ValueError):
                self._load(f"name: Bad\nphases:\n  - {{label: a, duration: 10, network: {network_text}}}\n")
        with self.assertRaises(ValueError):
            self._load("name: Bad\nseed: -1\nphases:\n  - {label: a, duration: 10}\n")


class NetworkArgsTest(unittest.TestCase):
    def _set_args(self, condition: NetworkCondition, seed: int) -> list[tuple[str, str]]:
        with mock.patch.object(network, "_run_change", return_value=1) as run_change, \
                mock.patch.object(network, "_restore_forwarding", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()):
            network.apply(condition, seed=seed)
        args = run_change.call_args.args
        self.assertEqual(args[0], "set")
        return list(zip(args, args[1:]))

    def test_set_carries_the_seed_and_the_burst(self):
        args = self._set_args(BURSTS, seed=99)
        self.assertIn(("loss_burst", "5"), args)
        self.assertIn(("seed", "99"), args)

    def test_a_jitter_phase_carries_the_seed_too(self):
        args = self._set_args(NetworkCondition(jitter="50ms"), seed=7)
        self.assertIn(("jitter", "50ms"), args)
        self.assertIn(("seed", "7"), args)


class EveryLaneGetsThePhaseSeedTest(unittest.TestCase):
    """The seed netem gets comes from the run, the test and the phase, never
    from the lane, so every lane of a run draws the same sequence."""

    def _applied_seeds(self) -> list[int]:
        case = TestCase("2", "Bursts", [PROTOCOL_KEY],
                        [Phase("a", BURSTS, 30), Phase("b", NetworkCondition(jitter="50ms"), 30)], seed=1234)
        with mock.patch.object(network, "apply", return_value=1_000) as apply, \
                mock.patch.object(orchestrator.time, "sleep"), \
                contextlib.redirect_stdout(io.StringIO()):
            orchestrator._run_phases(mock.Mock(), case)
        return [call.kwargs["seed"] for call in apply.call_args_list]

    def test_two_lanes_get_the_same_seeds(self):
        self.assertEqual(self._applied_seeds(), self._applied_seeds())

    def test_each_phase_gets_its_own_seed(self):
        self.assertEqual(self._applied_seeds(),
                         [seeding.phase_seed(1234, "2", 0), seeding.phase_seed(1234, "2", 1)])


class ReportRecordsTheSeedTest(unittest.TestCase):
    CASE = TestCase("2", "Bursts", [PROTOCOL_KEY], [Phase("a", BURSTS, 5)],
                    tracks="video", seed=1234, seed_source=seeding.RANDOM)
    RESULTS = {PROTOCOL_KEY: {"status": "ok", "phases": {}}}

    def test_report_json_carries_the_seed_and_each_phase_seed(self):
        payload = json.loads(report.to_json(self.CASE, self.RESULTS))
        self.assertEqual((payload["seed"], payload["seed_source"]), (1234, seeding.RANDOM))
        self.assertEqual(payload["phases"][0]["seed"], seeding.phase_seed(1234, "2", 0))
        self.assertEqual(payload["phases"][0]["network"]["loss_burst"], 5)

    def test_report_md_opens_with_the_seed(self):
        lines = report.to_markdown(self.CASE, self.RESULTS).splitlines()
        self.assertTrue(lines[2].startswith("**Seed:** 1234"), lines[:4])


if __name__ == "__main__":
    unittest.main()
