import re
import subprocess

from benchmark.network import NetworkCommandError

_DEFAULT_NEW_IP = "10.0.1.21"
_OLD_IP = "10.0.1.20"
_IFACE = "eth0"
_NS_VALUE = re.compile(r"[0-9]+")


class IpChangeInstantError(RuntimeError):
    """The switchover exec did not end with a valid instant."""


def simulate_ip_change(publisher_container: str, new_ip: str | None = None) -> int:
    """Moves the publisher to a new IP and returns the instant, in ns, the new
    address and routes were in place, read inside the publisher container in
    the same `docker exec` that ran `ip`, like bandwidth.sh's APPLIED_NS. The
    publisher and the subscribers share the host's CLOCK_REALTIME (one VM per
    cell), so the instant is comparable with t1_ns and t0_ns."""
    target_ip = new_ip or _DEFAULT_NEW_IP
    routes = _capture_routes(publisher_container)
    stdout = _exec_sh(publisher_container, _build_switchover_script(target_ip, routes))
    return parse_switched_ns(stdout)


def parse_switched_ns(stdout: str) -> int:
    lines = stdout.strip().splitlines()
    stamp = lines[-1].strip() if lines else ""
    if not _NS_VALUE.fullmatch(stamp):
        raise IpChangeInstantError(
            f"ip change: expected the switch instant as the last line, got {stdout!r}"
        )
    return int(stamp)


def _capture_routes(container: str) -> list[str]:
    result = subprocess.run(
        ["docker", "exec", container, "ip", "route", "show"],
        capture_output=True, text=True, check=True,
    )
    return [
        line for line in result.stdout.strip().splitlines()
        if "proto kernel" not in line
    ]


def _build_switchover_script(new_ip: str, routes: list[str]) -> str:
    lines = [
        f"ip addr del {_OLD_IP}/24 dev {_IFACE}",
        f"ip addr add {new_ip}/24 dev {_IFACE}",
    ]
    for route in routes:
        clean = route.replace(f"src {_OLD_IP}", "").strip()
        lines.append(f"ip route add {clean}")
    # Read only when every step succeeded: a failed step stops the chain and
    # check=True fails the lane, so no instant is ever taken from a half switch.
    lines.append("date +%s%N")
    return " && ".join(lines)


def _exec_sh(container: str, script: str) -> str:
    try:
        result = subprocess.run(
            ["docker", "exec", container, "sh", "-c", script],
            capture_output=True, text=True, check=True,
        )
    except subprocess.CalledProcessError as error:
        raise NetworkCommandError(
            error.returncode, error.cmd, output=error.output, stderr=error.stderr
        ) from error
    return result.stdout
