from __future__ import annotations

from typing import TYPE_CHECKING, NamedTuple

if TYPE_CHECKING:
    from benchmark.test_loader import Phase


class PhaseWindow(NamedTuple):
    """When a phase ran, in ns since the epoch.

    requested_ns is the host clock right before the orchestrator asked for the
    phase's network change; it is kept for audit only. applied_ns is the instant
    the change that defines the phase took effect: inside the interceptor for a
    network change, inside the publisher for an ip_change phase. Every metric
    anchored on the change uses it.

    [start_ns, end_ns) bounds the frames the phase's statistics read (by t0).
    start_ns is applied_ns, for the first phase too: frames sent before the
    first change belong to no phase. end_ns is the next phase's applied_ns:
    the frames sent while the next change was on its way ran under this
    phase's condition and are this phase's. The last phase ends at the host
    clock when its duration elapsed, so the phases tile the run from the first
    change to that instant with no gap and no overlap.
    """

    phase: Phase
    requested_ns: int
    applied_ns: int
    start_ns: int
    end_ns: int

    @property
    def apply_latency_ns(self) -> int:
        return self.applied_ns - self.requested_ns
