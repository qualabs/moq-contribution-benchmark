from __future__ import annotations

import statistics
from typing import TYPE_CHECKING

from benchmark import collector, stats

if TYPE_CHECKING:
    from benchmark.collector import FrameRow
    from benchmark.phase_window import PhaseWindow
    from benchmark.test_loader import Phase

NS_TO_MS = 1e-6
STREAM_DROP_THRESHOLD_NS = 500_000_000
STEADY_STATE_OFFSET_NS = 5_000_000_000
# A frame sent before an event and received within this many times the lane's
# latency after it was in flight, and the viewer saw it before the outage.
IN_FLIGHT_LATENCY_FACTOR = 2
# The frames whose latency sets that bound: sent in this span before the
# event and received before it.
LATENCY_REFERENCE_NS = 5_000_000_000


def compute_recovery_cycles(
    raw_csv: str,
    csv_columns: tuple[str, ...],
    phase_windows: list[PhaseWindow],
) -> dict:
    pairs = _find_disconnect_recovery_pairs(phase_windows)
    if not pairs:
        return {}

    all_rows = collector.parse_rows(raw_csv, csv_columns, 0, 2**63)

    results = []
    for disconnect_pw, recovery_pw in pairs:
        result = _analyze_cycle(all_rows, disconnect_pw, recovery_pw)
        results.append(result)

    return _aggregate(results)


def compute_ip_change_outages(
    raw_csv: str,
    csv_columns: tuple[str, ...],
    phase_windows: list[PhaseWindow],
) -> list[dict]:
    """The time without video around each ip_change phase's switch, one entry
    per ip_change phase in run order. The video stops at the last frame sent
    before the switch that the viewer saw before the outage (see
    _last_frame_seen_before) and comes back with the first frame sent after it
    (t0 at or after the applied instant), possibly from a new publisher
    session, received within the phase. Both ends are the ones the Recovery
    Summary uses around a disconnect."""
    ip_change_windows = [pw for pw in phase_windows if pw.phase.action == "ip_change"]
    if not ip_change_windows:
        return []

    all_rows = collector.parse_rows(raw_csv, csv_columns, 0, 2**63)
    outages = []
    for window in ip_change_windows:
        last_before = _last_frame_seen_before(all_rows, window.applied_ns)
        first_back = _first_frame_sent_since(all_rows, window.applied_ns, window.end_ns)
        outages.append({
            "phase": window.phase.label,
            "recovered": first_back is not None,
            **_time_without_video(last_before, first_back, window.end_ns),
        })
    return outages


def _last_frame_seen_before(all_rows: list[FrameRow], instant_ns: int) -> FrameRow | None:
    """The last frame (by t1) sent before the event and received while it was
    still in flight: within IN_FLIGHT_LATENCY_FACTOR times the lane's latency
    after the event. Taking only the frames received before the event would
    leave out the ones in flight at it, which the viewer did see, and inflate
    the time without video by one latency, the lane's own, which handicaps a
    high-latency lane against a low-latency one. Crediting any frame sent
    before the event would take one released much later, such as the SRT
    receiver's frame released on end of stream ~5.1 s after a cut, as the
    last one before the outage. Without frames to measure the latency on,
    only the frames received before the event count."""
    sent_before = [r for r in all_rows if r.t0_ns < instant_ns]
    latency_ns = _latency_before(sent_before, instant_ns)
    arrival_bound_ns = instant_ns + IN_FLIGHT_LATENCY_FACTOR * latency_ns if latency_ns else instant_ns
    seen = [r for r in sent_before if r.t1_ns < arrival_bound_ns]
    return max(seen, key=lambda r: r.t1_ns) if seen else None


def _latency_before(sent_before: list[FrameRow], instant_ns: int) -> float | None:
    """The lane's median latency over the frames sent in the
    LATENCY_REFERENCE_NS before the event and received before it."""
    reference = [
        r.latency_ns for r in sent_before
        if r.t0_ns >= instant_ns - LATENCY_REFERENCE_NS and r.t1_ns < instant_ns
    ]
    return statistics.median(reference) if reference else None


def _first_frame_sent_since(all_rows: list[FrameRow], instant_ns: int, until_t1_ns: int) -> FrameRow | None:
    sent_since = [r for r in all_rows if r.t0_ns >= instant_ns and r.t1_ns <= until_t1_ns]
    return min(sent_since, key=lambda r: r.t1_ns) if sent_since else None


def _time_without_video(
    last_before: FrameRow | None, first_back: FrameRow | None, window_end_ns: int,
) -> dict:
    """From the last frame received before the event to the first one that
    shows the stream came back, in ms. When none came back within the window,
    only a lower bound is known, up to the window's end; it is never reported
    as a measured time."""
    if last_before is None:
        return {"time_without_video_ms": None, "time_without_video_lower_bound_ms": None}
    if first_back is None:
        return {
            "time_without_video_ms": None,
            "time_without_video_lower_bound_ms": _ns_to_ms(window_end_ns - last_before.t1_ns),
        }
    return {
        "time_without_video_ms": _ns_to_ms(first_back.t1_ns - last_before.t1_ns),
        "time_without_video_lower_bound_ms": None,
    }


def _ns_to_ms(duration_ns: int) -> float:
    return round(duration_ns * NS_TO_MS, 2)


def _is_disconnect_phase(phase: Phase) -> bool:
    return phase.network.loss == "100%" or phase.network.disconnect


def _find_disconnect_recovery_pairs(
    phase_windows: list[PhaseWindow],
) -> list[tuple[PhaseWindow, PhaseWindow]]:
    pairs = []
    for i in range(len(phase_windows) - 1):
        current = phase_windows[i]
        next_pw = phase_windows[i + 1]
        if _is_disconnect_phase(current.phase) and not _is_disconnect_phase(next_pw.phase):
            pairs.append((current, next_pw))
    return pairs


def _analyze_cycle(
    all_rows: list[FrameRow],
    disconnect_pw: PhaseWindow,
    recovery_pw: PhaseWindow,
) -> dict:
    disconnect_applied_ns = disconnect_pw.applied_ns
    recovery_applied_ns = recovery_pw.applied_ns

    last_pre_frame = _last_frame_seen_before(all_rows, disconnect_applied_ns)
    recovery_rows = _recovery_rows(all_rows, disconnect_applied_ns, recovery_pw)

    if not recovery_rows:
        return {
            "recovered": False,
            "reconnection_time_ms": None,
            "disconnection_time_ms": None,
            **_time_without_video(last_pre_frame, None, recovery_pw.end_ns),
            "reconnection_attempts": 0,
            "post_recovery_latency_ms": _empty_latency_stats(),
        }

    first_recovery_frame = min(recovery_rows, key=lambda r: r.t1_ns)
    reconnection_time_ms = _ns_to_ms(first_recovery_frame.t1_ns - recovery_applied_ns)
    time_without_video = _time_without_video(last_pre_frame, first_recovery_frame, recovery_pw.end_ns)

    reconnection_attempts = _count_reconnection_attempts(recovery_rows, recovery_applied_ns)

    steady_state_threshold = recovery_applied_ns + STEADY_STATE_OFFSET_NS
    steady_rows = [r for r in recovery_rows if r.t1_ns >= steady_state_threshold]
    post_recovery_latency = _compute_latency_stats(steady_rows)

    return {
        "recovered": True,
        "reconnection_time_ms": reconnection_time_ms,
        "disconnection_time_ms": time_without_video["time_without_video_ms"],
        **time_without_video,
        "reconnection_attempts": reconnection_attempts,
        "post_recovery_latency_ms": post_recovery_latency,
    }


def _recovery_rows(
    all_rows: list[FrameRow], disconnect_applied_ns: int, recovery_pw: PhaseWindow,
) -> list[FrameRow]:
    """The frames that show the stream came back, received in the recovery
    phase (t1): the ones sent after the restore took effect (t0), and every
    frame of a publisher session that started after the outage did (see
    stats.split_sessions), which is a reconnection.

    A frame of the session that was live at the cut and was sent before the
    restore does not count, however late it arrives. Sent before the cut, it
    is an SRT receiver's tsdemux releasing the last PES it held on end of
    stream, ~5.1 s after the cut. Sent during the cut, it is a queue flushed
    on the way out: FFmpeg's MoQ publisher dies 13 s into the outage and, as
    it closes, delivers the 78-80 frames it sent in the cut's first 2.6 s
    (pinning-verify, 5.1 and 5.2), 9.7 s after the restore, and nothing
    after them. Neither says the stream came back. A session that recovers
    in place, with no reconnection, delivers frames sent after the restore."""
    return [
        r
        for session in stats.split_sessions(all_rows)
        for r in session
        if (r.t0_ns >= recovery_pw.applied_ns or _started_at_or_after(session, disconnect_applied_ns))
        and recovery_pw.applied_ns <= r.t1_ns <= recovery_pw.end_ns
    ]


def _started_at_or_after(session: list[FrameRow], instant_ns: int) -> bool:
    return min(r.t0_ns for r in session) >= instant_ns


def _count_reconnection_attempts(rows: list[FrameRow], recovery_applied_ns: int) -> int:
    early_cutoff = recovery_applied_ns + STEADY_STATE_OFFSET_NS
    early_rows = sorted(
        [r for r in rows if r.t1_ns <= early_cutoff],
        key=lambda r: r.t1_ns,
    )
    if not early_rows:
        return 0

    attempts = 1
    for i in range(1, len(early_rows)):
        if early_rows[i].t1_ns - early_rows[i - 1].t1_ns > STREAM_DROP_THRESHOLD_NS:
            attempts += 1
    return attempts


def _compute_latency_stats(rows: list[FrameRow]) -> dict:
    if not rows:
        return _empty_latency_stats()

    latencies = [r.latency_ns for r in rows]
    percentiles = statistics.quantiles(latencies, n=100) if len(latencies) >= 2 else None

    return {
        "avg": round(statistics.fmean(latencies) * NS_TO_MS, 2),
        "min": round(min(latencies) * NS_TO_MS, 2),
        "max": round(max(latencies) * NS_TO_MS, 2),
        "p50": round(percentiles[49] * NS_TO_MS, 2) if percentiles else None,
        "p95": round(percentiles[94] * NS_TO_MS, 2) if percentiles else None,
    }


def _empty_latency_stats() -> dict:
    return {"avg": None, "min": None, "max": None, "p50": None, "p95": None}


def _aggregate(results: list[dict]) -> dict:
    if len(results) == 1:
        return results[0]

    successful = [r for r in results if r["recovered"]]
    reconnection_times = [r["reconnection_time_ms"] for r in successful if r["reconnection_time_ms"] is not None]
    disconnection_times = [r["disconnection_time_ms"] for r in successful if r["disconnection_time_ms"] is not None]
    attempt_counts = [r["reconnection_attempts"] for r in successful]

    return {
        "cycle_count": len(results),
        "recovery_success_count": len(successful),
        "reconnection_time_ms": _percentile_stats(reconnection_times),
        "disconnection_time_ms": _percentile_stats(disconnection_times),
        "time_without_video_ms": _percentile_stats(disconnection_times),
        "reconnection_attempts": _basic_stats(attempt_counts),
        "cycles": results,
    }


def _percentile_stats(values: list[float]) -> dict:
    if not values:
        return {"avg": None, "min": None, "max": None, "p50": None, "p95": None}

    percentiles = statistics.quantiles(values, n=100) if len(values) >= 2 else None
    return {
        "avg": round(statistics.fmean(values), 2),
        "min": round(min(values), 2),
        "max": round(max(values), 2),
        "p50": round(percentiles[49], 2) if percentiles else None,
        "p95": round(percentiles[94], 2) if percentiles else None,
    }


def _basic_stats(values: list[int | float]) -> dict:
    if not values:
        return {"avg": None, "min": None, "max": None}
    return {
        "avg": round(statistics.fmean(values), 2),
        "min": min(values),
        "max": max(values),
    }
