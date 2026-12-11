"""The MoQ lanes ask the receiver for what their names say, and every
variable they set reaches moq-receiver and is read by it.

The receiver states the group order and the delivery timeouts on each media
track (subscribers/moq/session_flow.c). A lane picks them through
Protocol.env, the orchestrator exports them while the lane's compose runs,
and docker-compose.yml hands them to moq-receiver, which both MoQ profiles
share. OBJECT and SUBGROUP are separate MOQT parameters, so a lane named for
one must not set the other.
"""
import contextlib
import io
import os
import pathlib
import re
import tempfile
import unittest
from unittest import mock

import yaml

from benchmark import orchestrator
from benchmark.protocols import PROTOCOLS
from benchmark.test_loader import NetworkCondition, Phase, TestCase

ROOT = pathlib.Path(__file__).resolve().parent.parent

OBJECT_TIMEOUT = "MOQ_OBJECT_DELIVERY_TIMEOUT_MS"
SUBGROUP_TIMEOUT = "MOQ_SUBGROUP_DELIVERY_TIMEOUT_MS"
GROUP_ORDER = "MOQ_GROUP_ORDER"

# The lanes of the subgroup timeout and the ascending OBS lane, with the
# exact environment each one sets.
NEW_LANES = {
    "moq-obs-inf-asc": {GROUP_ORDER: "asc"},
    "moq-ffmpeg-sg125": {SUBGROUP_TIMEOUT: "125", GROUP_ORDER: "desc"},
    "moq-obs-sg125": {SUBGROUP_TIMEOUT: "125", GROUP_ORDER: "desc"},
    "moq-ffmpeg-sg2000": {SUBGROUP_TIMEOUT: "2000", GROUP_ORDER: "desc"},
    "moq-obs-sg2000": {SUBGROUP_TIMEOUT: "2000", GROUP_ORDER: "desc"},
}

# The OBJECT timeout lanes for OBS (125, 500 and 2000 ms), the 2000 ms one for FFmpeg, and the
# descending lanes with no timeout, with the exact environment each one sets.
OBJECT_TIMEOUT_LANES = {
    "moq-ffmpeg-inf": {GROUP_ORDER: "desc"},
    "moq-obs-inf": {GROUP_ORDER: "desc"},
    "moq-ffmpeg-2000": {OBJECT_TIMEOUT: "2000", GROUP_ORDER: "desc"},
    "moq-obs-125": {OBJECT_TIMEOUT: "125", GROUP_ORDER: "desc"},
    "moq-obs-2000": {OBJECT_TIMEOUT: "2000", GROUP_ORDER: "desc"},
    "moq-obs-500": {OBJECT_TIMEOUT: "500", GROUP_ORDER: "desc"},
}

ADDED_LANES = {**NEW_LANES, **OBJECT_TIMEOUT_LANES}

# The round that compares no timeout with an OBJECT timeout of 125 and
# 2000 ms, newest group first, on each publisher. moq-ffmpeg-125 predates it.
OBJECT_TIMEOUT_ROUND = {
    "moq-ffmpeg-inf": {GROUP_ORDER: "desc"},
    "moq-ffmpeg-125": {OBJECT_TIMEOUT: "125", GROUP_ORDER: "desc"},
    "moq-ffmpeg-2000": {OBJECT_TIMEOUT: "2000", GROUP_ORDER: "desc"},
    "moq-obs-inf": {GROUP_ORDER: "desc"},
    "moq-obs-125": {OBJECT_TIMEOUT: "125", GROUP_ORDER: "desc"},
    "moq-obs-2000": {OBJECT_TIMEOUT: "2000", GROUP_ORDER: "desc"},
}

MOQ_LANES = {key: p for key, p in PROTOCOLS.items() if p.subscriber_container == "moq-receiver"}

# moq-<publisher>-<ms> and moq-<publisher>-<ms>-asc: the OBJECT timeout lanes.
OBJECT_LANE_KEY = re.compile(r"^moq-(ffmpeg|obs)-(\d+)(-asc)?$")
# moq-<publisher>-inf and moq-<publisher>-inf-asc: no timeout.
NO_TIMEOUT_LANE_KEY = re.compile(r"^moq-(ffmpeg|obs)-inf(-asc)?$")
SUBGROUP_LANE_KEY = re.compile(r"^moq-(ffmpeg|obs)-sg(\d+)(-asc)?$")


def _compose() -> dict:
    return yaml.safe_load((ROOT / "docker-compose.yml").read_text())


class NewLanesTest(unittest.TestCase):
    def test_each_new_lane_sets_exactly_its_environment(self):
        for key, env in ADDED_LANES.items():
            with self.subTest(lane=key):
                self.assertIn(key, PROTOCOLS)
                self.assertEqual(PROTOCOLS[key].env, env)

    def test_each_new_lane_runs_its_publishers_profile_into_moq_receiver(self):
        for key in ADDED_LANES:
            publisher = key.split("-")[1]
            with self.subTest(lane=key):
                lane = PROTOCOLS[key]
                self.assertEqual(lane.profile, f"moq-{publisher}")
                self.assertEqual(lane.publisher_container, f"moq-{publisher}-publisher")
                self.assertEqual(lane.subscriber_container, "moq-receiver")
                self.assertEqual(lane.csv_columns, PROTOCOLS[f"moq-{publisher}"].csv_columns)
                self.assertEqual(lane.ready_timeout_seconds, PROTOCOLS[f"moq-{publisher}"].ready_timeout_seconds)

    def test_each_new_lane_writes_to_a_directory_named_after_its_key(self):
        for key in ADDED_LANES:
            with self.subTest(lane=key):
                self.assertEqual(PROTOCOLS[key].output_dir, key)

    def test_the_object_timeout_round_lanes_set_what_the_round_compares(self):
        for key, env in OBJECT_TIMEOUT_ROUND.items():
            with self.subTest(lane=key):
                self.assertEqual(PROTOCOLS[key].env, env)

    def test_the_base_lanes_still_send_no_group_order_and_no_timeout(self):
        # Left to the receiver's default, the order is the publisher's: that
        # is why the round runs the -inf lanes and not these.
        self.assertEqual(PROTOCOLS["moq-ffmpeg"].env, {})
        self.assertEqual(PROTOCOLS["moq-obs"].env, {})
        self.assertEqual(PROTOCOLS["moq-ffmpeg-inf-asc"].env, {GROUP_ORDER: "asc"})

    def test_lanes_do_not_share_an_output_directory_or_a_name(self):
        # report.py keys its tables by Protocol.name, and each lane's CSVs go
        # to its output_dir: a repeat would overwrite another lane.
        output_dirs = [p.output_dir for p in PROTOCOLS.values()]
        names = [p.name for p in PROTOCOLS.values()]
        self.assertEqual(len(output_dirs), len(set(output_dirs)))
        self.assertEqual(len(names), len(set(names)))


class ObjectAndSubgroupTimeoutsTest(unittest.TestCase):
    def test_no_lane_sets_both_timeouts(self):
        for key, lane in MOQ_LANES.items():
            with self.subTest(lane=key):
                self.assertFalse(OBJECT_TIMEOUT in lane.env and SUBGROUP_TIMEOUT in lane.env, lane.env)

    def test_a_subgroup_lane_sets_the_subgroup_timeout_its_key_names(self):
        subgroup_lanes = {k: SUBGROUP_LANE_KEY.match(k) for k in MOQ_LANES if SUBGROUP_LANE_KEY.match(k)}
        self.assertEqual(len(subgroup_lanes), 4)
        for key, match in subgroup_lanes.items():
            with self.subTest(lane=key):
                env = PROTOCOLS[key].env
                self.assertEqual(env.get(SUBGROUP_TIMEOUT), match.group(2))
                self.assertNotIn(OBJECT_TIMEOUT, env)
                self.assertEqual(env.get(GROUP_ORDER), "asc" if match.group(3) else "desc")

    def test_the_object_lanes_set_only_the_object_timeout_their_key_names(self):
        object_lanes = {k: OBJECT_LANE_KEY.match(k) for k in MOQ_LANES if OBJECT_LANE_KEY.match(k)}
        # 13 for FFmpeg (70 to 4000 descending, 70 to 4000 but 2000
        # ascending) and 3 for OBS (125, 500 and 2000 descending).
        self.assertEqual(len(object_lanes), 16)
        for key, match in object_lanes.items():
            with self.subTest(lane=key):
                self.assertEqual(PROTOCOLS[key].env, {
                    OBJECT_TIMEOUT: match.group(2),
                    GROUP_ORDER: "asc" if match.group(3) else "desc",
                })

    def test_a_no_timeout_lane_states_its_group_order(self):
        # "inf" with no suffix is descending on the wire, not by a default.
        no_timeout_lanes = {k: NO_TIMEOUT_LANE_KEY.match(k) for k in MOQ_LANES if NO_TIMEOUT_LANE_KEY.match(k)}
        self.assertEqual(len(no_timeout_lanes), 4)
        for key, match in no_timeout_lanes.items():
            with self.subTest(lane=key):
                self.assertEqual(PROTOCOLS[key].env, {GROUP_ORDER: "asc" if match.group(2) else "desc"})

    def test_a_lane_without_a_timeout_in_its_key_sets_none(self):
        for key, lane in MOQ_LANES.items():
            if OBJECT_LANE_KEY.match(key) or SUBGROUP_LANE_KEY.match(key):
                continue
            with self.subTest(lane=key):
                self.assertNotIn(OBJECT_TIMEOUT, lane.env)
                self.assertNotIn(SUBGROUP_TIMEOUT, lane.env)


class ReceiverGetsTheLaneEnvironmentTest(unittest.TestCase):
    def test_moq_receiver_runs_in_every_moq_lanes_profile(self):
        profiles = _compose()["services"]["moq-receiver"]["profiles"]
        for key, lane in MOQ_LANES.items():
            with self.subTest(lane=key):
                self.assertIn(lane.profile, profiles)

    def test_compose_hands_every_moq_lane_variable_to_the_receiver_and_the_runner(self):
        services = _compose()["services"]
        lane_variables = {name for lane in MOQ_LANES.values() for name in lane.env}
        self.assertIn(SUBGROUP_TIMEOUT, lane_variables)
        self.assertIn(OBJECT_TIMEOUT, lane_variables)
        for service in ("moq-receiver", "benchmark"):
            passed = {entry.split("=", 1)[0] for entry in services[service]["environment"]}
            for name in sorted(lane_variables):
                with self.subTest(service=service, variable=name):
                    self.assertIn(name, passed)

    def test_the_receiver_reads_every_moq_lane_variable(self):
        source = (ROOT / "subscribers/moq/session_flow.c").read_text()
        read = set(re.findall(r'(?:getenv|env_u64)\("(MOQ_[A-Z_]+)"', source))
        self.assertIn("MOQ_ACCEPT_FILTER", read)
        for name in sorted({name for lane in MOQ_LANES.values() for name in lane.env}):
            with self.subTest(variable=name):
                self.assertIn(name, read)


class ReceiverLogsSubgroupResetsTest(unittest.TestCase):
    """A delivery timeout's expiry is the publisher resetting the subgroup's
    stream (error 2); the receiver logs every reset so a run counts them."""

    def setUp(self):
        self.source = (ROOT / "subscribers/moq/session_flow.c").read_text()

    def test_the_event_switch_handles_subgroup_reset(self):
        switch = self.source[self.source.index("static void handle_event("):]
        switch = switch[: switch.index("void session_flow_pump(")]
        self.assertRegex(switch, r"case MOQ_EVENT_SUBGROUP_RESET:\s*\n\s*log_subgroup_reset\(event\);")

    def test_the_log_line_names_group_subgroup_error_and_last_object(self):
        body = self.source[self.source.index("static void log_subgroup_reset("):]
        body = body[: body.index("static void handle_event(")]
        for field in ("group=", "subgroup=", "error=", "last_object="):
            with self.subTest(field=field):
                self.assertIn(field, body)
        self.assertIn("subgroup reset:", body)

    def test_last_object_is_read_only_when_the_detail_covers_it(self):
        body = self.source[self.source.index("static void log_subgroup_reset("):]
        body = body[: body.index("static void handle_event(")]
        self.assertIn("offsetof(moq_subgroup_reset_event_t, last_object_id)", body)
        self.assertIn("event->detail_size >= last_end", body)


class OrchestratorExportsTheLaneEnvironmentTest(unittest.TestCase):
    """The lane's variables are in the environment `compose up` inherits, and
    only that lane's."""

    def _environment_at_start(self, key: str) -> dict[str, str]:
        seen: dict[str, str] = {}

        def start(_protocol, _log_file):
            seen.update(os.environ)

        def stop_here(_container):
            raise RuntimeError("stop after compose up")

        test_case = TestCase("1.1", "Lane env", [key], [Phase("Baseline", NetworkCondition(), 1)])
        with tempfile.TemporaryDirectory() as root, \
                contextlib.redirect_stdout(io.StringIO()), \
                mock.patch.dict(os.environ), \
                mock.patch.multiple(
                    orchestrator,
                    PROJECT_ROOT=root,
                    _host_root=root,
                    _stop_all=mock.DEFAULT,
                    _start=start,
                    _start_log_collection=mock.DEFAULT,
                    _wait_for_container=stop_here,
                    _stop_containers=mock.DEFAULT,
                    _stop_log_collection=lambda _proc, log_file: log_file.close(),
                    _stop_profile=mock.DEFAULT,
                ), \
                mock.patch.object(orchestrator.network, "reset"):
            for name in (OBJECT_TIMEOUT, SUBGROUP_TIMEOUT, GROUP_ORDER):
                os.environ.pop(name, None)
            with self.assertRaisesRegex(RuntimeError, "stop after compose up"):
                orchestrator._run_protocol(PROTOCOLS[key], test_case, pathlib.Path(root) / "run")
        return seen

    def test_compose_up_sees_exactly_the_lanes_moq_variables(self):
        for key, env in {**ADDED_LANES, **OBJECT_TIMEOUT_ROUND}.items():
            with self.subTest(lane=key):
                seen = self._environment_at_start(key)
                moq = {name: seen[name] for name in (OBJECT_TIMEOUT, SUBGROUP_TIMEOUT, GROUP_ORDER) if name in seen}
                self.assertEqual(moq, env)


if __name__ == "__main__":
    unittest.main()
