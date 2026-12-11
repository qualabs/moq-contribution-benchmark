"""Outages that come and go in time, the way WiFi interference or a cellular
fade cuts a link: a two-state Gilbert-Elliott model whose states last a time,
not a number of packets.

netem's own burst model (`loss_burst`, gemodel) moves between states once per
packet, so a burst lasts as long as the sender keeps sending: a QUIC sender that
backs off while its packets are lost holds the link in the bad state for
seconds. Here the link is cut for exponentially distributed outages with mean
`loss_burst_ms`, separated by exponentially distributed gaps whose mean makes
the time in outage average the phase's `loss`. Every packet sent during an
outage is lost, whatever the sender does.

The schedule depends only on the phase's loss, burst length, duration and seed,
so the orchestrator that applies it and the report that records it compute the
same one, and every lane of a run gets the same outages.
"""
import random
from typing import NamedTuple

from benchmark.test_loader import NetworkCondition

US_PER_MS = 1000
US_PER_S = 1_000_000


class Outage(NamedTuple):
    """An outage, in µs from the instant the phase's change took effect."""
    start_us: int
    duration_us: int


def for_phase(condition: NetworkCondition, duration_seconds: int, seed: int | None) -> list[Outage]:
    """The outages of a phase; none when it has no loss_burst_ms."""
    if condition.loss_burst_ms is None:
        return []
    if seed is None:
        raise ValueError("a phase with loss_burst_ms needs a seed to draw its outages from")
    return schedule(float(condition.loss.rstrip("%")), condition.loss_burst_ms, duration_seconds, seed)


def schedule(loss_percent: float, mean_outage_ms: float, duration_seconds: float, seed: int) -> list[Outage]:
    """Outages over `duration_seconds`, starting with a gap. The last one is
    cut at the end of the duration."""
    rng = random.Random(seed)
    loss = loss_percent / 100
    mean_outage_us = mean_outage_ms * US_PER_MS
    mean_gap_us = mean_outage_us * (1 - loss) / loss
    end_us = round(duration_seconds * US_PER_S)

    outages = []
    elapsed_us = rng.expovariate(1 / mean_gap_us)
    while round(elapsed_us) < end_us:
        start_us = round(elapsed_us)
        duration_us = max(1, round(rng.expovariate(1 / mean_outage_us)))
        outages.append(Outage(start_us, min(duration_us, end_us - start_us)))
        elapsed_us += duration_us + rng.expovariate(1 / mean_gap_us)
    return outages


def time_in_outage_percent(outages: list[Outage], duration_seconds: float) -> float:
    return 100 * sum(outage.duration_us for outage in outages) / (duration_seconds * US_PER_S)


def to_lines(outages: list[Outage]) -> str:
    """The schedule as bandwidth.sh's `outages` file takes it: one
    `<start_us> <duration_us>` line per outage."""
    return "".join(f"{outage.start_us} {outage.duration_us}\n" for outage in outages)
