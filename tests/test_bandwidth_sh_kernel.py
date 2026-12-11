"""bandwidth.sh set against the real kernel's tc, in a user network namespace.

The stub in test_bandwidth_sh models tc; this runs the same transitions with
the real tc on dummy interfaces with the interceptor's addresses (10.0.2.20 on
server-net, 10.0.1.10 on publisher-net), so a command the kernel refuses (such
as replacing an htb root with an htb) fails here. docker is still the stub: its
exec runs the script in the namespace. Skipped where unprivileged user
namespaces are not available.
"""
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

from tests.test_bandwidth_sh import DOCKER_STUB, SCRIPT, TOGGLER, _write_executable


def _user_netns_available() -> bool:
    if not shutil.which("unshare") or not shutil.which("tc"):
        return False
    probe = subprocess.run(["unshare", "-rn", "true"], capture_output=True)
    return probe.returncode == 0


# Each step: the set arguments and what tc must show afterwards; the
# publisher-side interface's lines (the reverse path) start with "eth0 ".
STEPS = [
    (["delay", "30ms", "loss", "1%"], [r"qdisc netem (\w+): root .*delay 30ms loss 1%",
                                       r"eth0 qdisc netem \w+: root refcnt \d+ limit 1000 delay 30ms( seed \d+)?\n"]),
    (["delay", "30ms", "loss", "3%"], [r"qdisc netem (\w+): root .*delay 30ms loss 3%"]),
    (["bandwidth", "5mbit", "delay", "30ms"], [r"qdisc htb 1: root", r"qdisc netem 10: parent 1:10 .*delay 30ms", r"class htb 1:10 .*rate 5Mbit"]),
    (["bandwidth", "150kbit"], [r"qdisc htb 1: root", r"class htb 1:10 .*rate 150Kbit"]),
    (["bandwidth", "2mbit", "delay", "50ms"], [r"qdisc netem 10: parent 1:10 .*delay 50ms", r"class htb 1:10 .*rate 2Mbit"]),
    (["delay", "30ms"], [r"qdisc netem (\w+): root .*delay 30ms"]),
    (["delay", "30ms", "loss", "3%", "loss_burst", "5", "seed", "42"],
     [r"qdisc netem (\w+): root .*delay 30ms .*loss gemodel p 0\.61\d*% r 20% .*seed 42"]),
    (["bandwidth", "2mbit", "delay", "20ms", "seed", "7"], [r"qdisc netem 10: parent 1:10 .*delay 20ms .*seed 7"]),
    (["bandwidth", "2mbit", "seed", "7"], [r"class htb 1:10 .*rate 2Mbit"]),
    (["delay", "30ms", "loss", "83.3%", "loss_burst", "5", "seed", "3"],
     [r"qdisc netem (\w+): root .*loss gemodel p 99\.\d+% r 20% .*seed 3"]),
    (["delay", "30ms", "jitter", "10ms", "seed", "7"],
     [r"qdisc netem \w+: root .*delay 30ms\s+10ms seed 7\n",
      r"eth0 qdisc netem \w+: root .*delay 30ms\s+10ms seed 2147483655\n"]),
    # With no base delay `tc qdisc show` prints neither delay nor jitter, though netem applies the jitter.
    (["jitter", "20ms", "seed", "7"], [r"eth0 qdisc netem \w+: root .* seed 2147483655\n"]),
]
ABSENT_AFTER = {
    3: [r"qdisc netem 10:", r"eth0 qdisc netem"],  # rate only: no netem leaf, no reverse delay
    8: [r"qdisc netem 10:", r"eth0 qdisc netem"],  # rate only, with a seed: the same
    5: [r"qdisc htb"],                             # netem only: the htb tree is gone
}

STEP_SEPARATOR = "=== step"
SECTION = "==="

INTERFACES = """
ip link add eth1 type dummy && ip addr add 10.0.2.20/24 dev eth1 && ip link set eth1 up || exit 99
ip link add eth0 type dummy && ip addr add 10.0.1.10/24 dev eth0 && ip link set eth0 up || exit 99
"""


def _stubbed_docker(root: pathlib.Path) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path]:
    docker_bin, container_bin, state = root / "docker-bin", root / "container-bin", root / "state"
    for directory in (docker_bin, container_bin, state):
        directory.mkdir()
    _write_executable(docker_bin / "docker", DOCKER_STUB)
    return docker_bin, container_bin, state


@unittest.skipUnless(_user_netns_available(), "needs tc and unprivileged user namespaces")
class SetTransitionsOnTheRealKernelTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        root = pathlib.Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        docker_bin, container_bin, state = _stubbed_docker(root)
        steps = "\n".join(
            f'echo "{STEP_SEPARATOR} {i}"; bash "{SCRIPT}" set {" ".join(args)} >/dev/null; echo "rc=$?";'
            f" tc qdisc show dev eth1; tc class show dev eth1; tc qdisc show dev eth0 | sed 's/^/eth0 /'"
            for i, (args, _) in enumerate(STEPS)
        )
        script = f"""
{INTERFACES}
export PATH="{docker_bin}:$PATH" STUB_STATE="{state}" STUB_CONTAINER_BIN="{container_bin}"
{steps}
"""
        result = subprocess.run(["unshare", "-rn", "bash", "-c", script], capture_output=True, text=True)
        assert result.returncode != 99, result.stderr
        cls.outputs = result.stdout.split(STEP_SEPARATOR)[1:]
        cls.stderr = result.stderr

    def test_every_transition_is_accepted(self):
        for i, output in enumerate(self.outputs):
            with self.subTest(step=STEPS[i][0]):
                self.assertIn("rc=0", output, self.stderr)

    def test_every_step_leaves_the_requested_shaping(self):
        for i, output in enumerate(self.outputs):
            with self.subTest(step=STEPS[i][0]):
                for pattern in STEPS[i][1]:
                    self.assertRegex(output, pattern)
                for pattern in ABSENT_AFTER.get(i, []):
                    self.assertNotRegex(output, pattern)

    def test_a_netem_change_keeps_the_qdisc_in_place(self):
        """1 % to 3 % changes the same root netem instead of building a new one."""
        handles = [re.search(STEPS[i][1][0], self.outputs[i]).group(1) for i in (0, 1)]
        self.assertEqual(handles[0], handles[1])


@unittest.skipUnless(_user_netns_available(), "needs tc and unprivileged user namespaces")
class OutagesOnTheRealKernelTest(unittest.TestCase):
    """An outage cuts both directions on the real kernel: the server-side netem
    (eth1) and the publisher-side one (eth0), each with the phase's delay, both
    read loss 100% during it, and the next change restores both."""

    @classmethod
    def setUpClass(cls):
        root = pathlib.Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        docker_bin, container_bin, state = _stubbed_docker(root)
        (container_bin / "outage-toggler").symlink_to(TOGGLER)
        run_dir = root / "run"
        run_dir.mkdir()
        schedule = root / "outages.txt"
        schedule.write_text("1 10000000\n")
        cls.toggler_log = root / "toggler.log"
        script = f"""
{INTERFACES}
export PATH="{docker_bin}:$PATH" STUB_STATE="{state}" STUB_CONTAINER_BIN="{container_bin}"
export OUTAGE_RUN_DIR="{run_dir}" OUTAGE_LOG="{cls.toggler_log}"
echo "{SECTION} outage set"; bash "{SCRIPT}" set delay 30ms outages "{schedule}" >/dev/null; echo "rc=$?"
sleep 0.2
echo "{SECTION} eth1 during"; tc qdisc show dev eth1
echo "{SECTION} eth0 during"; tc qdisc show dev eth0
echo "{SECTION} next set"; bash "{SCRIPT}" set delay 30ms >/dev/null; echo "rc=$?"
echo "{SECTION} eth1 after"; tc qdisc show dev eth1
echo "{SECTION} eth0 after"; tc qdisc show dev eth0
"""
        result = subprocess.run(["unshare", "-rn", "bash", "-c", script], capture_output=True, text=True)
        assert result.returncode != 99, result.stderr
        cls.stderr = result.stderr
        cls.sections = dict(s.split("\n", 1) for s in result.stdout.split(SECTION + " ")[1:])

    def test_both_changes_are_accepted(self):
        for change in ("outage set", "next set"):
            with self.subTest(change=change):
                self.assertEqual(self.sections[change].strip(), "rc=0", self.stderr)

    def test_an_outage_cuts_both_directions(self):
        self.assertRegex(self.sections["eth1 during"], r"qdisc netem \w+: root .*delay 30ms.* loss 100%")
        self.assertRegex(self.sections["eth0 during"], r"qdisc netem \w+: root .*delay 30ms.* loss 100%")

    def test_real_tc_confirms_each_edge_and_the_toggler_logs_when(self):
        """The cut is on time; the restore is the next change's, sent before its target."""
        log = self.toggler_log.read_text()
        for edge, stopped in (("cut", ""), ("restore", " stopped")):
            with self.subTest(edge=edge):
                found = re.search(
                    rf"\[outage\] {edge} 1/1 target_ns=(\d+) sent_ns=(\d+) applied_by_ns=(\d+) late_ms=-?[\d.]+{stopped}\n", log)
                self.assertIsNotNone(found, log)
                target, sent, applied_by = map(int, found.groups())
                self.assertLessEqual(sent, applied_by)
                if not stopped:
                    self.assertLessEqual(target, sent)

    def test_the_next_change_restores_both_directions(self):
        for side in ("eth1 after", "eth0 after"):
            with self.subTest(side=side):
                self.assertRegex(self.sections[side], r"qdisc netem \w+: root .*delay 30ms")
                self.assertNotIn("loss", self.sections[side])
        self.assertIn("outages stopped: 0 of 1 run", self.toggler_log.read_text())

if __name__ == "__main__":
    unittest.main()
