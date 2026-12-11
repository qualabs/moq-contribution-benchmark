"""bandwidth.sh against a stubbed `docker`.

The stub runs each `docker exec ... bash -c <script>` locally, numbered, with
fake tc/iptables/ip that record which exec ran them and a fake `date +%s%N`
that answers STAMP_BASE + the exec's number (the real clock with
STUB_REAL_CLOCK=1, which the outage toggler sleeps on). An APPLIED_NS line
therefore names the exec that read the clock, and the tests check it is the one
that ran the command changing the network.

The stub also models the containers' lifecycle: `docker compose ... down`
removes every container of the project, the interceptor included, and an exec
afterwards fails the way docker does. For the orchestrator's teardown
(tests/test_teardown_exit_codes.py) it models the containers listed in
$STUB_STATE/containers: `compose stop` stops them with the exit codes in
$STUB_STATE/exits ("<name> <code> [<stop signal> [<FinishedAt>]]"; FinishedAt is
the instant of the stop unless given), `compose ps` lists them
until `down`, `docker inspect --format` fills the format's fields for them,
and `compose logs -f` prints a last line per container only once they have
stopped, then ends. Every compose and inspect call is appended to
$STUB_STATE/docker_calls.
"""
import contextlib
import io
import os
import pathlib
import re
import stat
import subprocess
import tempfile
import time
import unittest
from unittest import mock

from benchmark import network
from benchmark.test_loader import NetworkCondition

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "network-interceptor" / "bandwidth.sh"
STAMP_BASE = 1_800_000_000_000_000_000

DOCKER_STUB = r"""#!/bin/bash
containers() { [ -e "$STUB_STATE/containers_removed" ] || cat "$STUB_STATE/containers" 2>/dev/null; }
exit_field() { awk -v name="$1" -v field="$2" '$1 == name { print $field }' "$STUB_STATE/exits" 2>/dev/null; }
if [ "$1" = compose ]; then
  args=" $* "
  case "$args" in
    *" stop "*) verb=stop ;; *" ps "*) verb=ps ;; *" logs "*) verb=logs ;; *" down "*) verb=down ;; *) verb=other ;;
  esac
  echo "compose $verb" >> "$STUB_STATE/docker_calls"
  case "$verb" in
    stop)
      for name in $(containers); do echo " Container $name  Stopped" >&2; done
      date -u +%Y-%m-%dT%H:%M:%S.%NZ > "$STUB_STATE/stopped_at"
      touch "$STUB_STATE/containers_stopped" ;;
    ps) [ -n "${STUB_PS_FAIL:-}" ] && { echo "$STUB_PS_FAIL" >&2; exit 1; }; containers ;;
    logs)
      for name in $(containers); do echo "$name  | started"; done
      until [ -e "$STUB_STATE/containers_stopped" ]; do sleep 0.05; done
      for name in $(containers); do echo "$name  | stop signal received, exiting"; done ;;
    down) touch "$STUB_STATE/containers_removed" ;;
  esac
  exit 0
fi
if [ "$1" = inspect ]; then
  echo "inspect" >> "$STUB_STATE/docker_calls"
  format="$3"
  shift 3
  for name in "$@"; do
    if ! containers | grep -qx "$name"; then echo "Error: No such object: $name" >&2; exit 1; fi
    code=0 finished="0001-01-01T00:00:00Z"
    if [ -e "$STUB_STATE/containers_stopped" ]; then
      code=$(exit_field "$name" 2); code=${code:-0}
      finished=$(exit_field "$name" 4); finished=${finished:-$(cat "$STUB_STATE/stopped_at")}
    fi
    out=${format//"{{.Name}}"/"/$name"}
    out=${out//"{{.Config.StopSignal}}"/$(exit_field "$name" 3)}
    out=${out//"{{.State.ExitCode}}"/$code}
    out=${out//"{{.State.OOMKilled}}"/false}
    out=${out//"{{.State.FinishedAt}}"/$finished}
    running=true
    [ -e "$STUB_STATE/containers_stopped" ] && running=false
    out=${out//"{{.State.Running}}"/$running}
    out=${out//"{{.State.Error}}"/}
    echo "$out"
  done
  exit 0
fi
[ "$1" = exec ] || exit 1
shift
log_msg=""
while [ "$1" = -e ]; do log_msg="$2"; shift 2; done
container="$1"
shift
if [ -e "$STUB_STATE/containers_removed" ]; then
  echo "Error response from daemon: No such container: $container" >&2
  exit 1
fi
n=$(( $(cat "$STUB_STATE/exec_count" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_STATE/exec_count"
if [ -n "$log_msg" ]; then
  echo "$log_msg" >> "$STUB_STATE/net_log"
  exit 0
fi
export EXEC_ID="$n" PATH="$STUB_CONTAINER_BIN:$PATH"
exec "$@"
"""

# The fake tc and iptables also model the interceptor's state: the root qdisc,
# whether htb has its class 1:10, and whether forwarding is blocked. After
# every call they append "<host ns> <exec> <state>" to $STUB_STATE/link, where
# state is blocked, shaped or unshaped (no qdisc, or an htb without its class,
# which sends traffic unshaped). Like the kernel, tc refuses to replace an htb
# root with an htb, and `qdisc show` reports the seed netem was given, unless
# STUB_TC_DROPS_SEED=1 models a kernel that drops it without an error. The
# publisher-side interface (eth0), where only an outage phase puts a netem, has
# its own root qdisc in $STUB_STATE/reverse_qdisc and leaves the link log alone.
# `tc -force -batch -`, the outage toggler's, appends every change it reads to
# $STUB_STATE/batch and answers `qdisc show dev X` with X's netem and the loss
# its last change set, as tc does (never with STUB_TC_BATCH_ACK=0; with
# STUB_TC_BATCH_APPLIES=0 the changes never take effect, so it shows no loss).
_RECORD_LINK_STATE = r"""
record_link_state() {
  local state=unshaped
  case "$(cat "$STUB_STATE/root_qdisc" 2>/dev/null)" in
    netem*) state=shaped ;;
    htb*) [ -e "$STUB_STATE/htb_class" ] && state=shaped ;;
  esac
  [ -e "$STUB_STATE/blocked" ] && state=blocked
  echo "$(/bin/date +%s%N) $EXEC_ID $state" >> "$STUB_STATE/link"
}
"""

CONTAINER_TOOLS = {
    "ip": """#!/bin/bash
echo "eth0@if10       UP             10.0.1.10/24"
echo "eth1@if11       UP             10.0.2.20/24"
""",
    "tc": r"""#!/bin/bash
""" + _RECORD_LINK_STATE + r"""
echo "$EXEC_ID tc $*" >> "$STUB_STATE/calls"
if [ "$*" = "-force -batch -" ]; then
  declare -A batch_loss
  while read -r line; do
    read -r _ verb _ dev _ <<< "$line"
    if [ "$verb" = show ]; then
      [ "${STUB_TC_BATCH_ACK:-1}" = 0 ] && continue
      loss_suffix=""
      [ "${batch_loss[$dev]:-0%}" = 0% ] || loss_suffix=" loss ${batch_loss[$dev]}"
      echo "qdisc netem 8002: root refcnt 2 limit 1000${loss_suffix}"
    else
      [ "${STUB_TC_BATCH_APPLIES:-1}" = 0 ] || batch_loss[$dev]="${line##* loss }"
      echo "$line" >> "$STUB_STATE/batch"
    fi
  done
  exit 0
fi
if [[ " $* " == *" dev eth0 "* ]]; then
  reverse_qdisc="$STUB_STATE/reverse_qdisc"
  case "$1 $2" in
    "qdisc show")
      if [ -s "$reverse_qdisc" ]; then echo "qdisc $(cat "$reverse_qdisc") root refcnt 2 limit 1000"
      else echo "qdisc noqueue 0: root refcnt 2"; fi ;;
    "qdisc del")
      [ -s "$reverse_qdisc" ] || { echo "Error: Cannot delete qdisc with handle of zero." >&2; exit 2; }
      rm -f "$reverse_qdisc" ;;
    "qdisc add"|"qdisc replace")
      seed_suffix=""
      [[ " $* " =~ \ seed\ ([0-9]+)\  ]] && [ "${STUB_TC_DROPS_SEED:-0}" != 1 ] && seed_suffix=" seed ${BASH_REMATCH[1]}"
      echo "netem 8002:${seed_suffix}" > "$reverse_qdisc" ;;
  esac
  exit 0
fi
root_qdisc="$STUB_STATE/root_qdisc"
netem_seed="$STUB_STATE/netem_seed"
if [ "$1 $2" = "qdisc show" ]; then
  seed_suffix=""
  [ -s "$netem_seed" ] && seed_suffix=" seed $(cat "$netem_seed")"
  case "$(cat "$root_qdisc" 2>/dev/null)" in
    netem*) echo "qdisc $(cat "$root_qdisc") root refcnt 2 limit 1000${seed_suffix}" ;;
    htb*)
      echo "qdisc $(cat "$root_qdisc") root refcnt 2"
      [ -n "$seed_suffix" ] && echo "qdisc netem 10: parent 1:10 limit 1000${seed_suffix}" ;;
    *) echo "qdisc noqueue 0: root refcnt 2" ;;
  esac
  exit 0
fi
[ "${STUB_TC_FAIL:-0}" = 1 ] && { [ "$2" = add ] || [ "$2" = replace ]; } && exit 2
if [ "$2" = del ] && [ -n "${STUB_TC_DEL_ERROR:-}" ]; then
  echo "$STUB_TC_DEL_ERROR" >&2
  exit 2
fi
args=" $* "
if [ "$1" = qdisc ]; then
  rm -f "$netem_seed"
  if [[ "$args" == *" netem "* ]] && [[ "$args" =~ \ seed\ ([0-9]+)\  ]] && [ "${STUB_TC_DROPS_SEED:-0}" != 1 ]; then
    echo "${BASH_REMATCH[1]}" > "$netem_seed"
  fi
fi
case "$1 $2" in
  "qdisc del")
    if [[ "$args" == *" root "* ]]; then
      [ -s "$root_qdisc" ] || { echo "Error: Cannot delete qdisc with handle of zero." >&2; exit 2; }
      rm -f "$root_qdisc" "$STUB_STATE/htb_class"
    fi ;;
  "qdisc add"|"qdisc replace")
    if [[ "$args" == *" root "* ]]; then
      after_root="${args#* root }"
      if [[ "$after_root" == handle* ]]; then
        read -r _ handle kind _ <<< "$after_root"
      else
        read -r kind _ <<< "$after_root"; handle="8001:"
      fi
      if [ "$kind" = htb ] && [[ "$(cat "$root_qdisc" 2>/dev/null)" == htb* ]]; then
        echo "Error: Change operation not supported by specified qdisc." >&2
        exit 2
      fi
      [[ "$(cat "$root_qdisc" 2>/dev/null)" == "$kind"* ]] || rm -f "$STUB_STATE/htb_class"
      echo "$kind $handle" > "$root_qdisc"
    fi ;;
  "class add"|"class replace") touch "$STUB_STATE/htb_class" ;;
esac
record_link_state
exit 0
""",
    "iptables": r"""#!/bin/bash
""" + _RECORD_LINK_STATE + r"""
echo "$EXEC_ID iptables $*" >> "$STUB_STATE/calls"
if [ "$1" = -D ]; then
  if [ -n "${STUB_IPTABLES_DEL_ERROR:-}" ] || [ ! -e "$STUB_STATE/blocked" ]; then
    echo "${STUB_IPTABLES_DEL_ERROR:-iptables: Bad rule (does a matching rule exist in that chain?).}" >&2
    exit 1
  fi
  rm -f "$STUB_STATE/blocked"
fi
[ "$1" = -I ] && touch "$STUB_STATE/blocked"
record_link_state
exit 0
""",
    "date": f"""#!/bin/bash
if [ "$1" = "+%s%N" ] && [ "${{STUB_REAL_CLOCK:-0}}" != 1 ]; then
  [ "${{STUB_DATE_FAIL:-0}}" = 1 ] && exit 1
  echo $(( {STAMP_BASE} + EXEC_ID )); exit 0
fi
exec /bin/date "$@"
""",
}

APPLIED_NS_LINE = re.compile(r"^APPLIED_NS=(\d+)$", re.MULTILINE)


def _write_executable(path: pathlib.Path, content: str) -> None:
    path.write_text(content)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class StubbedDocker:
    def __init__(self, root: pathlib.Path) -> None:
        self.state = root / "state"
        docker_bin, container_bin = root / "docker-bin", root / "container-bin"
        for directory in (self.state, docker_bin, container_bin):
            directory.mkdir()
        _write_executable(docker_bin / "docker", DOCKER_STUB)
        for name, content in CONTAINER_TOOLS.items():
            _write_executable(container_bin / name, content)
        self.env = {
            **os.environ,
            "PATH": f"{docker_bin}:{os.environ['PATH']}",
            "STUB_STATE": str(self.state),
            "STUB_CONTAINER_BIN": str(container_bin),
        }

    def run(self, *args: str, **extra_env: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", str(SCRIPT), *args],
            capture_output=True, text=True, env={**self.env, **extra_env},
        )

    def compose_down(self) -> None:
        subprocess.run(["docker", "compose", "--profile", "moq-obs", "down"], env=self.env, check=True)

    def execs_that_ran(self, pattern: str) -> set[int]:
        calls = (self.state / "calls").read_text().splitlines()
        return {int(c.split(" ", 1)[0]) for c in calls if pattern in c}


class AppliedNsComesFromTheChangingExecTest(unittest.TestCase):
    def setUp(self):
        self.docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))

    def _applied_exec(self, result: subprocess.CompletedProcess) -> int:
        self.assertEqual(result.returncode, 0, result.stderr)
        stamps = APPLIED_NS_LINE.findall(result.stdout)
        self.assertEqual(len(stamps), 1, result.stdout)
        return int(stamps[0]) - STAMP_BASE

    def test_set_stamps_the_exec_that_ran_tc_replace(self):
        exec_id = self._applied_exec(self.docker.run("set", "bandwidth", "2mbit", "delay", "50ms"))
        self.assertIn(exec_id, self.docker.execs_that_ran("tc qdisc replace"))

    def test_reset_stamps_the_exec_that_ran_tc_del(self):
        exec_id = self._applied_exec(self.docker.run("reset"))
        self.assertIn(exec_id, self.docker.execs_that_ran("tc qdisc del"))

    def test_disconnect_stamps_the_exec_that_ran_iptables_insert(self):
        exec_id = self._applied_exec(self.docker.run("disconnect"))
        self.assertIn(exec_id, self.docker.execs_that_ran("iptables -I FORWARD"))

    def test_reconnect_stamps_the_exec_that_ran_iptables_delete(self):
        exec_id = self._applied_exec(self.docker.run("reconnect"))
        self.assertIn(exec_id, self.docker.execs_that_ran("iptables -D FORWARD"))

    def test_reconnect_says_whether_it_removed_rules(self):
        self.assertEqual(self.docker.run("disconnect").returncode, 0)
        for expected in ("RULES_REMOVED=1", "RULES_REMOVED=0"):
            with self.subTest(expected=expected):
                result = self.docker.run("reconnect")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(expected, result.stdout.splitlines())

    def test_logged_event_carries_the_same_instant(self):
        result = self.docker.run("set", "bandwidth", "2mbit", NET_LOG_LABEL="Degraded")
        stamp = APPLIED_NS_LINE.findall(result.stdout)[0]
        self.assertIn(f"applied_ns={stamp}", (self.docker.state / "net_log").read_text())

    def test_failed_tc_prints_no_instant_and_fails(self):
        result = self.docker.run("set", "bandwidth", "2mbit", STUB_TC_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("APPLIED_NS=", result.stdout)

    def test_network_apply_returns_the_set_exec_instant(self):
        with mock.patch.dict(os.environ, self.docker.env), contextlib.redirect_stdout(io.StringIO()):
            applied_ns = network.apply(NetworkCondition(rate="2mbit"), label="Degraded")
        self.assertIn(applied_ns - STAMP_BASE, self.docker.execs_that_ran("tc class replace"))


class LinkStateLog:
    """Reads $STUB_STATE/link: one (host ns, exec, state) per tc/iptables call."""

    def __init__(self, docker: StubbedDocker) -> None:
        lines = (docker.state / "link").read_text().splitlines()
        self.entries = [(int(ns), int(exec_id), state) for ns, exec_id, state in map(str.split, lines)]

    def unshaped_after_first_impairment(self) -> list[tuple[int, int, int]]:
        """(exec where the link went unshaped, exec where it was impaired
        again, ns it stayed unshaped) for every lapse after the link was first
        impaired. An unshaped state never followed by an impaired one is not a
        lapse, it is where the link ended."""
        impaired = [i for i, (_, _, state) in enumerate(self.entries) if state != "unshaped"]
        lapses, lapse_start = [], None
        for ns, exec_id, state in self.entries[impaired[0]:] if impaired else []:
            if state == "unshaped" and lapse_start is None:
                lapse_start = (ns, exec_id)
            elif state != "unshaped" and lapse_start is not None:
                lapses.append((lapse_start[1], exec_id, ns - lapse_start[0]))
                lapse_start = None
        return lapses


# Transitions between two impaired phases, one of each kind tc_apply handles.
IMPAIRED_TRANSITIONS = {
    "netem to netem (S2)": (NetworkCondition(delay="30ms", loss="1%"), NetworkCondition(delay="30ms", loss="3%")),
    "rate to rate (S7)": (NetworkCondition(rate="5mbit"), NetworkCondition(rate="150kbit")),
    "rate with netem to rate only": (NetworkCondition(rate="2mbit", delay="50ms"), NetworkCondition(rate="1mbit")),
    "rate to netem only": (NetworkCondition(rate="2mbit", delay="50ms"), NetworkCondition(delay="30ms")),
    "loss to disconnect": (NetworkCondition(delay="30ms", loss="3%"), NetworkCondition(disconnect=True)),
}


class NoUnimpairedGapBetweenPhasesTest(unittest.TestCase):
    """A pilot run: each impaired phase started with 129-239 ms (median 189 ms) of
    unimpaired network, because apply() reset before the set and set deleted
    the qdisc before adding the new one."""

    def _apply_in_turn(self, *conditions: NetworkCondition) -> LinkStateLog:
        docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))
        with mock.patch.dict(os.environ, docker.env), contextlib.redirect_stdout(io.StringIO()):
            for index, condition in enumerate(conditions):
                network.apply(condition, label=f"phase {index}")
        return LinkStateLog(docker)

    def test_the_link_stays_impaired_from_one_impaired_phase_to_the_next(self):
        for name, (first, second) in IMPAIRED_TRANSITIONS.items():
            with self.subTest(transition=name):
                lapses = self._apply_in_turn(first, second).unshaped_after_first_impairment()
                self.assertEqual(
                    lapses, [],
                    f"unimpaired lapses (from exec, to exec, ns): {lapses};"
                    f" longest {max((l[2] for l in lapses), default=0) / 1e6:.1f} ms",
                )

    def test_from_netem_only_to_a_rate_the_lapse_stays_inside_one_exec(self):
        """The documented residual: the new htb root has no class until the
        next tc call of the same exec."""
        lapses = self._apply_in_turn(
            NetworkCondition(delay="30ms"), NetworkCondition(rate="2mbit", delay="30ms"),
        ).unshaped_after_first_impairment()
        self.assertEqual(len(lapses), 1)
        from_exec, to_exec, _ = lapses[0]
        self.assertEqual(from_exec, to_exec)


# Messages tc and iptables print when there is no root qdisc or no rule to
# delete (iproute2 with and without extended ack; iptables-legacy and -nft).
NO_ROOT_QDISC_ERRORS = [
    "Error: Cannot delete qdisc with handle of zero.",
    "RTNETLINK answers: No such file or directory",
]
REAL_TC_ERRORS = [
    "RTNETLINK answers: Operation not permitted",
    'Cannot find device "eth1"',
]
REAL_IPTABLES_ERRORS = [
    "iptables v1.8.7 (nf_tables): Could not fetch rule set generation id:"
    " Permission denied (you must be root)",
    "iptables: Operation not permitted.",
]


class NothingToRemoveIsToleratedTest(unittest.TestCase):
    """reset and reconnect are idempotent: with nothing to remove they succeed
    and still report the instant."""

    def setUp(self):
        self.docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))

    def _assert_applied(self, result: subprocess.CompletedProcess) -> None:
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(APPLIED_NS_LINE.findall(result.stdout)), 1, result.stdout)

    def test_reconnect_without_a_prior_disconnect(self):
        self._assert_applied(self.docker.run("reconnect"))

    def test_reset_without_a_root_qdisc(self):
        for message in NO_ROOT_QDISC_ERRORS:
            with self.subTest(message=message):
                self._assert_applied(self.docker.run("reset", STUB_TC_DEL_ERROR=message))


class RealErrorsFailTest(unittest.TestCase):
    """Any failure other than "nothing to remove" fails the command, with no
    instant, so the orchestrator fails the lane."""

    def setUp(self):
        self.docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))

    def _assert_failed(self, result: subprocess.CompletedProcess) -> None:
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("APPLIED_NS=", result.stdout)

    def test_reset_fails_on_a_real_tc_error(self):
        for message in REAL_TC_ERRORS:
            with self.subTest(message=message):
                result = self.docker.run("reset", STUB_TC_DEL_ERROR=message)
                self._assert_failed(result)
                self.assertIn(message, result.stderr)

    def test_reconnect_fails_on_a_real_iptables_error(self):
        for message in REAL_IPTABLES_ERRORS:
            with self.subTest(message=message):
                result = self.docker.run("reconnect", STUB_IPTABLES_DEL_ERROR=message)
                self._assert_failed(result)
                self.assertIn(message, result.stderr)

    def test_reconnect_fails_when_the_exec_dies_after_printing(self):
        # reconnect's script prints whether it removed rules right before the
        # clock read; that 0/1 line must not pass for the instant.
        result = self.docker.run("reconnect", STUB_DATE_FAIL="1")
        self._assert_failed(result)
        self.assertIn("no applied instant", result.stderr)

    def test_reconnect_fails_once_compose_down_removed_the_interceptor(self):
        self.docker.compose_down()
        result = self.docker.run("reconnect")
        self._assert_failed(result)
        self.assertIn("No such container: network-interceptor", result.stderr)


class QueueLimitTest(unittest.TestCase):
    """queue_limit bounds the queue behind a rate cap; without a rate there is
    no queue to bound, so set refuses it."""

    def setUp(self):
        self.docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))

    def _tc_calls(self, *args: str) -> list[str]:
        result = self.docker.run("set", *args)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return (self.docker.state / "calls").read_text().splitlines()

    def test_the_limit_bounds_a_pfifo_behind_the_netem_leaf(self):
        """The bound is the cap's queue (pfifo 20: under netem 10:), not netem's
        own limit, which would also count the packets waiting out the delay."""
        calls = self._tc_calls("bandwidth", "2mbit", "delay", "20ms", "queue_limit", "20")
        self.assertTrue(any("parent 10:1 handle 20: pfifo limit 20" in c for c in calls), calls)
        netem = [c for c in calls if "netem" in c and "parent 1:10" in c]
        self.assertTrue(netem, calls)
        self.assertFalse(any(" limit " in c for c in netem), netem)
        self.assertIn("queue_limit=20", (self.docker.state / "net_log").read_text())

    def test_a_rate_alone_still_gets_a_netem_leaf_to_hold_the_queue(self):
        calls = self._tc_calls("bandwidth", "2mbit", "queue_limit", "20")
        self.assertTrue(any("netem" in c and "parent 1:10" in c for c in calls), calls)
        self.assertTrue(any("parent 10:1 handle 20: pfifo limit 20" in c for c in calls), calls)

    def test_without_a_limit_there_is_no_queue_child(self):
        calls = self._tc_calls("bandwidth", "2mbit", "delay", "20ms")
        self.assertFalse(any("replace" in c and "pfifo" in c for c in calls), calls)

    def test_without_a_rate_the_limit_is_refused(self):
        result = self.docker.run("set", "delay", "20ms", "queue_limit", "20")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("queue_limit bounds the queue behind a rate cap; it needs a bandwidth", result.stdout)

    def test_a_limit_that_is_not_a_whole_number_is_refused(self):
        for value in ("0", "-5", "20p", "1.5"):
            with self.subTest(value=value):
                result = self.docker.run("set", "bandwidth", "2mbit", "queue_limit", value)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("queue_limit must be a whole number of packets above 0", result.stdout)

    def test_the_environment_no_longer_sets_a_limit(self):
        result = self.docker.run("set", "bandwidth", "2mbit", "delay", "20ms", NETEM_RATE_QUEUE_LIMIT="20")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = (self.docker.state / "calls").read_text().splitlines()
        self.assertFalse(any("limit" in c for c in calls if "netem" in c), calls)

    def test_unset_netem_keeps_its_default_queue(self):
        calls = self._tc_calls("bandwidth", "2mbit", "delay", "20ms")
        self.assertFalse(any("limit" in c for c in calls if "netem" in c), calls)


class SeedAndBurstLossTest(unittest.TestCase):
    """set passes netem a seed on every change (re-applying a seed restarts
    netem's sequence, a replace without one carries it on) and turns
    loss_burst into a Gilbert-Elliott model with the phase's average loss."""

    def setUp(self):
        self.docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))

    def _tc_replace(self, *args: str) -> str:
        result = self.docker.run("set", *args)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = (self.docker.state / "calls").read_text().splitlines()
        return next(c for c in calls if "qdisc replace dev eth1" in c and "netem" in c)

    def test_the_seed_reaches_netem(self):
        self.assertIn("seed 42", self._tc_replace("delay", "30ms", "loss", "1%", "seed", "42"))

    def test_the_seed_reaches_the_netem_leaf_under_a_rate(self):
        self.assertIn("seed 7", self._tc_replace("bandwidth", "2mbit", "delay", "20ms", "seed", "7"))

    def test_loss_burst_keeps_the_average_loss_in_bursts(self):
        # 3% in bursts of 5 packets: r = 1/5, p = 0.03 r / 0.97.
        self.assertIn("loss gemodel 0.618557% 20.000000%",
                      self._tc_replace("delay", "30ms", "loss", "3%", "loss_burst", "5"))

    def test_a_jitter_phase_gets_the_seed_too(self):
        self.assertIn("seed 7", self._tc_replace("jitter", "50ms", "seed", "7"))

    def test_without_loss_burst_the_loss_stays_independent(self):
        self.assertIn("loss 3%", self._tc_replace("delay", "30ms", "loss", "3%"))

    def test_the_logged_event_names_the_seed_and_the_burst(self):
        self.docker.run("set", "delay", "30ms", "loss", "3%", "loss_burst", "5", "seed", "42")
        log = (self.docker.state / "net_log").read_text()
        self.assertIn("loss_burst=5", log)
        self.assertIn("seed=42", log)

    def test_a_seed_the_kernel_drops_fails_the_change(self):
        for args in (["delay", "30ms", "loss", "1%", "seed", "42"],
                     ["bandwidth", "2mbit", "delay", "20ms", "seed", "7"]):
            with self.subTest(args=args):
                docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))
                result = docker.run("set", *args, STUB_TC_DROPS_SEED="1")
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("APPLIED_NS=", result.stdout)
                self.assertIn("did not keep seed", result.stderr)

    def test_a_rate_alone_has_no_netem_to_seed(self):
        result = self.docker.run("set", "bandwidth", "2mbit", "seed", "7")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_the_highest_loss_a_burst_allows_is_accepted(self):
        # At loss = N/(N+1), gemodel's p reaches 100%, the most tc takes.
        self.assertIn("loss gemodel 100.000000% 100.000000%",
                      self._tc_replace("loss", "50%", "loss_burst", "1"))

    def test_bad_values_are_refused_before_touching_the_link(self):
        for args in (["loss", "3%", "loss_burst", "0"], ["delay", "30ms", "loss_burst", "5"],
                     ["loss", "3%", "seed", "-1"], ["loss", "100%", "loss_burst", "5"],
                     ["loss", "90%", "loss_burst", "5"], ["loss", "50.1%", "loss_burst", "1"],
                     ["loss", "0.0%", "loss_burst", "5"]):
            with self.subTest(args=args):
                result = self.docker.run("set", *args)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.docker.state / "calls").exists())


class OutagesTest(unittest.TestCase):
    """set ... outages <file> applies the phase's netem with no loss of its own
    (the outages are the loss) and refuses a file or a combination it cannot
    honour before touching the link."""

    def setUp(self):
        self.directory = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.docker = StubbedDocker(self.directory)

    def _schedule(self, text: str) -> str:
        path = self.directory / "outages.txt"
        path.write_text(text)
        return str(path)

    def test_an_empty_schedule_applies_the_netem_without_loss(self):
        for args in (["delay", "30ms"], ["bandwidth", "2mbit"]):
            with self.subTest(args=args):
                docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))
                result = docker.run("set", *args, "outages", self._schedule(""))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                calls = (docker.state / "calls").read_text().splitlines()
                netem = [c for c in calls if "qdisc replace dev eth1" in c and "netem" in c]
                self.assertEqual(len(netem), 1, calls)
                self.assertIn("loss 0%", netem[0])
                self.assertIn("outages=0", (docker.state / "net_log").read_text())

    def test_bad_values_are_refused_before_touching_the_link(self):
        for args in (["delay", "30ms", "loss", "3%", "outages", self._schedule("1000 30000\n")],
                     ["delay", "30ms", "loss", "3%", "loss_burst", "5", "outages", self._schedule("1000 30000\n")],
                     ["delay", "30ms", "outages", self._schedule("1000 0\n")],
                     ["delay", "30ms", "outages", self._schedule("1000 30ms\n")],
                     ["delay", "30ms", "outages", str(self.directory / "missing.txt")]):
            with self.subTest(args=args):
                result = self.docker.run("set", *args)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.docker.state / "calls").exists())


TOGGLER = SCRIPT.parent / "outage-toggler.pl"
SERVER_SIDE, PUBLISHER_SIDE = "dev eth1 ", "dev eth0 "


OUTAGE_EDGE_LINE = re.compile(
    r"^\[outage\] (cut|restore) (\d+)/(\d+) target_ns=(\d+) sent_ns=(\d+) applied_by_ns=(\d+|none) late_ms=-?[\d.]+( stopped)?$",
    re.MULTILINE)


class OutageTogglerTest(unittest.TestCase):
    """The real outage toggler, run against the stubbed tc on the real clock:
    every edge cuts or restores both directions, the server-side netem (toward
    the subscriber) and the publisher-side one (the way back to the publisher),
    in one batch, and is logged with its scheduled instant, when it was sent and
    when tc had applied it; the next change stops it with the link restored and
    the reverse netem gone. Nothing here bounds how late an edge may be: that
    depends on the host's load, so the toggler logs it instead."""

    def setUp(self):
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.docker = StubbedDocker(root)
        self.toggler = pathlib.Path(self.docker.env["STUB_CONTAINER_BIN"]) / "outage-toggler"
        self.toggler.symlink_to(TOGGLER)
        self.run_dir = root / "run"
        self.run_dir.mkdir()
        self.toggler_log = root / "toggler.log"
        self.env = {"STUB_REAL_CLOCK": "1", "OUTAGE_RUN_DIR": str(self.run_dir), "OUTAGE_LOG": str(self.toggler_log)}
        self.addCleanup(self._kill_toggler)

    def _kill_toggler(self):
        pidfile = self.run_dir / "outage-toggler.pid"
        if pidfile.exists():
            with contextlib.suppress(ProcessLookupError, ValueError):
                os.kill(int(pidfile.read_text()), 15)

    def _set(self, *args: str, **env: str) -> int:
        result = self.docker.run("set", *args, **self.env, **env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return int(APPLIED_NS_LINE.findall(result.stdout)[0])

    def _set_outages(self, schedule: str, *args: str, **env: str) -> int:
        path = self.run_dir.parent / "outages.txt"
        path.write_text(schedule)
        return self._set(*args, "outages", str(path), **env)

    def _wait_for_log(self, text: str) -> None:
        deadline = time.monotonic() + 10
        while text not in (self.toggler_log.read_text() if self.toggler_log.exists() else ""):
            self.assertLess(time.monotonic(), deadline, f"the toggler never logged {text!r}")
            time.sleep(0.02)

    def _wait_for_edge_lines(self, count: int) -> None:
        deadline = time.monotonic() + 10
        batch = self.docker.state / "batch"
        while not batch.exists() or len(batch.read_text().splitlines()) < count:
            self.assertLess(time.monotonic(), deadline, "the toggler never cut the link")
            time.sleep(0.02)

    def _edges(self) -> list[str]:
        return (self.docker.state / "batch").read_text().splitlines()

    def _logged_edges(self) -> list[tuple]:
        return OUTAGE_EDGE_LINE.findall(self.toggler_log.read_text())

    def test_each_edge_switches_both_directions_in_one_batch(self):
        self._set_outages("50000 30000\n150000 30000\n", "delay", "30ms")
        self.assertTrue((self.docker.state / "reverse_qdisc").exists())
        self._wait_for_log("outages ended: 2 of 2 run")

        edges = self._edges()
        self.assertEqual([line.split(" loss ")[1] for line in edges], ["100%", "100%", "0%", "0%"] * 2)
        for forward, reverse in zip(edges[::2], edges[1::2]):
            self.assertIn(SERVER_SIDE, forward)
            self.assertIn("delay 30ms", forward)
            self.assertIn(PUBLISHER_SIDE, reverse)
            self.assertIn("delay 30ms", reverse)

    def test_every_edge_is_logged_on_the_schedule_anchored_on_the_applied_instant(self):
        applied_ns = self._set_outages("50000 30000\n150000 30000\n", "delay", "30ms")
        self._wait_for_log("outages ended: 2 of 2 run")

        logged = self._logged_edges()
        self.assertEqual([(edge, n, total) for edge, n, total, *_ in logged],
                         [("cut", "1", "2"), ("restore", "1", "2"), ("cut", "2", "2"), ("restore", "2", "2")])
        targets = [int(target) for _, _, _, target, _, _, _ in logged]
        self.assertEqual(targets, [applied_ns + ms * 1_000_000 for ms in (50, 80, 150, 180)])
        for _, _, _, target, sent, applied_by, stopped in logged:
            self.assertEqual(stopped, "")
            self.assertGreaterEqual(int(sent), int(target))
            self.assertGreaterEqual(int(applied_by), int(sent))
        self.assertIn(f"anchor_ns={applied_ns}", self.toggler_log.read_text())

    def test_a_toggler_that_dies_on_start_fails_the_change(self):
        self.toggler.unlink()
        _write_executable(self.toggler, "#!/bin/bash\necho 'cannot start tc -batch' >&2\nexit 3\n")
        path = self.run_dir.parent / "outages.txt"
        path.write_text("10000 10000\n")
        result = self.docker.run("set", "delay", "30ms", "outages", str(path), **self.env)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("APPLIED_NS=", result.stdout)
        self.assertIn("the outage toggler did not start", result.stderr)

    def test_an_edge_tc_does_not_answer_is_logged_and_the_schedule_goes_on(self):
        self._set_outages("10000 10000\n", "delay", "30ms", STUB_TC_BATCH_ACK="0")
        self._wait_for_log("outages ended: 1 of 1 run")
        self.assertEqual([applied_by for *_, applied_by, _ in self._logged_edges()], ["none", "none"])
        self.assertEqual(len(self._edges()), 4)

    def test_an_edge_tc_reports_unapplied_has_no_applied_instant(self):
        self._set_outages("10000 10000\n", "delay", "30ms", STUB_TC_BATCH_APPLIES="0")
        self._wait_for_log("outages ended: 1 of 1 run")
        cut, restore = self._logged_edges()
        self.assertEqual(cut[5], "none")
        self.assertRegex(restore[5], r"^\d+$")

    def test_the_toggler_follows_the_phase_netem_under_a_rate(self):
        self._set_outages("20000 10000\n", "bandwidth", "2mbit", "delay", "30ms")
        self._wait_for_log("outages ended")
        self.assertIn("qdisc change dev eth1 parent 1:10 handle 10: netem delay 30ms", self._edges()[0])

    def test_the_next_change_restores_both_directions(self):
        for next_change, reverse_netem_left in ((["set", "delay", "30ms"], True), (["set", "bandwidth", "2mbit"], False),
                                                (["reset"], False)):
            with self.subTest(next_change=next_change):
                (self.docker.state / "batch").unlink(missing_ok=True)
                self._set_outages("20000 10000000\n", "delay", "30ms")
                self._wait_for_edge_lines(2)
                result = self.docker.run(*next_change, **self.env)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

                self.assertEqual([line.split(" loss ")[1] for line in self._edges()], ["100%", "100%", "0%", "0%"])
                self.assertEqual((self.docker.state / "reverse_qdisc").exists(), reverse_netem_left)
                self.assertFalse((self.run_dir / "outage-toggler.pid").exists())
                self.assertIn("outages stopped: 0 of 1 run", self.toggler_log.read_text())
                self.assertEqual([(edge, stopped) for edge, *_, stopped in self._logged_edges()],
                                 [("cut", ""), ("restore", " stopped")])

    def test_outages_without_a_delay_cut_a_reverse_netem_with_no_delay(self):
        self._set_outages("20000 10000\n", "bandwidth", "2mbit")
        self._wait_for_log("outages ended")
        self.assertRegex(self._edges()[1], r"^qdisc change dev eth0 root netem delay 0ms 0ms +loss 100%$")


class ReverseDelayTest(unittest.TestCase):
    """The phase's delay and jitter apply to both directions: a netem on the
    publisher-side interface (eth0) delays the subscriber's feedback the same
    way, its jitter drawn from a seed of its own, the phase's with bit 31
    flipped; rate and loss stay on the publisher -> subscriber path. Without
    a delay or a jitter there is no reverse netem."""

    def setUp(self):
        self.docker = StubbedDocker(pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())))

    def _set(self, *args: str) -> subprocess.CompletedProcess:
        result = self.docker.run("set", *args)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def _reverse_calls(self) -> list[str]:
        return [c for c in (self.docker.state / "calls").read_text().splitlines() if PUBLISHER_SIDE in c]

    def test_delay_and_jitter_reach_the_reverse_path_rate_and_loss_do_not(self):
        self._set("bandwidth", "2mbit", "delay", "30ms", "loss", "3%", "jitter", "10ms", "seed", "7")
        replaces = [c for c in self._reverse_calls() if "qdisc replace" in c]
        self.assertEqual(len(replaces), 1, replaces)
        self.assertRegex(replaces[0], r"qdisc replace dev eth0 root netem delay 30ms 10ms +seed 2147483655$")
        self.assertTrue((self.docker.state / "reverse_qdisc").exists())

    def test_a_jitter_phase_with_no_delay_jitters_the_reverse_path_too(self):
        self._set("jitter", "50ms", "seed", "7")
        replaces = [c for c in self._reverse_calls() if "qdisc replace" in c]
        self.assertRegex(replaces[0], r"qdisc replace dev eth0 root netem delay 0ms 50ms +seed 2147483655$")

    def test_a_reverse_seed_the_kernel_drops_fails_the_change(self):
        result = self.docker.run("set", "jitter", "10ms", "seed", "7", STUB_TC_DROPS_SEED="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("APPLIED_NS=", result.stdout)

    def test_the_reverse_delay_and_the_forward_change_share_the_applied_instant(self):
        result = self._set("delay", "30ms")
        exec_id = int(APPLIED_NS_LINE.findall(result.stdout)[0]) - STAMP_BASE
        self.assertIn(exec_id, self.docker.execs_that_ran("tc qdisc replace dev eth0"))
        self.assertIn(exec_id, self.docker.execs_that_ran("tc qdisc replace dev eth1"))

    def test_without_a_delay_or_a_jitter_the_reverse_netem_goes(self):
        for change in (["set", "bandwidth", "2mbit"], ["set", "loss", "3%"], ["reset"]):
            with self.subTest(change=change):
                self._set("delay", "30ms")
                result = self.docker.run(*change)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse((self.docker.state / "reverse_qdisc").exists())

if __name__ == "__main__":
    unittest.main()
