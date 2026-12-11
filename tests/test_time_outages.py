"""Outages in time (loss_burst_ms): the link is cut for exponentially
distributed outages drawn from the phase's seed, so every lane of a run gets
the same ones, the time in outage averages the phase's loss, and the report
records the schedule the orchestrator applied."""
import contextlib
import io
import json
import pathlib
import statistics
import tempfile
import unittest
from unittest import mock

from benchmark import network, orchestrator, outages, report, seeding
from benchmark.outages import Outage
from benchmark.test_loader import SUITES, NetworkCondition, Phase, TestCase, _parse_test_file
from tests.test_applied_instant import PROTOCOL_KEY

WIFI = NetworkCondition(delay="30ms", loss="5%", loss_burst_ms=30)


class ScheduleTest(unittest.TestCase):
    def test_the_same_seed_draws_the_same_outages(self):
        self.assertEqual(outages.schedule(5, 30, 30, seed=7), outages.schedule(5, 30, 30, seed=7))
        self.assertNotEqual(outages.schedule(5, 30, 30, seed=7), outages.schedule(5, 30, 30, seed=8))

    def test_the_time_in_outage_and_the_outage_length_average_what_the_phase_asks(self):
        hour = 3600
        long_run = outages.schedule(5, 80, hour, seed=1)
        self.assertAlmostEqual(outages.time_in_outage_percent(long_run, hour), 5, delta=0.25)
        mean_ms = statistics.mean(outage.duration_us for outage in long_run) / outages.US_PER_MS
        self.assertAlmostEqual(mean_ms, 80, delta=4)

    def test_outages_are_in_order_apart_and_inside_the_phase(self):
        schedule = outages.schedule(10, 30, 30, seed=3)
        for earlier, later in zip(schedule, schedule[1:]):
            self.assertLessEqual(earlier.start_us + earlier.duration_us, later.start_us)
        self.assertGreater(schedule[0].start_us, 0)
        self.assertLessEqual(schedule[-1].start_us + schedule[-1].duration_us, 30 * outages.US_PER_S)
        self.assertTrue(all(outage.duration_us >= 1 for outage in schedule))

    def test_a_phase_without_loss_burst_ms_has_no_outages(self):
        self.assertEqual(outages.for_phase(NetworkCondition(delay="30ms", loss="5%"), 30, seed=1), [])

    def test_a_phase_with_loss_burst_ms_needs_a_seed(self):
        with self.assertRaises(ValueError):
            outages.for_phase(WIFI, 30, seed=None)

    def test_the_file_bandwidth_sh_reads_has_one_line_per_outage(self):
        self.assertEqual(outages.to_lines([Outage(1500, 30000), Outage(90000, 12)]), "1500 30000\n90000 12\n")


class LoaderTest(unittest.TestCase):
    def _load(self, network_text: str) -> NetworkCondition:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory, "77_suite.yaml")
            path.write_text(f"name: Outages\nphases:\n  - {{label: a, duration: 10, network: {network_text}}}\n")
            case, = _parse_test_file(path)
        return case.phases[0].network

    def test_loss_burst_ms_is_read(self):
        self.assertEqual(self._load("{delay: 30ms, loss: 5%, loss_burst_ms: 30}").loss_burst_ms, 30)

    def test_bad_values_fail_at_load(self):
        for network_text in ("{loss: 5%, loss_burst_ms: 0}", "{loss: 5%, loss_burst_ms: 2.5}",
                             "{loss: 5%, loss_burst_ms: true}", "{loss_burst_ms: 30}",
                             "{loss: 100%, loss_burst_ms: 30}", "{loss: 5%, loss_burst_ms: 30, loss_burst: 5}",
                             "{loss: 5%, loss_burst_ms: 30, disconnect: true}"):
            with self.subTest(network=network_text), self.assertRaises(ValueError):
                self._load(network_text)

    def test_test_2_2_cuts_the_link_in_wifi_and_cellular_outages(self):
        random_loss, in_time = SUITES[2]
        self.assertEqual((random_loss.id, in_time.id), ("2.1", "2.2"))
        self.assertEqual({phase.network.loss_burst_ms for phase in random_loss.phases}, {None})
        self.assertEqual([phase.network.loss_burst_ms for phase in in_time.phases], [None, 30, 30, 80, 80])


class NetworkArgsTest(unittest.TestCase):
    def test_set_passes_the_schedule_and_no_netem_loss(self):
        schedule = [Outage(1500, 30000), Outage(90000, 12)]
        written = {}

        def run_change(*args, label=None):
            written["args"] = args
            written["file"] = pathlib.Path(args[args.index("outages") + 1]).read_text()
            return 1

        with mock.patch.object(network, "_run_change", side_effect=run_change), \
                mock.patch.object(network, "_restore_forwarding", return_value=None), \
                contextlib.redirect_stdout(io.StringIO()):
            network.apply(WIFI, seed=9, outages=schedule)
        self.assertNotIn("loss", written["args"])
        self.assertIn("seed", written["args"])
        self.assertEqual(written["file"], "1500 30000\n90000 12\n")


class EveryLaneGetsTheSameOutagesTest(unittest.TestCase):
    CASE = TestCase("2.2", "Outages", [PROTOCOL_KEY],
                    [Phase("baseline", NetworkCondition(delay="30ms"), 10), Phase("cuts", WIFI, 30)],
                    seed=1234, seed_source=seeding.RANDOM)

    def _applied_outages(self) -> list[list[Outage]]:
        with mock.patch.object(network, "apply", return_value=1_000) as apply, \
                mock.patch.object(orchestrator.time, "sleep"), \
                contextlib.redirect_stdout(io.StringIO()):
            orchestrator._run_phases(mock.Mock(), self.CASE)
        return [call.kwargs["outages"] for call in apply.call_args_list]

    def test_two_lanes_get_the_same_outages_from_the_phase_seed(self):
        applied = self._applied_outages()
        self.assertEqual(applied, self._applied_outages())
        self.assertEqual(applied[0], [])
        self.assertEqual(applied[1], outages.schedule(5, 30, 30, seeding.phase_seed(1234, "2.2", 1)))

    def test_report_json_lists_the_outages_applied(self):
        applied = self._applied_outages()[1]
        payload = json.loads(report.to_json(self.CASE, {PROTOCOL_KEY: {"status": "ok", "phases": {}}}))
        baseline, cuts = payload["phases"]
        self.assertNotIn("outages_ms", baseline)
        self.assertEqual(cuts["network"]["loss_burst_ms"], 30)
        self.assertEqual(cuts["outages_ms"], [[o.start_us / 1000, o.duration_us / 1000] for o in applied])
        self.assertAlmostEqual(cuts["time_in_outage_pct"], outages.time_in_outage_percent(applied, 30), places=3)


if __name__ == "__main__":
    unittest.main()
