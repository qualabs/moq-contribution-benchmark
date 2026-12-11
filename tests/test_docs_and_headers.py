"""What other code and the README say about the subscribers' CSVs and about
bandwidth.sh matches what they implement."""
import pathlib
import re
import unittest

from benchmark.protocols import PROTOCOLS

ROOT = pathlib.Path(__file__).resolve().parent.parent

# Every C call that writes the header of a subscriber's video metrics.csv (the
# audio CSV's header is t1_ns,frame_index), as a literal or as the shared
# receivers' VIDEO_METRICS_HEADER.
METRICS_HEADER_CALL = re.compile(
    r'(?:open_metrics_file|open_csv)\((?:[^,()]*,\s*)?(?:"(t1_ns,t0_ns[^"]*)"|(VIDEO_METRICS_HEADER))\)')
VIDEO_METRICS_HEADER = re.compile(r'#define VIDEO_METRICS_HEADER "([^"]*)"')

# The container that runs each subscriber, which names its lanes in PROTOCOLS.
SUBSCRIBER_CONTAINERS = {
    "subscribers/moq/metrics.c": "moq-receiver",
    "subscribers/rtmp/receiver.c": "rtmp-server",
    "subscribers/srt/srt-gstreamer/subscriber.c": "srt-server",
    "subscribers/webrtc/webrtc-gstreamer/receiver.c": "webrtc-receiver",
}


def _shared_header() -> str:
    decoder_h = (ROOT / "subscribers/shared/decoder/decoder.h").read_text()
    return VIDEO_METRICS_HEADER.search(decoder_h).group(1)


class MetricsCsvHeadersTest(unittest.TestCase):
    def test_every_subscriber_header_names_the_columns_the_collector_reads(self):
        shared = _shared_header()
        headers = {
            source.relative_to(ROOT).as_posix(): match.group(1) or shared
            for source in sorted(ROOT.glob("subscribers/**/*.c"))
            for match in METRICS_HEADER_CALL.finditer(source.read_text())
        }
        self.assertEqual(set(headers), set(SUBSCRIBER_CONTAINERS))
        for source, header in headers.items():
            columns = {",".join(p.csv_columns) for p in PROTOCOLS.values()
                       if p.subscriber_container == SUBSCRIBER_CONTAINERS[source]}
            with self.subTest(source=source):
                self.assertEqual(columns, {header})

    def test_the_shared_receivers_say_whether_each_access_unit_is_complete(self):
        self.assertTrue(_shared_header().endswith(",complete"))


class ReadmeBandwidthCommandsTest(unittest.TestCase):
    def test_every_documented_command_is_implemented(self):
        script = (ROOT / "network-interceptor" / "bandwidth.sh").read_text()
        implemented = set(re.findall(r"^  ([a-z-]+)\)$", script, re.MULTILINE))
        self.assertIn("set", implemented)
        documented = set(re.findall(r"bandwidth\.sh ([a-z][a-z-]*)", (ROOT / "README.md").read_text()))
        self.assertTrue(documented)
        self.assertEqual(documented - implemented, set())


if __name__ == "__main__":
    unittest.main()
