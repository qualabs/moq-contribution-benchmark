"""rtmp-ffmpeg-nodelay is rtmp-ffmpeg with Nagle off on FFmpeg's RTMP socket
(the rtmp protocol's tcp_nodelay option), to see whether Nagle sets RTMP's
latency floor."""
import pathlib
import subprocess
import unittest

from benchmark.protocols import PROTOCOLS

ENTRYPOINT = pathlib.Path(__file__).resolve().parents[1] / "publishers" / "ffmpeg" / "entrypoint.sh"


class RtmpNodelayLaneTest(unittest.TestCase):
    def test_it_is_rtmp_ffmpeg_with_the_option(self):
        nodelay, plain = PROTOCOLS["rtmp-ffmpeg-nodelay"], PROTOCOLS["rtmp-ffmpeg"]
        self.assertEqual((nodelay.profile, nodelay.publisher_container, nodelay.subscriber_container),
                         (plain.profile, plain.publisher_container, plain.subscriber_container))
        self.assertEqual(nodelay.env, {"RTMP_TCP_NODELAY": "1"})
        self.assertNotIn("RTMP_TCP_NODELAY", plain.env)

    def test_the_entrypoint_puts_the_option_before_the_url(self):
        script = (
            'RTMP_OUTPUT_URL=rtmp://x/live/s; '
            + "\n".join(line for line in ENTRYPOINT.read_text().splitlines()
                        if "rtmp_opts" in line or "out_args=(-f flv" in line)
            + '; printf "%s\\n" "${out_args[@]}"'
        )
        for value, expected in (("1", ["-f", "flv", "-tcp_nodelay", "1", "rtmp://x/live/s"]),
                                ("", ["-f", "flv", "rtmp://x/live/s"])):
            with self.subTest(RTMP_TCP_NODELAY=value):
                out = subprocess.run(["bash", "-c", f"RTMP_TCP_NODELAY={value}; " + script],
                                     capture_output=True, text=True, check=True).stdout.split()
                self.assertEqual(out, expected)


if __name__ == "__main__":
    unittest.main()
