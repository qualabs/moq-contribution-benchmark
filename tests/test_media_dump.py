"""MEDIA_DUMP=all makes every test case save the received media, which only the
suites with dump: true do by themselves."""
import pathlib
import re
import unittest

from benchmark.runner import media_dump_override

ROOT = pathlib.Path(__file__).resolve().parent.parent


class MediaDumpOverrideTest(unittest.TestCase):
    def test_all_turns_the_dump_on(self):
        self.assertTrue(media_dump_override({"MEDIA_DUMP": "all"}))

    def test_unset_or_empty_keeps_each_suite_s_choice(self):
        self.assertFalse(media_dump_override({}))
        self.assertFalse(media_dump_override({"MEDIA_DUMP": ""}))

    def test_any_other_value_is_refused(self):
        with self.assertRaises(ValueError):
            media_dump_override({"MEDIA_DUMP": "true"})

    def test_the_benchmark_service_hands_it_to_the_orchestrator(self):
        compose = (ROOT / "docker-compose.yml").read_text()
        self.assertRegex(compose, re.compile(r"^ *- MEDIA_DUMP$", re.MULTILINE))


if __name__ == "__main__":
    unittest.main()
