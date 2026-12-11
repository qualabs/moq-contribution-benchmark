from dataclasses import dataclass
from pathlib import Path

import yaml


TESTS_DIR = Path(__file__).resolve().parent / "tests"

DEFAULT_PROTOCOLS = [
    "moq-obs", "moq-ffmpeg",
    "srt-obs-0", "srt-ffmpeg-0",
    "rtmp-obs", "rtmp-ffmpeg",
    "webrtc-obs", "webrtc-ffmpeg",
]


@dataclass(frozen=True)
class NetworkCondition:
    rate: str | None = None
    delay: str = "0ms"
    loss: str = "0%"
    jitter: str = "0ms"
    distribution: str | None = None
    disconnect: bool = False
    loss_burst: int | None = None
    loss_burst_ms: int | None = None
    queue_limit: int | None = None
    preserve_order: bool = False


UNLIMITED = NetworkCondition()


@dataclass(frozen=True)
class Phase:
    label: str
    network: NetworkCondition
    duration_seconds: int
    action: str | None = None
    new_ip: str | None = None

    @property
    def breaks_the_path(self) -> bool:
        """Whether the phase's change stops the traffic between publisher and
        receiver: a cut (100% loss or a disconnect) or a switch of the
        publisher's IP."""
        return self.network.loss == "100%" or self.network.disconnect or self.action == "ip_change"


TRACKS_VALUES = {"audio_video", "video", "audio"}
DEFAULT_TRACKS = "audio_video"


@dataclass(frozen=True)
class TestCase:
    id: str
    name: str
    protocols: list[str]
    phases: list[Phase]
    tracks: str = DEFAULT_TRACKS
    dump: bool = False
    metrics: list[str] | None = None
    seed: int | None = None
    seed_source: str | None = None

    @property
    def total_duration(self) -> int:
        return sum(p.duration_seconds for p in self.phases)


def _parse_network(raw: dict | None) -> NetworkCondition:
    if not raw:
        return UNLIMITED
    condition = NetworkCondition(
        rate=raw.get("rate"),
        delay=raw.get("delay", "0ms"),
        loss=raw.get("loss", "0%"),
        jitter=raw.get("jitter", "0ms"),
        distribution=raw.get("distribution"),
        disconnect=raw.get("disconnect", False),
        loss_burst=raw.get("loss_burst"),
        loss_burst_ms=raw.get("loss_burst_ms"),
        queue_limit=raw.get("queue_limit"),
        preserve_order=raw.get("preserve_order", False),
    )
    if not isinstance(condition.preserve_order, bool):
        raise ValueError(f"preserve_order must be true or false, got '{condition.preserve_order}'")
    if condition.loss_burst is not None:
        _check_loss_burst(condition)
    if condition.loss_burst_ms is not None:
        _check_loss_burst_ms(condition)
    if condition.queue_limit is not None:
        _check_queue_limit(condition)
    return condition


def _check_queue_limit(condition: NetworkCondition) -> None:
    if not _is_whole_number(condition.queue_limit) or condition.queue_limit < 1:
        raise ValueError(f"queue_limit must be a whole number of packets, got '{condition.queue_limit}'")
    if not condition.rate:
        raise ValueError("queue_limit bounds the queue behind a rate cap; it needs a rate")


def _check_loss_burst(condition: NetworkCondition) -> None:
    if not _is_whole_number(condition.loss_burst) or condition.loss_burst < 1:
        raise ValueError(f"loss_burst must be a whole number of packets, got '{condition.loss_burst}'")
    max_loss = _max_burst_loss(condition.loss_burst)
    if not 0 < _percent(condition.loss) <= max_loss:
        raise ValueError(
            f"loss_burst {condition.loss_burst} needs a loss above 0% and at most {max_loss:g}%, "
            f"got '{condition.loss}'"
        )


def _check_loss_burst_ms(condition: NetworkCondition) -> None:
    if not _is_whole_number(condition.loss_burst_ms) or condition.loss_burst_ms < 1:
        raise ValueError(f"loss_burst_ms must be a whole number of milliseconds, got '{condition.loss_burst_ms}'")
    if condition.loss_burst is not None:
        raise ValueError("loss_burst and loss_burst_ms are two models of the same loss; give one")
    if condition.disconnect:
        raise ValueError("loss_burst_ms cuts the link in outages; a disconnect phase cuts it for good")
    if not 0 < _percent(condition.loss) < 100:
        raise ValueError(
            f"loss_burst_ms needs a loss above 0% and below 100% (the time spent in outage), "
            f"got '{condition.loss}'"
        )


def _max_burst_loss(burst: int) -> float:
    """The highest loss netem's gemodel takes for bursts of `burst` packets:
    above it, p = loss / (burst * (1 - loss)) exceeds 100% and tc refuses it."""
    return 100 * burst / (burst + 1)


def _is_whole_number(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _percent(value: str) -> float:
    """"3%" -> 3.0. Raises ValueError for anything else."""
    if not isinstance(value, str) or not value.endswith("%"):
        raise ValueError(f"expected a percentage such as 3%, got '{value}'")
    return float(value[:-1])


def _parse_seed(raw) -> int | None:
    if raw is None:
        return None
    if not isinstance(raw, int) or isinstance(raw, bool) or raw < 0:
        raise ValueError(f"seed must be a non-negative integer, got '{raw}'")
    return raw


def _parse_phases(raw_phases: list[dict]) -> list[Phase]:
    return [
        Phase(
            label=p["label"],
            network=_parse_network(p.get("network")),
            duration_seconds=p.get("duration", 0),
            action=p.get("action"),
            new_ip=p.get("new_ip"),
        )
        for p in raw_phases
    ]


def _parse_tracks(raw: str | None) -> str:
    if raw is None:
        return DEFAULT_TRACKS
    if raw not in TRACKS_VALUES:
        raise ValueError(f"Invalid tracks value '{raw}'. Must be one of: {sorted(TRACKS_VALUES)}")
    return raw


def _extract_suite_id(path: Path) -> int:
    return int(path.stem.split("_", 1)[0])


def _parse_test_file(path: Path) -> list[TestCase]:
    suite_id = _extract_suite_id(path)

    with open(path) as f:
        data = yaml.safe_load(f)

    protocols = data.get("protocols", DEFAULT_PROTOCOLS)
    suite_tracks = _parse_tracks(data.get("tracks"))

    suite_dump = bool(data.get("dump", False))
    suite_metrics = data.get("metrics")
    suite_seed = _parse_seed(data.get("seed"))
    seed_source = "suite" if suite_seed is not None else None

    if "tests" in data:
        return [
            TestCase(
                id=f"{suite_id}.{i + 1}",
                name=t["name"],
                protocols=t.get("protocols", protocols),
                phases=_parse_phases(t["phases"]),
                tracks=_parse_tracks(t.get("tracks", suite_tracks)),
                dump=bool(t.get("dump", suite_dump)),
                metrics=t.get("metrics", suite_metrics),
                seed=suite_seed,
                seed_source=seed_source,
            )
            for i, t in enumerate(data["tests"])
        ]

    return [
        TestCase(
            id=str(suite_id),
            name=data["name"],
            protocols=protocols,
            phases=_parse_phases(data["phases"]),
            tracks=suite_tracks,
            dump=suite_dump,
            metrics=suite_metrics,
            seed=suite_seed,
            seed_source=seed_source,
        )
    ]


def _load_all() -> dict[int, list[TestCase]]:
    suites: dict[int, list[TestCase]] = {}
    for path in sorted(TESTS_DIR.glob("*.yaml")):
        suite_id = _extract_suite_id(path)
        suites[suite_id] = _parse_test_file(path)
    return suites


SUITES: dict[int, list[TestCase]] = _load_all()
