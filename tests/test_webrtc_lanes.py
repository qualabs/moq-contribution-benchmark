"""The WebRTC NACK lanes ask webrtc-receiver for the loss repair their names
say, every variable they set reaches the receiver and is read by it, and the
original WebRTC lanes still ask for none of it.

webrtc-receiver (subscribers/webrtc/webrtc-gstreamer) reads
WEBRTC_JITTER_BUFFER_MS, WEBRTC_NACK and WEBRTC_RTCP_RSIZE in
receiver_config.c. A lane picks them through Protocol.env, the orchestrator
exports them while the lane's compose runs, and docker-compose.yml hands them
to webrtc-receiver, which both WebRTC profiles share. Unset, the receiver runs
as it always did: a 0 ms jitter buffer, no NACK, compound RTCP.
"""
import contextlib
import io
import os
import pathlib
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

import yaml

from benchmark import orchestrator
from benchmark.protocols import PROTOCOLS
from benchmark.test_loader import NetworkCondition, Phase, TestCase

ROOT = pathlib.Path(__file__).resolve().parent.parent
RECEIVER_DIR = ROOT / "subscribers/webrtc/webrtc-gstreamer"

JITTER_BUFFER = "WEBRTC_JITTER_BUFFER_MS"
NACK = "WEBRTC_NACK"
RTCP_RSIZE = "WEBRTC_RTCP_RSIZE"
RECEIVER_VARIABLES = (JITTER_BUFFER, NACK, RTCP_RSIZE)

NACK_ENV = {JITTER_BUFFER: "200", NACK: "1", RTCP_RSIZE: "1"}
NEW_LANES = {
    "webrtc-ffmpeg-nack200": NACK_ENV,
    "webrtc-obs-nack200": NACK_ENV,
}
ORIGINAL_LANES = ("webrtc-ffmpeg", "webrtc-obs")

WEBRTC_LANES = {key: p for key, p in PROTOCOLS.items() if p.subscriber_container == "webrtc-receiver"}
NACK_LANE_KEY = re.compile(r"^webrtc-(ffmpeg|obs)-nack(\d+)$")


def _compose() -> dict:
    return yaml.safe_load((ROOT / "docker-compose.yml").read_text())


class NewLanesTest(unittest.TestCase):
    def test_each_new_lane_sets_exactly_its_environment(self):
        for key, env in NEW_LANES.items():
            with self.subTest(lane=key):
                self.assertIn(key, PROTOCOLS)
                self.assertEqual(PROTOCOLS[key].env, env)

    def test_each_new_lane_runs_its_publishers_profile_into_webrtc_receiver(self):
        for key in NEW_LANES:
            publisher = key.split("-")[1]
            base = PROTOCOLS[f"webrtc-{publisher}"]
            with self.subTest(lane=key):
                lane = PROTOCOLS[key]
                self.assertEqual(lane.profile, base.profile)
                self.assertEqual(lane.publisher_container, base.publisher_container)
                self.assertEqual(lane.subscriber_container, "webrtc-receiver")
                self.assertEqual(lane.csv_columns, base.csv_columns)
                self.assertEqual(lane.ready_timeout_seconds, base.ready_timeout_seconds)

    def test_each_new_lane_writes_to_a_directory_named_after_its_key(self):
        for key in NEW_LANES:
            with self.subTest(lane=key):
                self.assertEqual(PROTOCOLS[key].output_dir, key)

    def test_a_nack_lane_waits_as_long_as_its_key_says(self):
        nack_lanes = {k: NACK_LANE_KEY.match(k) for k in WEBRTC_LANES if NACK_LANE_KEY.match(k)}
        self.assertEqual(set(nack_lanes), set(NEW_LANES))
        for key, match in nack_lanes.items():
            with self.subTest(lane=key):
                env = PROTOCOLS[key].env
                self.assertEqual(env.get(JITTER_BUFFER), match.group(2))
                self.assertEqual(env.get(NACK), "1")

    def test_lanes_do_not_share_an_output_directory_or_a_name(self):
        output_dirs = [p.output_dir for p in PROTOCOLS.values()]
        names = [p.name for p in PROTOCOLS.values()]
        self.assertEqual(len(output_dirs), len(set(output_dirs)))
        self.assertEqual(len(names), len(set(names)))


class OriginalLanesUnchangedTest(unittest.TestCase):
    def test_the_original_webrtc_lanes_set_no_receiver_variable(self):
        for key in ORIGINAL_LANES:
            with self.subTest(lane=key):
                self.assertEqual(PROTOCOLS[key].env, {})

    def test_compose_gives_no_default_to_a_receiver_variable(self):
        # A default here would reach the original lanes too.
        entries = _compose()["services"]["webrtc-receiver"]["environment"]
        for name in RECEIVER_VARIABLES:
            with self.subTest(variable=name):
                self.assertIn(name, entries)

    def test_unset_the_receiver_keeps_a_zero_jitter_buffer(self):
        header = (RECEIVER_DIR / "receiver_config.h").read_text()
        self.assertRegex(header, r"#define RECEIVER_DEFAULT_JITTER_BUFFER_MS 0u\b")
        receiver = (RECEIVER_DIR / "receiver.c").read_text()
        self.assertIn('g_object_set(ctx->webrtcbin, "latency", ctx->config.jitter_buffer_ms, NULL);', receiver)

    def test_nack_and_reduced_size_rtcp_only_follow_the_config(self):
        receiver = (RECEIVER_DIR / "receiver.c").read_text()
        self.assertIn('if (ctx->config.nack && kind == GST_WEBRTC_KIND_VIDEO)\n        g_object_set(trans, "do-nack", TRUE, NULL);', receiver)
        self.assertIn("if (ctx->config.rtcp_rsize)\n        accept_rtcp_rsize(", receiver)
        self.assertEqual(receiver.count('"do-nack", TRUE'), 1)
        self.assertEqual(receiver.count("accept_rtcp_rsize("), 2)  # its definition and the one call

    def test_no_sdp_attribute_is_added_without_a_value(self):
        # webrtcbin turns the local answer into caps and g_utf8_validate()s each
        # attribute value with no NULL check (gstsdpmessage.c, GStreamer 1.24.2),
        # so a NULL value segfaults the receiver: a flag attribute gets "".
        receiver = (RECEIVER_DIR / "receiver.c").read_text()
        self.assertIn('gst_sdp_media_add_attribute(answer_media, "rtcp-rsize", "");', receiver)
        self.assertNotRegex(receiver, r"gst_sdp_media_add_attribute\([^;]*,\s*NULL\s*\)")



class JitterBufferStatsTest(unittest.TestCase):
    """Every lane's receiver logs each rtpjitterbuffer's "stats" once a second,
    so a run's log shows what ARQ asked for and got back even after a kill."""

    STATS_FIELDS = ("num-pushed", "num-lost", "num-late", "num-duplicates",
                    "rtx-count", "rtx-success-count", "rtx-per-packet", "rtx-rtt")

    def setUp(self):
        self.receiver = (RECEIVER_DIR / "receiver.c").read_text()

    def test_a_one_second_timer_on_the_main_loop_logs_the_stats(self):
        self.assertRegex(self.receiver, r"g_timeout_add_seconds\(1, on_jbstats_tick, &ctx\)")
        self.assertRegex(self.receiver, r"static gboolean on_jbstats_tick\([^)]*\) \{\n    log_all_jitterbuffer_stats\(")
        self.assertIn("return G_SOURCE_CONTINUE;", self.receiver)

    def test_each_line_is_flushed_so_a_killed_container_keeps_it(self):
        body = self.receiver.split("static void log_all_jitterbuffer_stats(", 1)[1].split("\n}\n", 1)[0]
        self.assertIn("fflush(stdout);", body)

    def test_it_reads_the_stats_property_and_each_field_by_name(self):
        self.assertIn('g_object_get(jitterbuffer, "stats", &stats, NULL);', self.receiver)
        for field in self.STATS_FIELDS:
            with self.subTest(field=field):
                self.assertIn(f'"{field}"', self.receiver)

    def test_the_line_has_its_tag_and_every_key(self):
        self.assertIn('"[JBSTATS] t_ns=', self.receiver)
        for key in ("session", "ssrc", "pushed", "lost", "late", "dup", "rtx", "rtx_ok", "rtx_per_pkt", "rtx_rtt_ns"):
            with self.subTest(key=key):
                self.assertRegex(self.receiver, rf" {key}=%")

    def test_the_jitter_buffers_are_kept_and_released(self):
        self.assertIn("g_ptr_array_add(ctx->jitterbuffers, gst_object_ref(jitterbuffer));", self.receiver)
        self.assertIn('G_CALLBACK(on_new_jitterbuffer), ctx);', self.receiver)
        # Dropped when the pipeline is rebuilt and at shutdown.
        self.assertEqual(self.receiver.count("forget_jitterbuffers("), 3)  # its definition and two calls
        self.assertIn("g_source_remove(ctx.jbstats_timer_id);", self.receiver)


class JitterBufferMediaTest(unittest.TestCase):
    """[JITTERBUFFER] and [JBSTATS] name the stream of their SSRC (video, audio
    or unknown), taken from the offer's a=ssrc lines before webrtcbin sees it."""

    def setUp(self):
        self.receiver = (RECEIVER_DIR / "receiver.c").read_text()

    def _body(self, signature):
        after = self.receiver.split(signature, 1)[1]
        return after.split("{\n", 1)[1].split("\n}\n", 1)[0]

    def test_both_log_lines_carry_the_media(self):
        self.assertRegex(self.receiver, r'"\[JITTERBUFFER\] session %u ssrc %u media=%s: ')
        self.assertRegex(self.receiver, r'"\[JBSTATS\] t_ns=[^\n]* ssrc=%u media=%s"')
        self.assertIn('return kind ? kind : "unknown";', self.receiver)

    def test_the_offer_is_indexed_before_webrtcbin_gets_it(self):
        body = self._body("void receiver_apply_offer(")
        self.assertIn("index_offer_ssrcs(ctx, sdp);", body)
        self.assertLess(body.index("index_offer_ssrcs(ctx, sdp);"),
                        body.index("gst_webrtc_session_description_new("))

    def test_the_table_is_read_and_written_under_the_lock(self):
        index = self._body("static void index_offer_ssrcs(")
        self.assertTrue(index.lstrip().startswith("g_mutex_lock(&ctx->jitterbuffers_lock);"))
        self.assertTrue(index.rstrip().endswith("g_mutex_unlock(&ctx->jitterbuffers_lock);"))
        self.assertIn("g_mutex_lock(&ctx->jitterbuffers_lock);\n    const gchar *media = media_of_ssrc(ctx, ssrc);\n"
                      "    g_mutex_unlock(&ctx->jitterbuffers_lock);", self.receiver)

    def test_the_table_is_created_and_released(self):
        self.assertIn("ctx.ssrc_media = g_hash_table_new(g_direct_hash, g_direct_equal);", self.receiver)
        self.assertIn("g_hash_table_unref(ctx.ssrc_media);", self.receiver)


class ReceiverGetsTheLaneEnvironmentTest(unittest.TestCase):
    def test_webrtc_receiver_runs_in_every_webrtc_lanes_profile(self):
        profiles = _compose()["services"]["webrtc-receiver"]["profiles"]
        for key, lane in WEBRTC_LANES.items():
            with self.subTest(lane=key):
                self.assertIn(lane.profile, profiles)

    def test_compose_hands_every_webrtc_lane_variable_to_the_receiver_and_the_runner(self):
        services = _compose()["services"]
        lane_variables = {name for lane in WEBRTC_LANES.values() for name in lane.env}
        self.assertEqual(lane_variables, set(RECEIVER_VARIABLES))
        for service in ("webrtc-receiver", "benchmark"):
            passed = {entry.split("=", 1)[0] for entry in services[service]["environment"]}
            for name in sorted(lane_variables):
                with self.subTest(service=service, variable=name):
                    self.assertIn(name, passed)

    def test_the_receiver_reads_every_webrtc_lane_variable(self):
        source = (RECEIVER_DIR / "receiver_config.c").read_text()
        read = set(re.findall(r'(?:getenv|parse_flag|parse_milliseconds)\("(WEBRTC_[A-Z_]+)"', source))
        for name in sorted({name for lane in WEBRTC_LANES.values() for name in lane.env}):
            with self.subTest(variable=name):
                self.assertIn(name, read)

    def test_the_image_builds_the_config_reader(self):
        dockerfile = (RECEIVER_DIR / "Dockerfile").read_text()
        for name in ("receiver_config.h", "receiver_config.c"):
            with self.subTest(file=name):
                self.assertIn(f"COPY subscribers/webrtc/webrtc-gstreamer/{name} .", dockerfile)
        self.assertRegex(dockerfile, r"-o webrtc-receiver [^\n]*\breceiver_config\.c\b")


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
            for name in RECEIVER_VARIABLES:
                os.environ.pop(name, None)
            with self.assertRaisesRegex(RuntimeError, "stop after compose up"):
                orchestrator._run_protocol(PROTOCOLS[key], test_case, pathlib.Path(root) / "run")
        return seen

    def test_compose_up_sees_exactly_the_lanes_webrtc_variables(self):
        expected = {**NEW_LANES, **{key: {} for key in ORIGINAL_LANES}}
        for key, env in expected.items():
            with self.subTest(lane=key):
                seen = self._environment_at_start(key)
                webrtc = {name: seen[name] for name in RECEIVER_VARIABLES if name in seen}
                self.assertEqual(webrtc, env)


def _c_compiler() -> list[str] | None:
    if os.environ.get("CC"):
        return shlex.split(os.environ["CC"])
    for name in ("cc", "gcc", "clang"):
        path = shutil.which(name)
        if path:
            return [path]
    return None


CONFIG_PROBE = r"""
#include "receiver_config.h"
#include <stdio.h>
int main(void) {
    ReceiverConfig config;
    const char *bad = NULL;
    if (!receiver_config_from_env(&config, &bad)) {
        printf("invalid %s\n", bad);
        return 0;
    }
    printf("latency=%u nack=%d rtcp_rsize=%d\n", config.jitter_buffer_ms, config.nack, config.rtcp_rsize);
    return 0;
}
"""


@unittest.skipUnless(_c_compiler(), "no C compiler (set CC to run it)")
class ReceiverConfigReaderTest(unittest.TestCase):
    """receiver_config.c built and run as it is in the image: what each lane's
    environment turns into."""

    @classmethod
    def setUpClass(cls):
        cls._dir = tempfile.TemporaryDirectory()
        probe = pathlib.Path(cls._dir.name) / "probe.c"
        probe.write_text(CONFIG_PROBE)
        cls._binary = pathlib.Path(cls._dir.name) / "probe"
        subprocess.run(
            [*_c_compiler(), "-std=c11", "-D_POSIX_C_SOURCE=200809L", "-Wall", "-Werror",
             f"-I{RECEIVER_DIR}", "-o", str(cls._binary), str(probe), str(RECEIVER_DIR / "receiver_config.c")],
            check=True, capture_output=True,
        )

    @classmethod
    def tearDownClass(cls):
        cls._dir.cleanup()

    def _read(self, env: dict[str, str]) -> str:
        clean = {k: v for k, v in os.environ.items() if k not in RECEIVER_VARIABLES}
        result = subprocess.run([str(self._binary)], env={**clean, **env}, check=True, capture_output=True, text=True)
        return result.stdout.strip()

    def test_the_original_lanes_get_no_jitter_buffer_no_nack_and_compound_rtcp(self):
        for key in ORIGINAL_LANES:
            with self.subTest(lane=key):
                self.assertEqual(self._read(PROTOCOLS[key].env), "latency=0 nack=0 rtcp_rsize=0")

    def test_the_nack_lanes_get_what_they_ask_for(self):
        for key in NEW_LANES:
            with self.subTest(lane=key):
                self.assertEqual(self._read(PROTOCOLS[key].env), "latency=200 nack=1 rtcp_rsize=1")

    def test_a_value_it_cannot_parse_is_refused_and_named(self):
        cases = {
            (JITTER_BUFFER, "200ms"), (JITTER_BUFFER, "-1"), (JITTER_BUFFER, "99999999999"),
            (NACK, "yes"), (NACK, "true"), (RTCP_RSIZE, "2"),
        }
        for name, value in sorted(cases):
            with self.subTest(variable=name, value=value):
                self.assertEqual(self._read({name: value}), f"invalid {name}")


if __name__ == "__main__":
    unittest.main()
