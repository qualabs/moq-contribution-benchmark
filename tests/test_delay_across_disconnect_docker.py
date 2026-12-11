"""The base delay of suites 10 and 11 survives a disconnect and an IP change, on real containers.

Suites 9, 10 and 11 repeat suites 3, 5 and 6 with a 30 ms delay each way in
every phase that is not a disconnect. The orchestrator moves from phase to
phase with network.apply: a disconnect phase blocks forwarding (iptables) and
then resets the shaping, and the next phase runs reconnect and then sets its
condition again. The delay therefore has to come back after a disconnect, and
must not be touched by a change of the publisher's address, which
ip_change.simulate_ip_change makes in the publisher's namespace and not in the
interceptor's.

The test builds the cell's topology with real containers: a publisher on
10.0.1.0/24, an interceptor that routes between the two networks (it is named
network-interceptor, as bandwidth.sh expects) and a receiver on 10.0.2.0/24
that echoes UDP. It drives the same network.apply transitions the orchestrator
makes and measures the round trip before and after: ≈ 60 ms with 30 ms each
way. It needs a local docker daemon and an image with iproute2, iptables and
python3, so it only runs when MHV_DOCKER_NET_TESTS=1; MHV_KERNELTEST_IMAGE
names the image (default mhv27-kerneltest).
"""
import os
import shutil
import statistics
import subprocess
import textwrap
import unittest
import uuid

from benchmark import ip_change, network
from benchmark.test_loader import NetworkCondition

IMAGE = os.environ.get("MHV_KERNELTEST_IMAGE", "mhv27-kerneltest")
INTERCEPTOR = "network-interceptor"
PUBLISHER_IP, NEW_PUBLISHER_IP, RECEIVER_IP = "10.0.1.20", "10.0.1.21", "10.0.2.30"
BASE_DELAY = NetworkCondition(delay="30ms")
EXPECTED_RTT_MS = 60.0
TOLERANCE_MS = 10.0

ECHO = textwrap.dedent("""
    import socket
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("0.0.0.0", 9000))
    while True:
        data, peer = s.recvfrom(2048)
        s.sendto(data, peer)
""")

# Sends `count` probes 20 ms apart and prints each round trip in ms.
PROBE = textwrap.dedent("""
    import socket, struct, sys, time
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(1.0)
    rtts = []
    for i in range(int(sys.argv[2])):
        s.sendto(struct.pack("!d", time.time()), (sys.argv[1], 9000))
        try:
            data, _ = s.recvfrom(2048)
            rtts.append((time.time() - struct.unpack("!d", data[:8])[0]) * 1000)
        except socket.timeout:
            pass
        time.sleep(0.02)
    print(" ".join(f"{x:.3f}" for x in rtts))
""")


def _docker(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["docker", *args], capture_output=True, text=True, check=check, timeout=120)


def _enabled() -> bool:
    if os.environ.get("MHV_DOCKER_NET_TESTS") != "1" or not shutil.which("docker"):
        return False
    return _docker("image", "inspect", IMAGE, check=False).returncode == 0


@unittest.skipUnless(_enabled(), "set MHV_DOCKER_NET_TESTS=1 with a docker daemon and the test image")
class DelayAcrossDisconnectAndIpChangeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        suffix = uuid.uuid4().hex[:8]
        cls.networks = [f"mhvtest-pub-{suffix}", f"mhvtest-srv-{suffix}"]
        cls.publisher, cls.receiver = f"mhvtest-publisher-{suffix}", f"mhvtest-receiver-{suffix}"
        if _docker("inspect", INTERCEPTOR, check=False).returncode == 0:
            raise unittest.SkipTest(f"a container named {INTERCEPTOR} already exists")
        _docker("network", "create", "--subnet", "10.0.1.0/24", cls.networks[0])
        _docker("network", "create", "--subnet", "10.0.2.0/24", cls.networks[1])
        _docker("run", "-d", "--name", INTERCEPTOR, "--cap-add", "NET_ADMIN",
                "--sysctl", "net.ipv4.ip_forward=1", "--network", cls.networks[0], "--ip", "10.0.1.2",
                IMAGE, "sleep", "600")
        _docker("network", "connect", "--ip", "10.0.2.2", cls.networks[1], INTERCEPTOR)
        _docker("run", "-d", "--name", cls.receiver, "--cap-add", "NET_ADMIN", "--network", cls.networks[1],
                "--ip", RECEIVER_IP, IMAGE, "python3", "-c", ECHO)
        _docker("exec", cls.receiver, "ip", "route", "replace", "10.0.1.0/24", "via", "10.0.2.2")
        _docker("run", "-d", "--name", cls.publisher, "--cap-add", "NET_ADMIN", "--network", cls.networks[0],
                "--ip", PUBLISHER_IP, IMAGE, "sleep", "600")
        _docker("exec", cls.publisher, "ip", "route", "replace", "10.0.2.0/24", "via", "10.0.1.2")

    @classmethod
    def tearDownClass(cls):
        for container in (cls.publisher, cls.receiver, INTERCEPTOR):
            _docker("rm", "-f", container, check=False)
        for name in cls.networks:
            _docker("network", "rm", name, check=False)

    def _median_rtt_ms(self) -> float:
        out = _docker("exec", self.publisher, "python3", "-c", PROBE, RECEIVER_IP, "25").stdout.split()
        self.assertGreaterEqual(len(out), 20, "the probes did not come back")
        return statistics.median(float(x) for x in out)

    def _assert_base_delay(self, when: str) -> float:
        rtt = self._median_rtt_ms()
        self.assertAlmostEqual(rtt, EXPECTED_RTT_MS, delta=TOLERANCE_MS, msg=f"round trip {when}: {rtt:.1f} ms")
        return rtt

    def test_the_delay_comes_back_after_a_disconnect(self):
        network.apply(BASE_DELAY, label="Baseline")
        before = self._assert_base_delay("in the baseline")
        network.apply(NetworkCondition(delay="30ms", disconnect=True), label="Disconnect")
        self.assertEqual(self._docker_probe_count(), 0, "the disconnect forwarded traffic")
        network.apply(BASE_DELAY, label="Recovery")
        after = self._assert_base_delay("after the reconnect")
        print(f"disconnect: rtt before {before:.1f} ms, after {after:.1f} ms")

    def test_the_delay_comes_back_after_a_silent_disconnect(self):
        network.apply(BASE_DELAY, label="Baseline")
        before = self._assert_base_delay("in the baseline")
        network.apply(NetworkCondition(delay="30ms", loss="100%"), label="Disconnect")
        self.assertEqual(self._docker_probe_count(), 0, "100 % loss let probes through")
        network.apply(BASE_DELAY, label="Recovery")
        after = self._assert_base_delay("after the silent disconnect")
        print(f"silent disconnect: rtt before {before:.1f} ms, after {after:.1f} ms")

    def test_the_delay_survives_the_publisher_changing_its_address(self):
        network.apply(BASE_DELAY, label="Pre-IP-change")
        before = self._assert_base_delay("before the IP change")
        ip_change.simulate_ip_change(self.publisher, NEW_PUBLISHER_IP)
        network.apply(BASE_DELAY, label="Post-IP-change")
        after = self._assert_base_delay("after the IP change")
        print(f"ip change: rtt before {before:.1f} ms, after {after:.1f} ms")

    def _docker_probe_count(self) -> int:
        return len(_docker("exec", self.publisher, "python3", "-c", PROBE, RECEIVER_IP, "5").stdout.split())


if __name__ == "__main__":
    unittest.main()
