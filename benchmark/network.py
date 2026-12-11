import datetime
import os
import re
import subprocess
import tempfile
import time
from pathlib import Path

from benchmark import outages as outage_schedule
from benchmark.outages import Outage
from benchmark.test_loader import NetworkCondition

SCRIPT = Path(__file__).resolve().parent.parent / "network-interceptor" / "bandwidth.sh"

# bandwidth.sh prints this line once for every command that changes the network:
# the instant the change took effect, read inside the interceptor container right
# after tc/iptables returned. The interceptor and the subscribers share the host
# kernel's CLOCK_REALTIME (one VM per cell), so it is comparable with t1_ns.
_APPLIED_NS_LINE = re.compile(r"APPLIED_NS=(.*)")
_NS_VALUE = re.compile(r"[0-9]+")
# reconnect prints it too: 1 when it removed a disconnect's rules, so
# forwarding came back at its APPLIED_NS, and 0 when there were none.
_RULES_REMOVED_LINE = re.compile(r"RULES_REMOVED=(.*)")
_FLAG_VALUE = re.compile(r"[01]")


class AppliedInstantError(RuntimeError):
    """bandwidth.sh did not report exactly one valid instant for a change, or
    exactly one valid RULES_REMOVED flag for a reconnect."""


class NetworkCommandError(subprocess.CalledProcessError):
    """bandwidth.sh exited non-zero. Unlike its base class, the message carries
    the script's stderr, so a lane's log says why the network change failed."""

    def __str__(self) -> str:
        reason = (self.stderr or "").strip()
        return f"{super().__str__()} stderr: {reason or '(empty)'}"


def apply(
    condition: NetworkCondition,
    label: str | None = None,
    seed: int | None = None,
    outages: list[Outage] | None = None,
) -> int:
    """Applies a phase's network condition and returns the instant, in ns, the
    change that defines the phase took effect inside the interceptor: the
    disconnect, the set, or, for an unimpaired phase, the change that lifted
    the previous condition. After a disconnect that is the reconnect that
    removed its rules, when traffic came back (the disconnect phase cleared the
    shaping once forwarding was blocked, so the reset after it changes
    nothing); otherwise it is the reset that clears the shaping.

    The previous condition stays in force until the new one replaces it: an
    impaired phase is never preceded by a reset, so the link does not run
    unimpaired between two phases. `set` replaces the shaping in place, and a
    disconnect clears the shaping only once forwarding is already blocked.
    reconnect runs first in every case, in case the previous phase was a
    disconnect; that is the one transition that still forwards unshaped for a
    moment, between the reconnect and the set of an impaired phase.

    `seed` seeds netem's random sequence (loss, jitter) for the phase.
    `outages`, for a phase with loss_burst_ms, are the instants the link is
    cut, counted from the instant this change takes effect.
    """
    restored_ns = _restore_forwarding(label)
    if condition.disconnect:
        disconnected_ns = _run_change("disconnect", label=label)
        _run_change("reset", label=label)
        return disconnected_ns
    if _is_unlimited(condition):
        reset_applied_ns = _run_change("reset", label=label)
        return reset_applied_ns if restored_ns is None else restored_ns
    return _set(condition, label, seed, outages or [])


def reset(label: str | None = None) -> int:
    """Restores forwarding and removes all shaping; returns the instant the
    last of the two took effect."""
    _restore_forwarding(label)
    return _run_change("reset", label=label)


def status() -> str:
    result = _run("status")
    return result.stdout


def parse_applied_ns(stdout: str, command: str) -> int:
    return int(_parse_single_line(stdout, command, "APPLIED_NS", _APPLIED_NS_LINE, _NS_VALUE))


def parse_rules_removed(stdout: str) -> bool:
    return _parse_single_line(stdout, "reconnect", "RULES_REMOVED", _RULES_REMOVED_LINE, _FLAG_VALUE) == "1"


def _parse_single_line(stdout: str, command: str, name: str, line: re.Pattern, value: re.Pattern) -> str:
    values = [
        match.group(1)
        for text in stdout.splitlines()
        if (match := line.fullmatch(text.strip()))
    ]
    if len(values) != 1:
        raise AppliedInstantError(
            f"bandwidth.sh {command}: expected one {name} line, got {len(values)}"
            f" in stdout {stdout!r}"
        )
    if not value.fullmatch(values[0]):
        raise AppliedInstantError(
            f"bandwidth.sh {command}: malformed {name} value {values[0]!r}"
        )
    return values[0]


def _restore_forwarding(label: str | None) -> int | None:
    """Runs reconnect; returns the instant forwarding came back, or None when
    no disconnect was in force and there was nothing to restore."""
    stdout = _run("reconnect", label=label).stdout
    applied_ns = parse_applied_ns(stdout, "reconnect")
    return applied_ns if parse_rules_removed(stdout) else None


def _set(condition: NetworkCondition, label: str | None, seed: int | None, outages: list[Outage]) -> int:
    if condition.loss_burst_ms is None:
        return _run_set(_set_args(condition, seed), label)
    with tempfile.NamedTemporaryFile("w", prefix="outages-", suffix=".txt") as schedule:
        schedule.write(outage_schedule.to_lines(outages))
        schedule.flush()
        return _run_set(_set_args(condition, seed) + ["outages", schedule.name], label)


def _set_args(condition: NetworkCondition, seed: int | None) -> list[str]:
    args = ["set"]
    if condition.rate:
        args += ["bandwidth", condition.rate]
    if condition.delay != "0ms":
        args += ["delay", condition.delay]
    if condition.loss != "0%" and condition.loss_burst_ms is None:
        args += ["loss", condition.loss]
    if condition.jitter != "0ms":
        args += ["jitter", condition.jitter]
    if condition.distribution:
        args += ["distribution", condition.distribution]
    if condition.loss_burst is not None:
        args += ["loss_burst", str(condition.loss_burst)]
    if condition.queue_limit is not None:
        args += ["queue_limit", str(condition.queue_limit)]
    if condition.preserve_order:
        args += ["preserve_order"]
    if seed is not None:
        args += ["seed", str(seed)]
    return args


def _run_set(args: list[str], label: str | None) -> int:
    t_ns = time.time_ns()
    print(f"  [tc] set at {t_ns} ({_clock(t_ns)}) args={args[1:]}")
    applied_ns = _run_change(*args, label=label)
    t_done_ns = time.time_ns()
    print(f"  [tc] applied at {applied_ns} ({_clock(applied_ns)}),"
          f" done at {t_done_ns} ({_clock(t_done_ns)})")
    return applied_ns


def _clock(t_ns: int) -> str:
    return datetime.datetime.fromtimestamp(t_ns / 1e9).strftime("%H:%M:%S.%f")


def _is_unlimited(condition: NetworkCondition) -> bool:
    return (
        condition.rate is None
        and condition.loss == "0%"
        and condition.delay == "0ms"
        and condition.jitter == "0ms"
    )


def _run_change(*args: str, label: str | None = None) -> int:
    result = _run(*args, label=label)
    return parse_applied_ns(result.stdout, args[0])


def _run(*args: str, label: str | None = None) -> subprocess.CompletedProcess:
    # bandwidth.sh tags the event it writes to the interceptor's container log —
    # and therefore to the per-protocol run.log — with this label.
    env = {**os.environ, "NET_LOG_LABEL": label} if label else None
    try:
        return subprocess.run(
            [str(SCRIPT), *args],
            capture_output=True,
            text=True,
            check=True,
            env=env,
        )
    except subprocess.CalledProcessError as error:
        raise NetworkCommandError(
            error.returncode, error.cmd, output=error.output, stderr=error.stderr
        ) from error
