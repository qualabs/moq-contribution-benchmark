"""Optionally turns the segmentation and receive offloads off on every
interface a lane's media crosses, and records them.

With the offloads on (docker's veth default), the publisher's TCP (TSO/GSO)
and UDP (UDP_SEGMENT) sends cross the veth pair and the bridge as one skb of
several packets, are forwarded by the interceptor as that one skb, and reach
netem on its server-net interface still aggregated: software GSO segments
after the qdisc dequeues, in validate_xmit_skb. netem then drops or delays
the whole aggregate as one packet. With the offloads off on the publisher's
interface, validate_xmit_skb segments at the publisher's own transmit, so
every interface after it, netem's included, sees MTU-sized packets; GRO off
on the interceptor keeps them from being merged again on its receive side.

NETWORK_OFFLOADS=off turns them off on every eth* interface of the
interceptor, the lane's publisher and its subscriber, and on the host-side
veth peer of each, right after the lane's containers start and before its
first phase. It reads `ethtool -k` before and after, and again when the
phases end, writes the three readings to the lane's offloads.json, and fails
the lane when any watched feature is still on. Unset (or "default") changes
nothing and writes nothing, as before this module.

ethtool runs in a short-lived container of the interceptor's image (which
carries ethtool) joined to the target's network namespace, or to the host's
for the veth peers: the orchestrator itself runs in a container that only
has the docker socket.
"""
import json
import os
import pathlib
import re
import subprocess
import time
from dataclasses import dataclass

from benchmark.protocols import Protocol

MODE_ENV = "NETWORK_OFFLOADS"
MODE_DEFAULT = "default"
MODE_OFF = "off"
MODES = (MODE_DEFAULT, MODE_OFF)

INTERCEPTOR_CONTAINER = "network-interceptor"
RECORD_FILE = "offloads.json"

# What `ethtool -K` is asked to turn off. A feature the device does not have,
# or has fixed off, makes its own -K fail; the reading after decides.
FEATURES_TO_DISABLE = (
    "tso", "gso", "gro", "lro",
    "tx-udp-segmentation", "rx-gro-list", "rx-udp-gro-forwarding",
)
# The `ethtool -k` names that must read "off" afterwards: segmentation of
# TCP and UDP, and receive aggregation. The tunnel segmentation features
# (tx-gre-segmentation and the like) stay as they are: no lane tunnels.
WATCHED_FEATURES = frozenset({
    "tcp-segmentation-offload", "tx-tcp-segmentation", "tx-tcp6-segmentation",
    "tx-tcp-ecn-segmentation", "tx-tcp-mangleid-segmentation", "tx-udp-segmentation",
    "generic-segmentation-offload", "generic-receive-offload", "large-receive-offload",
    "rx-gro-list", "rx-udp-gro-forwarding",
})
_FEATURE_LINE = re.compile(r"^\s*([a-z0-9_-]+): (on|off)(?: \[(fixed|requested [a-z]+)\])?\s*$")

# "at_end" of an interface whose container exited before the end of the lane.
EXITED_AT_END = "container exited"

_IFACE_MARK = "@@iface"
_READ_MARK = "@@read"


class OffloadsError(RuntimeError):
    """The offloads could not be read or turned off, or a watched feature is
    still on."""


@dataclass(frozen=True)
class Interface:
    netns: str          # a container's name, or "host"
    name: str
    ifindex: int
    peer_ifindex: int   # iflink: the veth peer's index in the host namespace

    def key(self) -> str:
        return f"{self.netns}/{self.name}"


def requested_mode() -> str:
    mode = os.environ.get(MODE_ENV, "").strip() or MODE_DEFAULT
    if mode not in MODES:
        raise OffloadsError(f"{MODE_ENV}={mode!r}: expected one of {', '.join(MODES)}")
    return mode


def is_requested() -> bool:
    return requested_mode() == MODE_OFF


def parse_features(ethtool_k: str) -> dict[str, str]:
    """`ethtool -k` as {feature: "on" | "off" | "on [fixed]" | ...}."""
    features = {}
    for line in ethtool_k.splitlines():
        match = _FEATURE_LINE.match(line)
        if match:
            name, state, note = match.groups()
            features[name] = f"{state} [{note}]" if note else state
    return features


def still_on(features: dict[str, str]) -> list[str]:
    """The watched features of one reading that are not off."""
    return sorted(
        name for name, state in features.items()
        if name in WATCHED_FEATURES and not state.startswith("off")
    )


def disable_for_lane(protocol: Protocol, protocol_dir: pathlib.Path) -> dict:
    """Turns the offloads off on the lane's interfaces and returns the record
    it wrote, with the readings before and after. Raises OffloadsError when a
    watched feature is still on."""
    containers = lane_containers(protocol)
    readings = {}
    interfaces = []
    for container in containers:
        found = _run_script(container, _container_script(apply=True))
        interfaces += found.interfaces
        readings.update(found.readings)
    host = _run_script("host", _host_script([i.peer_ifindex for i in interfaces], apply=True))
    interfaces += host.interfaces
    readings.update(host.readings)
    record = {
        "requested": MODE_OFF,
        "applied_ns": time.time_ns(),
        "features_disabled": list(FEATURES_TO_DISABLE),
        "interfaces": [_interface_record(i, readings) for i in interfaces],
    }
    _write(protocol_dir, record)
    _print_summary(record)
    _require_off(record, "after")
    return record


def verify_at_end(protocol_dir: pathlib.Path, record: dict) -> None:
    """Reads the offloads again once the phases are over, adds the reading as
    "at_end" and fails the lane if anything came back on.

    A container that already exited has no namespace to read, and its host
    veth peers went with it: their "at_end" says "container exited (<code>)"
    instead of a reading, and they do not fail the lane. A publisher that gives
    up under the condition (srt-ffmpeg in an outage, webrtc-ffmpeg in a
    capacity drop) is the lane's outcome, not a fault of the offloads, and its
    "after" reading already showed them off before the first phase."""
    containers = sorted({i["netns"] for i in record["interfaces"] if i["netns"] != "host"})
    exited = {c: code for c in containers if (code := _exit_code_if_exited(c)) is not None}
    gone_peers = {
        i["peer_ifindex"]: exited[i["netns"]] for i in record["interfaces"] if i["netns"] in exited
    }
    readings = {}
    for container in containers:
        if container not in exited:
            readings.update(_run_script(container, _container_script(apply=False)).readings)
    host_indexes = [
        i["ifindex"] for i in record["interfaces"] if i["netns"] == "host" and i["ifindex"] not in gone_peers
    ]
    if host_indexes:
        readings.update(_run_script("host", _host_script(host_indexes, apply=False)).readings)
    for interface in record["interfaces"]:
        code = exited.get(interface["netns"])
        if interface["netns"] == "host":
            code = gone_peers.get(interface["ifindex"])
        if code is not None:
            interface["at_end"] = f"{EXITED_AT_END} ({code})"
        else:
            key = f"{interface['netns']}/{interface['name']}"
            interface["at_end"] = readings.get(key, {}).get("after", {})
    record["verified_at_end_ns"] = time.time_ns()
    _write(protocol_dir, record)
    _require_off(record, "at_end")
    verified = sum(1 for i in record["interfaces"] if isinstance(i["at_end"], dict))
    print(f"  [offloads] still off on {verified} interfaces at the end of the lane"
          + (f"; not read in exited {', '.join(sorted(exited))}" if exited else ""))


def lane_containers(protocol: Protocol) -> list[str]:
    return [INTERCEPTOR_CONTAINER, protocol.publisher_container, protocol.subscriber_container]


@dataclass(frozen=True)
class _ScriptOutput:
    interfaces: list[Interface]
    readings: dict[str, dict[str, dict[str, str]]]   # key -> {"before"|"after": features}


def parse_script_output(netns: str, stdout: str) -> _ScriptOutput:
    """Splits the helper's output: an "@@iface NAME IFINDEX IFLINK" line per
    interface, then "@@read before|after" lines each followed by the
    interface's `ethtool -k`."""
    interfaces = []
    readings: dict[str, dict[str, dict[str, str]]] = {}
    current = None
    phase = None
    chunk: list[str] = []

    def flush() -> None:
        if current is not None and phase is not None:
            readings.setdefault(current.key(), {})[phase] = parse_features("\n".join(chunk))

    for line in stdout.splitlines():
        if line.startswith(_IFACE_MARK):
            flush()
            name, ifindex, iflink = line.split()[1:4]
            current = Interface(netns, name, int(ifindex), int(iflink))
            interfaces.append(current)
            phase, chunk = None, []
        elif line.startswith(_READ_MARK):
            flush()
            phase, chunk = line.split()[1], []
        else:
            chunk.append(line)
    flush()
    if not interfaces:
        raise OffloadsError(f"offloads: no interface found in {netns}'s network namespace")
    return _ScriptOutput(interfaces, readings)


def _container_script(apply: bool) -> str:
    # docker names a container's interfaces eth0, eth1...; the loopback and
    # any tunnel device the kernel adds to every namespace carry no media.
    return _script("$(ls /sys/class/net | grep '^eth')", apply)


def _host_script(ifindexes: list[int], apply: bool) -> str:
    # The peers by index: their names are docker's, and only the index is
    # known from inside each container (iflink).
    wanted = " ".join(str(i) for i in ifindexes)
    names = (
        "$(for d in /sys/class/net/*; do "
        f"case \" {wanted} \" in *\" $(cat $d/ifindex) \"*) basename $d;; esac; done)"
    )
    return _script(names, apply)


def _script(names: str, apply: bool) -> str:
    disable = " ".join(f"ethtool -K \"$i\" {feature} off 2>/dev/null;" for feature in FEATURES_TO_DISABLE)
    steps = [
        f"for i in {names}; do",
        f'echo "{_IFACE_MARK} $i $(cat /sys/class/net/$i/ifindex) $(cat /sys/class/net/$i/iflink)";',
        f'echo "{_READ_MARK} {"before" if apply else "after"}"; ethtool -k "$i" || exit 1;',
    ]
    if apply:
        steps += [disable, f'echo "{_READ_MARK} after"; ethtool -k "$i" || exit 1;']
    steps.append("done")
    return " ".join(steps)


def _run_script(netns: str, script: str) -> _ScriptOutput:
    network = "host" if netns == "host" else f"container:{netns}"
    argv = [
        "docker", "run", "--rm", "--network", network, "--cap-add", "NET_ADMIN",
        *_cpuset_args(), "--entrypoint", "sh", _helper_image(), "-c", script,
    ]
    try:
        result = subprocess.run(argv, capture_output=True, text=True, check=True)
    except subprocess.CalledProcessError as error:
        raise OffloadsError(
            f"offloads: ethtool in {netns}'s network namespace exited {error.returncode}:"
            f" {(error.stderr or '').strip() or '(no stderr)'}"
        ) from error
    return parse_script_output(netns, result.stdout)


def _exit_code_if_exited(container: str) -> str | None:
    """The container's exit code once it stopped running, None while it runs.
    A container docker no longer knows reads as exited with code "unknown"."""
    result = subprocess.run(
        ["docker", "inspect", "--format", "{{.State.Running}} {{.State.ExitCode}}", container],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        return "unknown"
    running, _, code = result.stdout.strip().partition(" ")
    return None if running == "true" else (code or "unknown")


def _helper_image() -> str:
    result = subprocess.run(
        ["docker", "inspect", "--format", "{{.Image}}", INTERCEPTOR_CONTAINER],
        capture_output=True, text=True,
    )
    image = result.stdout.strip()
    if result.returncode != 0 or not image:
        raise OffloadsError(
            f"offloads: cannot read {INTERCEPTOR_CONTAINER}'s image: {result.stderr.strip() or '(no stderr)'}"
        )
    return image


def _cpuset_args() -> list[str]:
    # Like every helper of the lane, off the measured cores.
    cpuset = os.environ.get("HOUSEKEEPING_CPUSET", "").strip()
    return ["--cpuset-cpus", cpuset] if cpuset else []


def _interface_record(interface: Interface, readings: dict) -> dict:
    reading = readings.get(interface.key(), {})
    return {
        "netns": interface.netns,
        "name": interface.name,
        "ifindex": interface.ifindex,
        "peer_ifindex": interface.peer_ifindex,
        "before": reading.get("before", {}),
        "after": reading.get("after", {}),
    }


def _require_off(record: dict, reading: str) -> None:
    failures = []
    for interface in record["interfaces"]:
        features = interface.get(reading) or {}
        if isinstance(features, str) and features.startswith(EXITED_AT_END):
            continue
        if not features:
            failures.append(f"{interface['netns']}/{interface['name']}: no {reading} reading")
            continue
        on = still_on(features)
        if on:
            failures.append(f"{interface['netns']}/{interface['name']}: {', '.join(on)}")
    if failures:
        raise OffloadsError(f"offloads still on {reading}: {'; '.join(failures)}")


def _write(protocol_dir: pathlib.Path, record: dict) -> None:
    (protocol_dir / RECORD_FILE).write_text(json.dumps(record, indent=2) + "\n")


def _print_summary(record: dict) -> None:
    for interface in record["interfaces"]:
        before = still_on(interface["before"])
        print(f"  [offloads] {interface['netns']}/{interface['name']}: on before: {', '.join(before) or 'none'};"
              f" on after: {', '.join(still_on(interface['after'])) or 'none'}")
