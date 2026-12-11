"""CPU pinning for the measured containers.

The three variables below name the cores each role may run on. Empty means no
restriction, which is the default: a repository with no .env behaves exactly as
it did before. docker-compose.yml passes them straight through to docker's
--cpuset-cpus, so they are core ids, not core counts.
"""

import os
import subprocess
import sys

PUBLISHER = "PUBLISHER_CPUSET"
SUBSCRIBER = "SUBSCRIBER_CPUSET"
HOUSEKEEPING = "HOUSEKEEPING_CPUSET"
VARIABLES = (PUBLISHER, SUBSCRIBER, HOUSEKEEPING)

ENCODER_THREADS = "VIDEO_X264_THREADS"
ENCODING_CONFIG = "publishers/encoding.env"

_SIBLINGS = "/sys/devices/system/cpu/cpu{}/topology/thread_siblings_list"


class InvalidCpuset(Exception):
    pass


def parse(spec: str) -> set[int]:
    cpus: set[int] = set()
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            first_text, _, last_text = part.partition("-")
            first, last = _cpu_id(first_text, part), _cpu_id(last_text, part)
            if last < first:
                raise InvalidCpuset(f"{part!r} runs backwards")
            cpus.update(range(first, last + 1))
        else:
            cpus.add(_cpu_id(part, part))
    if not cpus:
        raise InvalidCpuset("names no cpu")
    return cpus


def _cpu_id(text: str, part: str) -> int:
    try:
        value = int(text)
    except ValueError:
        raise InvalidCpuset(f"{part!r} is not a cpu id or range") from None
    if value < 0:
        raise InvalidCpuset(f"{part!r} is negative")
    return value


def configured() -> dict[str, str]:
    return {name: os.environ.get(name, "").strip() for name in VARIABLES}


def recorded(project_root: str | None = None) -> dict[str, str | None]:
    """What a report records of the pinning: the three cpusets and the x264
    thread count the publishers read from ENCODING_CONFIG (None when the
    file cannot be read). The publishers source that file and nothing
    overrides it, so its value is the one in effect."""
    root = project_root if project_root is not None else os.environ.get("PROJECT_ROOT", ".")
    return {**configured(), ENCODER_THREADS: encoder_threads(root)}


def is_pinned() -> bool:
    return any(configured().values())


def describe() -> str:
    values = {name: spec for name, spec in configured().items() if spec}
    if not values:
        return "off"
    return " ".join(f"{name.split('_')[0].lower()}={spec}" for name, spec in values.items())


def host_cpu_count() -> int | None:
    """The daemon's core count, which is what docker validates a cpuset against.

    Read through docker rather than os.cpu_count() because the orchestrator runs
    inside a container, where its own cpuset would be reported instead.
    """
    try:
        output = subprocess.run(
            ["docker", "info", "--format", "{{.NCPU}}"],
            capture_output=True, text=True, timeout=30, check=True,
        ).stdout.strip()
        return int(output)
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def check(project_root: str = ".") -> list[str]:
    """Validate the configured cpusets, returning the warnings worth printing.

    Raises InvalidCpuset for anything docker would reject at container start,
    where the failure is late and reads as an unrelated startup error.
    """
    values = configured()
    parsed: dict[str, set[int]] = {}
    for name, spec in values.items():
        if not spec:
            continue
        try:
            parsed[name] = parse(spec)
        except InvalidCpuset as error:
            raise InvalidCpuset(f"{name}={spec!r}: {error}") from None

    if not parsed:
        return []

    warnings = []
    available = host_cpu_count()
    if available is not None:
        for name, cpus in parsed.items():
            beyond = sorted(cpu for cpu in cpus if cpu >= available)
            if beyond:
                raise InvalidCpuset(
                    f"{name}={values[name]!r} names cpu {beyond[0]}, but this host has "
                    f"{available} (0-{available - 1})"
                )

    measured = (PUBLISHER, SUBSCRIBER)
    if all(name in parsed for name in measured):
        shared = parsed[PUBLISHER] & parsed[SUBSCRIBER]
        if shared:
            warnings.append(
                f"{PUBLISHER} and {SUBSCRIBER} share cpu {_format(shared)}: "
                "the publisher and the subscriber will still compete"
            )

    if available is not None:
        spare = set(range(available)) - set().union(*parsed.values())
        if not spare:
            warnings.append(
                "every cpu is assigned: nothing is left for dockerd and the softirq "
                "that dequeues netem, which is where the shaping actually runs"
            )

    if PUBLISHER in parsed and encoder_threads(project_root) == "":
        warnings.append(
            f"{PUBLISHER} is set but {ENCODER_THREADS} is empty in {ENCODING_CONFIG}: "
            "x264 reads its thread count from the affinity mask, so the encoder "
            "changes with the cpuset and runs are not comparable across allocations"
        )

    return warnings


def encoder_threads(project_root: str) -> str | None:
    """The VIDEO_X264_THREADS set in ENCODING_CONFIG, "" when it is empty or
    missing, and None when the file cannot be read."""
    path = os.path.join(project_root, ENCODING_CONFIG)
    try:
        with open(path) as config:
            for line in config:
                name, separator, value = line.partition("=")
                if separator and name.strip() == ENCODER_THREADS:
                    return value.strip()
    except OSError:
        return None
    return ""


def _format(cpus: set[int]) -> str:
    return ",".join(str(cpu) for cpu in sorted(cpus))


def _physical_cores() -> list[list[int]] | None:
    """Logical cpus grouped by the physical core they share, lowest id first.

    Returns None where the topology is not exposed, which is every non-Linux
    host: there the siblings are unknown and an allocation cannot avoid putting
    two roles on two threads of one core.
    """
    available = host_cpu_count()
    if available is None:
        return None

    cores: dict[tuple[int, ...], list[int]] = {}
    for cpu in range(available):
        try:
            with open(_SIBLINGS.format(cpu)) as topology:
                siblings = tuple(sorted(parse(topology.read().strip())))
        except (OSError, InvalidCpuset):
            return None
        cores.setdefault(siblings, []).append(cpu)
    return [sorted(group) for _, group in sorted(cores.items())]


def _budget(available: int) -> tuple[int, int] | None:
    if available < 8:
        return None
    if available < 16:
        return 4, 2
    return 6, 4


def suggest() -> str:
    available = host_cpu_count()
    if available is None:
        return "Cannot reach the docker daemon to read its cpu count."

    budget = _budget(available)
    if budget is None:
        return (
            f"This host has {available} cpus. Leave the cpusets empty: boxing the OBS "
            "publisher into a share this small costs more in dropped frames than the "
            "scheduler noise the pinning removes."
        )

    publisher_size, subscriber_size = budget
    cores = _physical_cores()
    if cores is None:
        cores = [[cpu] for cpu in range(available)]
        note = (
            "No sibling topology here, so this split ignores hyperthreading. Re-run it "
            "on the benchmark VM before trusting the ranges."
        )
    else:
        note = f"{len(cores)} physical cores, {available} logical."

    allocation: dict[str, list[int]] = {name: [] for name in VARIABLES}
    remaining = list(cores)
    for name, size in ((PUBLISHER, publisher_size), (SUBSCRIBER, subscriber_size)):
        while len(allocation[name]) < size and remaining:
            allocation[name].extend(remaining.pop(0))
    for group in remaining:
        allocation[HOUSEKEEPING].extend(group)

    lines = [note, ""]
    for name in VARIABLES:
        cpus = allocation[name]
        lines.append(f"{name}={_format(set(cpus))}" if cpus else f"{name}=")
    lines.append("")
    lines.append(
        f"Set {ENCODER_THREADS} in {ENCODING_CONFIG} to "
        f"{len(allocation[PUBLISHER]) or 'the publisher core count'} to keep the encoder "
        "fixed across allocations."
    )
    return "\n".join(lines)


def main() -> int:
    argument = sys.argv[1] if len(sys.argv) > 1 else "--check"

    if argument == "--suggest":
        print(suggest())
        return 0

    if argument != "--check":
        print(f"usage: {sys.argv[0]} [--check|--suggest]", file=sys.stderr)
        return 2

    try:
        warnings = check(os.environ.get("PROJECT_ROOT", "."))
    except InvalidCpuset as error:
        print(f"cpu pinning: {error}", file=sys.stderr)
        return 1

    for warning in warnings:
        print(f"cpu pinning warning: {warning}", file=sys.stderr)
    print(f"cpu pinning: {describe()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
