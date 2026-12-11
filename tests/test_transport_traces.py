"""The MoQ transport traces reach the services that write them, and stay off
unless the environment of the run asks for them."""
import pathlib
import re
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent

BINLOG = "MOQ_BINLOG_DIR"
STATS = "MOQ_PQ_THREADED_STATS"

# Who reads each variable. The benchmark service is the orchestrator's
# container: it has to carry them for the compose it runs per lane.
READERS = {
    BINLOG: ("moq-receiver", "benchmark"),
    STATS: ("moq-receiver", "moq-ffmpeg-publisher", "moq-obs-publisher", "benchmark"),
}


def _environment(service: dict) -> list[str]:
    return service.get("environment", [])


def _entry(environment: list[str], name: str) -> str | None:
    for entry in environment:
        if entry == name or entry.startswith(name + "="):
            return entry
    return None


class ComposeEnvironmentTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        compose = yaml.safe_load((ROOT / "docker-compose.yml").read_text())
        cls.services = compose["services"]

    def test_each_reader_receives_the_variable(self):
        for name, services in READERS.items():
            for service in services:
                with self.subTest(variable=name, service=service):
                    self.assertIsNotNone(_entry(_environment(self.services[service]), name))

    def test_no_service_turns_a_trace_on_by_itself(self):
        for name, services in READERS.items():
            for service in services:
                with self.subTest(variable=name, service=service):
                    self.assertEqual(_entry(_environment(self.services[service]), name), name)

    def test_no_other_service_receives_them(self):
        for service_name, service in self.services.items():
            for name, readers in READERS.items():
                if service_name in readers:
                    continue
                with self.subTest(variable=name, service=service_name):
                    self.assertIsNone(_entry(_environment(service), name))


class ReceiverSourceTest(unittest.TestCase):
    """The receiver installs the log only from MOQ_BINLOG_DIR, and logs every
    packet: picoquic stops after the first 100 at the default level."""

    @classmethod
    def setUpClass(cls):
        cls.source = (ROOT / "subscribers" / "moq" / "receiver.c").read_text()

    def _body(self, function: str) -> str:
        match = re.search(rf"^static \w+ {function}\([^)]*\)\n\{{\n(.*?)^\}}",
                          self.source, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(match, function)
        return match.group(1)

    def test_the_hook_is_installed_only_after_the_variable_is_read(self):
        body = self._body("configure_binary_log")
        self.assertIn(f'getenv("{BINLOG}")', body)
        unset_return = body.index("return true;")
        self.assertLess(unset_return, body.index("cfg->configure_quic "))

    def test_the_hook_logs_whole_connections(self):
        body = self._body("enable_binary_log")
        self.assertIn("picoquic_set_binlog(quic, directory)", body)
        self.assertIn("picoquic_set_log_level(quic, 1)", body)

    def test_configure_installs_it(self):
        self.assertIn("return configure_binary_log(cfg);", self._body("configure"))


class EntrypointTest(unittest.TestCase):
    def test_the_directory_is_created_only_when_asked_for(self):
        script = (ROOT / "subscribers" / "moq" / "entrypoint.sh").read_text()
        self.assertRegex(script, r'if \[ -n "\$MOQ_BINLOG_DIR" \]; then\n\s+mkdir -p "\$MOQ_BINLOG_DIR"')


if __name__ == "__main__":
    unittest.main()
