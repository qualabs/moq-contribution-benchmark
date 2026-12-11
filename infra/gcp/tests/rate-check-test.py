#!/usr/bin/env python3
"""Tests of infra/gcp/rate-check, through its command line.

  python3 -I tests/rate-check-test.py [-v]

Synthetic rounds are written under TMPDIR in the layout a round downloads
(<round>/rNN/aN/results/<test>_<ts>/<lane>/). The real-data smoke reads
round-state/bridge-r1 of this checkout (ROUND_STATE_ROOT overrides it)
and is skipped when it is not there.
"""

import json
import os
import statistics
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

GCP_DIR = Path(__file__).resolve().parent.parent
RATE_CHECK = GCP_DIR / "rate-check"
ROUND_STATE_ROOT = Path(os.environ.get("ROUND_STATE_ROOT", GCP_DIR / "round-state"))

T0_NS = 1_793_000_000_000_000_000
SECOND_NS = 1_000_000_000
HEADER = "ts_us,interface,role,rx_bytes,rx_packets,tx_bytes,tx_packets"

# Suite 2 at ad0c010, shortened: a baseline with the suite's 30 ms delay,
# then loss phases with the same delay.
SUITE_2 = [("baseline", 10, {"delay": "30ms"}), ("10% loss", 30, {"delay": "30ms", "loss": "10%"})]
SUITE_5 = [("Baseline", 20, {}), ("Disconnect", 5, {"loss": "100%"}), ("Recovery", 20, {})]


def network(spec: dict) -> dict:
    return {"rate": spec.get("rate"), "delay": spec.get("delay", "0ms"), "loss": spec.get("loss", "0%"),
            "jitter": spec.get("jitter", "0ms"), "disconnect": spec.get("disconnect", False)}


def windows(phases, start_ns):
    """[(label, duration, spec, start_ns, end_ns)] back to back."""
    out, at = [], start_ns
    for label, duration, spec in phases:
        out.append((label, duration, spec, at, at + duration * SECOND_NS))
        at += duration * SECOND_NS
    return out


def write_counters(path: Path, start_ns: int, end_ns: int, mbps_at, loss_at=lambda ns: 0.0, reset_at=None):
    """One publisher-net and one server-net row per second from start_ns to
    end_ns; mbps_at(ns) is the offered rate of the second that ends at ns."""
    rows, rx, tx, ns = [HEADER], 0, 0, start_ns
    while ns <= end_ns:
        if reset_at is not None and ns >= reset_at:
            rx, tx, reset_at = 0, 0, None
        ts_us = ns // 1000
        rows.append(f"{ts_us},eth0,publisher-net,{rx},0,0,0")
        rows.append(f"{ts_us},eth1,server-net,0,0,{tx},0")
        ns += SECOND_NS
        sent = int(mbps_at(ns) * 1e6 / 8)
        rx += sent
        tx += int(sent * (1 - loss_at(ns)))
    path.write_text("\n".join(rows) + "\n")


class Round:
    """A synthetic round: add cases, then point rate-check at self.results."""

    def __init__(self, root: Path, name: str = "r2-synth"):
        self.results = root / "results"
        self.round_dir = self.results / name

    def add_case(self, replica, test_id, lanes, phases=SUITE_2, attempt=1, start_ns=T0_NS, r1_layout=False,
                 counters=None, case_dir=None):
        """lanes: {lane_dir: mbps or callable(ns)}; counters: {lane_dir: kwargs
        of write_counters, or None for no csv}."""
        name = case_dir or f"test{test_id.replace('.', '-')}_Oct29_1200"
        case = self.round_dir / replica / f"a{attempt}" / "results" / name
        case.mkdir(parents=True)
        lane_names = {lane: f"Lane {lane}" for lane in lanes}
        phase_windows, timing, log = {}, {}, []
        at = start_ns
        for lane in lanes:
            phase_windows[lane] = windows(phases, at)
            at = phase_windows[lane][-1][4] + 60 * SECOND_NS
            log += ["", "=" * 60, f"  {lane_names[lane]}", "=" * 60, "  Starting...", ""]
            for label, duration, _, s, e in phase_windows[lane]:
                log += [f"  --- {label} ---", f"  Collecting data ({duration}s)... start_ns={s} (x)",
                        f"  Collecting data done. end_ns={e} (x)", ""]
        report_phases = []
        for i, (label, duration, spec) in enumerate(phases):
            phase = {"label": label, "network": network(spec), "duration_seconds": duration}
            by_lane = {lane_names[lane]: {"applied_epoch_ms": w[i][3] // 1_000_000,
                                          "start_epoch_ms": w[i][3] // 1_000_000,
                                          "end_epoch_ms": w[i][4] // 1_000_000}
                       for lane, w in phase_windows.items()}
            first = next(iter(by_lane.values()))
            phase.update(first)
            if not r1_layout:
                phase["timing_by_lane"] = by_lane
            report_phases.append(phase)
        (case / "report.json").write_text(json.dumps({
            "test_id": test_id, "csv_dirs": {n: lane for lane, n in lane_names.items()}, "phases": report_phases}))
        (case / "run.log").write_text("\n".join(log) + "\n")
        for lane, rate in lanes.items():
            (case / lane).mkdir()
            spec = (counters or {}).get(lane, {})
            if spec is None:
                continue
            mbps_at = rate if callable(rate) else (lambda ns, r=rate: r)
            w = phase_windows[lane]
            write_counters(case / lane / "interceptor-net.csv", w[0][3] - 5 * SECOND_NS, w[-1][4] + 5 * SECOND_NS,
                           mbps_at, **spec)
        return phase_windows


def run(*args):
    result = subprocess.run([sys.executable, "-I", str(RATE_CHECK), *map(str, args)],
                            capture_output=True, text=True)
    return result.returncode, result.stdout, result.stderr


def references_file(directory: Path, rates: dict) -> Path:
    path = directory / "rates.json"
    path.write_text(json.dumps({lane: {"mbps": mbps, "replicas": 1, "source_round": "r2-build-verify",
                                       "phase": "baseline"} for lane, mbps in rates.items()}))
    return path


class RateCheckTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="ratechk-")
        self.dir = Path(self._tmp.name)
        self.round = Round(self.dir)

    def tearDown(self):
        self._tmp.cleanup()

    def check(self, *extra, refs=None):
        refs = references_file(self.dir, refs or {"moq-obs": 4.0})
        out_json = self.dir / "check.json"
        code, out, err = run("check", "--results", self.round.results, "--references", refs, "--json", out_json, *extra)
        data = json.loads(out_json.read_text()) if out_json.exists() else None
        return code, out, err, data

    def statuses(self, data):
        return [(c["replica"], c["test"], c["lane"], c["status"]) for c in data["checks"]]

    def test_pass_within_tolerance(self):
        self.round.add_case("r01", "2", {"moq-obs": 4.36})  # +9 %
        code, out, err, data = self.check()
        self.assertEqual(code, 0, out + err)
        self.assertEqual(self.statuses(data), [("r01", "2", "moq-obs", "PASS")])
        self.assertAlmostEqual(data["checks"][0]["mbps"], 4.36, places=2)
        self.assertEqual(data["checks"][0]["phase"], "baseline")
        self.assertEqual(data["checks"][0]["window_source"], "report.json")
        self.assertIn("| r01 | 1 | 2 | moq-obs | baseline | 4.360 | 4.000 | 9.0 | PASS | - |", out)

    def test_repeat_above_tolerance(self):
        self.round.add_case("r01", "2", {"moq-obs": 4.44})  # +11 %
        code, out, err, data = self.check()
        self.assertEqual(code, 1, out + err)
        self.assertEqual(self.statuses(data), [("r01", "2", "moq-obs", "REPEAT")])
        self.assertAlmostEqual(data["checks"][0]["deviation"], 11.0, places=0)
        self.assertEqual(self.check("--report-only")[0], 0)

    def test_repeat_below_tolerance(self):
        self.round.add_case("r01", "2", {"moq-obs": 3.56})  # -11 %
        self.assertEqual(self.statuses(self.check()[3]), [("r01", "2", "moq-obs", "REPEAT")])

    def test_tolerance_flag(self):
        self.round.add_case("r01", "2", {"moq-obs": 4.28})  # +7 %
        self.assertEqual(self.statuses(self.check()[3])[0][3], "PASS")
        self.assertEqual(self.statuses(self.check("--tolerance", "5")[3])[0][3], "REPEAT")

    def test_no_data_without_counters(self):
        self.round.add_case("r01", "2", {"moq-obs": 4.0}, counters={"moq-obs": None})
        code, out, err, data = self.check()
        self.assertEqual(code, 1, out + err)
        self.assertEqual(self.statuses(data), [("r01", "2", "moq-obs", "NO-DATA")])
        self.assertEqual(data["checks"][0]["detail"], "no interceptor-net.csv")
        self.assertEqual(self.check("--report-only")[0], 0)

    def test_no_data_for_a_lane_without_reference_or_report(self):
        self.round.add_case("r01", "2", {"moq-obs": 4.0, "rtmp-obs": 0.5})
        code, _, _, data = self.check("--lanes", "moq-obs,rtmp-obs,webrtc-obs")
        self.assertEqual(code, 1)
        details = {c["lane"]: (c["status"], c["detail"]) for c in data["checks"]}
        self.assertEqual(details["moq-obs"][0], "PASS")
        self.assertEqual(details["rtmp-obs"], ("NO-DATA", "no reference for the lane"))
        self.assertEqual(details["webrtc-obs"][0], "NO-DATA")

    def test_no_data_for_a_missing_test(self):
        self.round.add_case("r01", "2", {"moq-obs": 4.0})
        code, _, _, data = self.check("--tests", "2,5")
        self.assertEqual(code, 1)
        self.assertIn(("r01", "5", "moq-obs", "NO-DATA"), self.statuses(data))
        self.assertIn(("r01", "2", "moq-obs", "PASS"), self.statuses(data))

    def test_no_data_on_counter_reset(self):
        w = self.round.add_case("r01", "2", {"moq-obs": 4.0}, counters={"moq-obs": {"reset_at": T0_NS + 5 * SECOND_NS}})
        self.assertEqual(w["moq-obs"][0][3], T0_NS)
        data = self.check()[3]
        self.assertEqual(self.statuses(data)[0][3], "NO-DATA")
        self.assertIn("reset", data["checks"][0]["detail"])

    def test_window_cut(self):
        # 4 Mbps inside the baseline window of moq-obs, 8 Mbps before it and
        # in the next phase: the whole file would give about 7.5 Mbps.
        start, end = T0_NS, T0_NS + 10 * SECOND_NS
        self.round.add_case("r01", "2", {"moq-obs": lambda ns: 4.0 if start < ns <= end else 8.0})
        data = self.check()[3]
        self.assertEqual(self.statuses(data)[0][3], "PASS")
        self.assertAlmostEqual(data["checks"][0]["mbps"], 4.0, places=2)
        loss = [p for p in data["phases"] if p["phase"] == "10% loss"][0]
        self.assertAlmostEqual(loss["offered_mbps"], 8.0, places=2)

    def test_delivered_over_offered(self):
        loss_start = T0_NS + 10 * SECOND_NS
        self.round.add_case("r01", "2", {"moq-obs": 4.0},
                            counters={"moq-obs": {"loss_at": lambda ns: 0.1 if ns > loss_start else 0.0}})
        phases = {p["phase"]: p for p in self.check()[3]["phases"]}
        self.assertAlmostEqual(phases["baseline"]["delivered_over_offered"], 1.0, places=3)
        self.assertAlmostEqual(phases["10% loss"]["delivered_over_offered"], 0.9, places=3)

    def test_checked_phase_is_the_first_without_impairment(self):
        phases = [("1% loss", 10, {"loss": "1%"}), ("jitter", 10, {"jitter": "5ms"}),
                  ("extra delay", 10, {"delay": "50ms"}), ("clean", 10, {})]
        clean_start = T0_NS + 30 * SECOND_NS
        self.round.add_case("r01", "3", {"moq-obs": lambda ns: 4.0 if ns > clean_start else 1.0}, phases=phases)
        data = self.check()[3]
        self.assertEqual(data["checks"][0]["phase"], "clean")
        self.assertAlmostEqual(data["checks"][0]["mbps"], 4.0, places=2)

    def test_a_cap_far_above_every_lane_is_no_impairment(self):
        """Suite 8's baseline caps at 100mbit, only to set up the htb its steps change."""
        phases = [("baseline", 10, {"rate": "100mbit", "delay": "30ms"}), ("3 Mbps", 10, {"rate": "3mbit", "delay": "30ms"}),
                  ("recovery", 10, {"rate": "6mbit", "delay": "30ms"})]
        self.round.add_case("r01", "8", {"moq-obs": 4.0}, phases=phases)
        data = self.check()[3]
        self.assertEqual([(c["phase"], c["status"]) for c in data["checks"]], [("baseline", "PASS")])

    def test_a_disconnect_does_not_set_the_base_delay(self):
        """Suite 10's second case: the disconnect is recorded with 0 ms of delay."""
        phases = [("Baseline", 10, {"delay": "30ms"}), ("Disconnect", 10, {"delay": "0ms", "disconnect": True}),
                  ("Recovery", 10, {"delay": "30ms"})]
        self.round.add_case("r01", "10.2", {"moq-obs": 4.0}, phases=phases)
        data = self.check()[3]
        self.assertEqual([(c["phase"], c["status"]) for c in data["checks"]], [("Baseline", "PASS")])

    def test_a_cap_near_the_send_rate_is_still_an_impairment(self):
        phases = [("49 Mbps", 10, {"rate": "49mbit"}), ("6 Mbps", 10, {"rate": "6mbit"})]
        self.round.add_case("r01", "8", {"moq-obs": 4.0}, phases=phases)
        data = self.check()[3]
        self.assertEqual([c["status"] for c in data["checks"]], ["NO-DATA"])

    def test_suite_5_checks_its_baseline(self):
        self.round.add_case("r01", "5.1", {"moq-obs": 4.0}, phases=SUITE_5)
        self.round.add_case("r01", "5.2", {"moq-obs": 4.0}, phases=SUITE_5)
        data = self.check("--tests", "5")[3]
        self.assertEqual([(c["test"], c["phase"], c["status"]) for c in data["checks"]],
                         [("5.1", "Baseline", "PASS"), ("5.2", "Baseline", "PASS")])

    def test_r1_layout_uses_each_lane_window_of_run_log(self):
        # The top-level timing of report.json is the first lane's: for the
        # second lane it points at a time when it sent 8 Mbps.
        second_start = T0_NS + (40 + 60) * SECOND_NS
        self.round.add_case("r01", "2", {"moq-obs": 1.0, "rtmp-obs": lambda ns: 0.5 if ns > second_start else 8.0},
                            r1_layout=True)
        data = self.check(refs={"moq-obs": 1.0, "rtmp-obs": 0.5})[3]
        checks = {c["lane"]: c for c in data["checks"]}
        self.assertEqual(checks["rtmp-obs"]["window_source"], "run.log")
        self.assertAlmostEqual(checks["rtmp-obs"]["mbps"], 0.5, places=2)
        self.assertEqual(checks["rtmp-obs"]["status"], "PASS")

    def test_references_take_the_median_of_the_replicas(self):
        for replica, mbps in (("r01", 3.0), ("r02", 4.0), ("r03", 10.0)):
            self.round.add_case(replica, "2", {"moq-obs": mbps, "rtmp-ffmpeg": 0.5})
        self.round.add_case("r01", "5.1", {"moq-obs": 7.0}, phases=SUITE_5)
        output = self.dir / "rates.json"
        code, out, err = run("references", "--results", self.round.results, "--test", "2", "--output", output)
        self.assertEqual(code, 0, out + err)
        rates = json.loads(output.read_text())
        self.assertAlmostEqual(rates["moq-obs"]["mbps"], 4.0, places=2)
        self.assertEqual(rates["moq-obs"]["replicas"], 3)
        self.assertEqual(len(rates["moq-obs"]["values"]), 3)  # 5.1 is not test 2
        self.assertIsNone(rates["moq-obs"]["case_spread_pct"])
        self.assertFalse(rates["moq-obs"]["case_spread_flag"])
        self.assertEqual(rates["moq-obs"]["source_round"], "r2-synth")
        self.assertEqual(rates["moq-obs"]["phase"], "baseline")
        self.assertAlmostEqual(rates["rtmp-ffmpeg"]["mbps"], 0.5, places=3)

    def test_references_report_a_lane_without_data(self):
        self.round.add_case("r01", "2", {"moq-obs": 4.0, "rtmp-obs": 0.5}, counters={"rtmp-obs": None})
        output = self.dir / "rates.json"
        code, out, _ = run("references", "--results", self.round.results, "--test", "2", "--output", output)
        self.assertEqual(code, 1)
        self.assertIn("NO-DATA: r01 rtmp-obs: 2: no interceptor-net.csv", out)
        self.assertEqual(sorted(json.loads(output.read_text())), ["moq-obs"])

    def suite_5_references(self, case_rates, *extra):
        """case_rates: {replica: (5.1 Mbps, 5.2 Mbps)} of moq-obs; references
        with the default test."""
        for replica, (first, second) in case_rates.items():
            self.round.add_case(replica, "5.1", {"moq-obs": first}, phases=SUITE_5)
            self.round.add_case(replica, "5.2", {"moq-obs": second}, phases=SUITE_5,
                                start_ns=T0_NS + 600 * SECOND_NS)
            self.round.add_case(replica, "2", {"moq-obs": 9.0})  # never part of a suite-5 reference
        output = self.dir / "rates.json"
        code, out, err = run("references", "--results", self.round.results, "--output", output, *extra)
        return code, out, err, json.loads(output.read_text())["moq-obs"]

    def test_references_default_to_suite_5_and_pool_both_cases(self):
        # 5.1: 4.00, 4.02, 4.10 (median 4.02); 5.2: 4.04, 4.06, 4.08 (median
        # 4.06). Pooled, the six values have median (4.04 + 4.06) / 2 = 4.05,
        # which neither case's median nor the median of the case medians
        # (4.04) gives.
        code, out, err, ref = self.suite_5_references(
            {"r01": (4.00, 4.04), "r02": (4.02, 4.08), "r03": (4.10, 4.06)})
        self.assertEqual(code, 0, out + err)
        self.assertEqual(ref["test"], "5")
        self.assertEqual(ref["phase"], "Baseline")
        self.assertEqual(ref["replicas"], 3)
        self.assertEqual(sorted(ref["values"]), sorted(f"r0{i}/a1/{c}" for c in ("5.1", "5.2") for i in (1, 2, 3)))
        self.assertAlmostEqual(ref["mbps"], 4.05, places=3)
        self.assertAlmostEqual(ref["cases"]["5.1"], 4.02, places=3)
        self.assertAlmostEqual(ref["cases"]["5.2"], 4.06, places=3)
        self.assertAlmostEqual(ref["case_spread_pct"], 0.04 / 4.02 * 100, places=2)
        self.assertFalse(ref["case_spread_flag"])
        self.assertNotIn("WARNING", out)
        self.assertIn("Round r2-synth, test 5 (cases 5.1, 5.2)", out)

    def test_references_flag_case_medians_more_than_2_percent_apart(self):
        # 4.00 and 4.10: 2.5 % of the lower; the reference is still the
        # pooled median, 4.05.
        code, out, err, ref = self.suite_5_references({"r01": (4.00, 4.10), "r02": (4.00, 4.10)})
        self.assertEqual(code, 0, out + err)
        self.assertAlmostEqual(ref["case_spread_pct"], 2.5, places=2)
        self.assertTrue(ref["case_spread_flag"])
        self.assertAlmostEqual(ref["mbps"], 4.05, places=3)
        self.assertIn("WARNING: moq-obs: the case medians differ by 2.5 % (over 2 %)", out)

    def test_references_do_not_flag_a_spread_under_2_percent(self):
        # 4.00 and 4.078: 1.95 % of the lower.
        code, out, err, ref = self.suite_5_references({"r01": (4.00, 4.078)})
        self.assertAlmostEqual(ref["case_spread_pct"], 1.95, places=1)
        self.assertFalse(ref["case_spread_flag"])
        self.assertNotIn("WARNING", out)

    def test_references_of_one_case(self):
        code, out, err, ref = self.suite_5_references({"r01": (4.00, 4.10)}, "--test", "5.1")
        self.assertEqual(code, 0, out + err)
        self.assertEqual(sorted(ref["values"]), ["r01/a1/5.1"])
        self.assertAlmostEqual(ref["mbps"], 4.00, places=3)
        self.assertIsNone(ref["case_spread_pct"])

    def test_references_report_a_replica_missing_a_case(self):
        self.round.add_case("r01", "5.1", {"moq-obs": 4.0}, phases=SUITE_5)
        self.round.add_case("r01", "5.2", {"moq-obs": 4.0}, phases=SUITE_5)
        self.round.add_case("r02", "5.1", {"moq-obs": 4.0}, phases=SUITE_5)
        output = self.dir / "rates.json"
        code, out, _ = run("references", "--results", self.round.results, "--output", output)
        self.assertEqual(code, 1)
        self.assertIn("NO-DATA: r02 *: no case 5.2", out)
        self.assertEqual(len(json.loads(output.read_text())["moq-obs"]["values"]), 3)

    def test_ledger_selects_the_succeeded_attempt(self):
        self.round.add_case("r01", "2", {"moq-obs": 4.0}, attempt=1)
        self.round.add_case("r01", "2", {"moq-obs": 9.0}, attempt=2)
        ledger = self.dir / "ledger.json"
        ledger.write_text(json.dumps({"replicas": {"r01": {"attempts": [
            {"attempt": 1, "outcome": "succeeded"}, {"attempt": 2, "outcome": "failed"}]}}}))
        self.assertEqual(self.statuses(self.check("--ledger", ledger)[3])[0][3], "PASS")
        self.assertEqual(self.statuses(self.check()[3])[0][3], "REPEAT")  # without it: the last attempt

    def test_bad_references_exit_2(self):
        self.round.add_case("r01", "2", {"moq-obs": 4.0})
        bad = self.dir / "bad.json"
        bad.write_text("[]")
        self.assertEqual(run("check", "--results", self.round.results, "--references", bad)[0], 2)


BRIDGE_R1 = ROUND_STATE_ROOT / "bridge-r1" / "results"


@unittest.skipUnless(BRIDGE_R1.is_dir(), f"{BRIDGE_R1} is not there")
class BridgeR1SmokeTest(unittest.TestCase):
    """bridge-r1 (R1's harness: windows from run.log) against the medians of
    the bridge round's result report (2026-10-27), section 3, computed by another
    script (lines 158, 159, 173 and 176 there)."""

    def references(self, *extra):
        with tempfile.TemporaryDirectory(prefix="ratechk-") as tmp:
            output = Path(tmp) / "rates.json"
            code, out, err = run("references", "--results", BRIDGE_R1, "--output", output, *extra)
            self.assertEqual(code, 0, out + err)
            return json.loads(output.read_text()), out

    def test_suite_1_baseline(self):
        rates, _ = self.references("--test", "1")
        for lane, expected in (("moq-direct", 0.347), ("rtmp", 0.500), ("srt-0", 0.418), ("srt-125", 0.419)):
            self.assertAlmostEqual(rates[lane]["mbps"], expected, delta=0.0015, msg=lane)

    def test_suite_2_baseline(self):
        rates, _ = self.references("--test", "2")
        for lane, expected in (("moq-direct", 0.340), ("rtmp", 0.493), ("srt-0", 0.409), ("srt-125", 0.420)):
            self.assertAlmostEqual(rates[lane]["mbps"], expected, delta=0.0015, msg=lane)

    def test_suite_5_references(self):
        """The case medians against the 5.1 and 5.2 rows of the same table;
        the pooled median, of 20 values, between them; no flag."""
        rates, out = self.references()
        for lane, first, second in (("moq-direct", 0.345, 0.345), ("rtmp", 0.499, 0.501),
                                    ("srt-0", 0.417, 0.417), ("srt-125", 0.420, 0.422)):
            entry = rates[lane]
            self.assertEqual(entry["test"], "5", lane)
            self.assertEqual(len(entry["values"]), 20, lane)
            self.assertAlmostEqual(entry["cases"]["5.1"], first, delta=0.0015, msg=lane)
            self.assertAlmostEqual(entry["cases"]["5.2"], second, delta=0.0015, msg=lane)
            low, high = sorted(entry["cases"].values())
            self.assertTrue(low <= entry["mbps"] <= high, lane)
            self.assertFalse(entry["case_spread_flag"], lane)
        self.assertNotIn("WARNING", out)
        if os.environ.get("RATE_CHECK_SMOKE_VERBOSE"):
            print(out, file=sys.stderr)

    def test_suites_1_2_3_5_against_suite_5_references(self):
        """Every baseline of tests 1, 2, 3 and 5 within 10 % of S5's
        references; S2's 30 ms baseline sends less than S5's 0 ms one (0.340
        against 0.345 Mbps in moq-direct, 0.409 against 0.417 in srt-0, in the
        table), so its median deviation is negative."""
        lanes = ["moq-direct", "rtmp", "srt-0", "srt-125"]
        with tempfile.TemporaryDirectory(prefix="ratechk-") as tmp:
            refs, out_json = Path(tmp) / "rates.json", Path(tmp) / "check.json"
            self.assertEqual(run("references", "--results", BRIDGE_R1, "--output", refs)[0], 0)
            code, out, err = run("check", "--results", BRIDGE_R1, "--references", refs, "--lanes", ",".join(lanes),
                                 "--tests", "1,2,3,5", "--ledger", BRIDGE_R1.parent / "ledger.json",
                                 "--json", out_json)
            data = json.loads(out_json.read_text())
        self.assertEqual(code, 0, out + err)
        self.assertEqual(data["counts"], {"PASS": 200, "REPEAT": 0, "NO-DATA": 0})
        for lane in ("moq-direct", "rtmp", "srt-0"):
            deviations = [c["deviation"] for c in data["checks"] if c["test"] == "2" and c["lane"] == lane]
            self.assertTrue(-3.0 < statistics.median(deviations) < -0.5, (lane, statistics.median(deviations)))


if __name__ == "__main__":
    unittest.main()
