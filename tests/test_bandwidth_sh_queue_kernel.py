"""The capacity drop's bottleneck queue (queue_limit) on the real kernel, with traffic.

bandwidth.sh builds the shaping in a user network namespace whose server-side
interface (eth1, 10.0.2.20) is one end of a veth pair; the other end
(10.0.2.30) lives in a second namespace with a UDP receiver. A sender in the
first namespace offers the source's rate, and the test reads what arrived, how
late, and the drops of each qdisc. docker is the stub of test_bandwidth_sh:
its exec runs the script in the namespace. Skipped where unprivileged user
namespaces are not available.

What it pins: queue_limit counts only the packets waiting for
the cap, not the ones waiting out the delay. At 100mbit with a 30 ms delay and
no queue_limit (S8's baseline), an IDR-sized burst crosses with no drop; at
3mbit with queue_limit 40, the queue holds 40 packets behind the cap (≈ 150 ms
at 3 Mbit/s) on top of the 30 ms delay, and the excess drops at the pfifo.
"""
import json
import pathlib
import subprocess
import sys
import tempfile
import textwrap
import unittest

from tests.test_bandwidth_sh import SCRIPT
from tests.test_bandwidth_sh_kernel import INTERFACES, _stubbed_docker, _user_netns_available

PACKET_BYTES = 1400
SOURCE_MBPS = 4.3

RECEIVER = textwrap.dedent("""
    import socket, struct, sys, time
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("10.0.2.30", 9000))
    s.settimeout(1.5)
    open(sys.argv[1], "w").close()
    latencies = []
    try:
        while True:
            data, _ = s.recvfrom(2048)
            latencies.append(time.time() - struct.unpack("!d", data[:8])[0])
    except socket.timeout:
        pass
    print(" ".join(f"{x:.6f}" for x in latencies))
""")

# Offers SOURCE_MBPS of PACKET_BYTES datagrams for `seconds`, plus a burst of
# `burst` datagrams sent back to back every 2 s (an IDR), and prints how many it sent.
SENDER = textwrap.dedent("""
    import socket, struct, sys, time
    mbps, seconds, burst = float(sys.argv[1]), float(sys.argv[2]), int(sys.argv[3])
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    payload = b"x" * (%d - 8)
    gap = %d * 8 / (mbps * 1e6)
    start = next_send = time.time(); last_burst = start - 10; sent = 0
    while time.time() - start < seconds:
        now = time.time()
        if burst and now - last_burst >= 2.0:
            for _ in range(burst):
                s.sendto(struct.pack("!d", time.time()) + payload, ("10.0.2.30", 9000)); sent += 1
            last_burst = now
        if now >= next_send:
            s.sendto(struct.pack("!d", time.time()) + payload, ("10.0.2.30", 9000)); sent += 1
            next_send += gap
        else:
            time.sleep(min(next_send - now, 0.0005))
    print(sent)
""" % (PACKET_BYTES, PACKET_BYTES))

CASES = {
    # S8's baseline: rate far above the source, the delay, no queue bound.
    "baseline": (["bandwidth", "100mbit", "delay", "30ms"], 35, 6.0),
    # S8's 3 Mbps step: the source above the cap, a 40-packet queue.
    "capped": (["bandwidth", "3mbit", "delay", "30ms", "queue_limit", "40"], 0, 6.0),
}


def _run_case(root: pathlib.Path, args: list[str], burst: int, seconds: float) -> dict:
    docker_bin, container_bin, state = _stubbed_docker(root)
    receiver, sender = root / "receiver.py", root / "sender.py"
    receiver.write_text(RECEIVER)
    sender.write_text(SENDER)
    ready = root / "ready"
    script = f"""
set -e
unshare -n sleep 60 & PEER=$!
sleep 0.3
ip link add eth1 type veth peer name peer0 netns $PEER || exit 99
ip addr add 10.0.2.20/24 dev eth1 && ip link set eth1 up
ip link add eth0 type dummy && ip addr add 10.0.1.10/24 dev eth0 && ip link set eth0 up
nsenter -t $PEER -n sh -c 'ip addr add 10.0.2.30/24 dev peer0 && ip link set peer0 up && ip link set lo up'
ethtool -K eth1 tso off gso off 2>/dev/null || true
export PATH="{docker_bin}:$PATH" STUB_STATE="{state}" STUB_CONTAINER_BIN="{container_bin}"
bash "{SCRIPT}" set {" ".join(args)} >/dev/null
nsenter -t $PEER -n {sys.executable} -I "{receiver}" "{ready}" > "{root}/latencies" &
RX=$!
until [ -e "{ready}" ]; do sleep 0.05; done
SENT=$({sys.executable} -I "{sender}" {SOURCE_MBPS} {seconds} {burst})
wait $RX
tc -s -j qdisc show dev eth1 > "{root}/qdiscs.json"
echo "$SENT" > "{root}/sent"
kill $PEER 2>/dev/null || true
"""
    result = subprocess.run(["unshare", "-rn", "bash", "-c", script], capture_output=True, text=True, timeout=120)
    assert result.returncode != 99, result.stderr
    assert result.returncode == 0, result.stderr
    summary = {"sent": int((root / "sent").read_text()), "qdiscs": json.loads((root / "qdiscs.json").read_text())}
    latencies = sorted(float(x) * 1000 for x in (root / "latencies").read_text().split())
    drops = {f"{q['kind']} {q['handle']}": q.get("drops", 0) for q in summary["qdiscs"]}
    return {"sent": summary["sent"], "received": len(latencies), "drops": drops,
            "p50_ms": latencies[len(latencies) // 2], "p99_ms": latencies[int(len(latencies) * 0.99)],
            "max_ms": latencies[-1]}


@unittest.skipUnless(_user_netns_available(), "needs tc and unprivileged user namespaces")
class CapQueueOnTheRealKernelTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.results = {}
        for name, (args, burst, seconds) in CASES.items():
            with tempfile.TemporaryDirectory() as root:
                cls.results[name] = _run_case(pathlib.Path(root), args, burst, seconds)

    def test_an_idr_burst_crosses_the_baseline_without_a_drop(self):
        result = self.results["baseline"]
        self.assertEqual(result["received"], result["sent"], result)
        self.assertEqual(sum(result["drops"].values()), 0, result)

    def test_the_queue_limit_counts_only_the_packets_behind_the_cap(self):
        """40 packets of 1400 B at 3 Mbit/s are ≈ 149 ms, on top of the 30 ms delay."""
        result = self.results["capped"]
        self.assertGreater(result["max_ms"], 30 + 140, result)
        self.assertLess(result["max_ms"], 30 + 160, result)

    def test_the_excess_drops_at_the_bottleneck_queue(self):
        result = self.results["capped"]
        self.assertGreater(result["drops"].get("pfifo 20:", 0), 0, result)
        expected_share = 1 - 3.0 / SOURCE_MBPS
        lost = 1 - result["received"] / result["sent"]
        self.assertAlmostEqual(lost, expected_share, delta=0.05, msg=result)


# S8's phases in order: the baseline without a bound, then the capped steps.
S8_STEPS = [
    ["bandwidth", "100mbit", "delay", "30ms"],
    ["bandwidth", "4mbit", "delay", "30ms", "queue_limit", "40"],
    ["bandwidth", "3mbit", "delay", "30ms", "queue_limit", "40"],
    ["bandwidth", "2mbit", "delay", "30ms", "queue_limit", "40"],
    ["bandwidth", "6mbit", "delay", "30ms", "queue_limit", "40"],
]


@unittest.skipUnless(_user_netns_available(), "needs tc and unprivileged user namespaces")
class CapacityDropStepsOnTheRealKernelTest(unittest.TestCase):
    """Every S8 step is accepted by the real tc, and the bottleneck queue is the
    same pfifo from the first capped step on, so a step keeps what it holds."""

    @classmethod
    def setUpClass(cls):
        root = pathlib.Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        docker_bin, container_bin, state = _stubbed_docker(root)
        steps = "\n".join(
            f'echo "=== step {i}"; bash "{SCRIPT}" set {" ".join(args)} >/dev/null; echo "rc=$?"; tc qdisc show dev eth1'
            for i, args in enumerate(S8_STEPS))
        script = f"""
{INTERFACES}
export PATH="{docker_bin}:$PATH" STUB_STATE="{state}" STUB_CONTAINER_BIN="{container_bin}"
{steps}
"""
        result = subprocess.run(["unshare", "-rn", "bash", "-c", script], capture_output=True, text=True)
        assert result.returncode != 99, result.stderr
        cls.outputs = result.stdout.split("=== step")[1:]
        cls.stderr = result.stderr

    def test_every_step_is_accepted(self):
        for i, output in enumerate(self.outputs):
            with self.subTest(step=S8_STEPS[i]):
                self.assertIn("rc=0", output, self.stderr)

    def test_the_baseline_has_no_queue_bound_and_the_steps_have_the_pfifo(self):
        self.assertNotIn("pfifo", self.outputs[0])
        self.assertRegex(self.outputs[0], r"qdisc netem 10: parent 1:10 limit 1000 delay 30ms")
        for output in self.outputs[1:]:
            self.assertRegex(output, r"qdisc pfifo 20: parent 10:1 limit 40p")
            self.assertRegex(output, r"qdisc netem 10: parent 1:10 limit 1000 delay 30ms")


if __name__ == "__main__":
    unittest.main()
