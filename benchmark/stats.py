from __future__ import annotations

import math
import statistics
from dataclasses import dataclass
from typing import TYPE_CHECKING, Iterator

if TYPE_CHECKING:
    from benchmark.collector import FrameRow, SentFrame

NS_TO_MS = 1e-6
STALL_THRESHOLD_NS = 500_000_000
# How far a frame's t0 may be from the one its session predicts, and how many
# of the session's latest frames give its t0 origin (see split_sessions).
SESSION_T0_TOLERANCE_NS = 500_000_000
SESSION_ORIGIN_FRAMES = 90
# Tukey's "far out" fence: interquartile ranges above the third quartile.
ORDINARY_LATENCY_FENCE_IQRS = 3


def split_sessions(rows: list[FrameRow]) -> list[list[FrameRow]]:
    """Splits a run's frames into publisher sessions, each in frame_seq order.

    The receivers write no session id, but a publisher that reconnects starts
    a new session with frame_seq at 0 and its own t0 origin, and at a constant
    frame rate t0 - frame_seq * interval stays fixed within a session. So, in
    t0 order, a frame continues the session whose last frame predicts its t0
    from the seqs between them, or whose t0 origin predicts it, within
    SESSION_T0_TOLERANCE_NS, and whose frame_seq it exceeds (a repeat of the
    same frame, same seq and t0, stays in its session); the closest prediction
    wins, and a frame no session predicts opens a new one. That keeps two
    sessions apart when their t0 ranges overlap (the old one still sending
    when the new one starts) and when the new session's first received seq is
    above the old one's last (a subscription that starts at the next group).

    FFmpeg emits a burst at every loop of the source clip: up to 18 frames
    2 ms apart, up to 585 ms ahead of the rate, and then pauses until the rate
    catches up, up to 540 ms after the burst's last frame. The prediction from
    the last frame follows the burst; the one from the origin, t0 - frame_seq
    * interval over the session's last SESSION_ORIGIN_FRAMES frames (median,
    so a burst does not move it), places the frame after the pause. OBS's
    first frames come up to 224 ms late. The tolerance is above those and
    below what tells two sessions apart, the earlier session's length plus the
    reconnection gap (OBS waits 2 s). Old sessions that keep delivering late
    do not interleave here, because the split is by t0, not by arrival.
    """
    ordered = sorted(rows, key=lambda r: (r.t0_ns, r.frame_seq))
    interval_ns = estimate_frame_interval_ns(ordered)
    sessions: list[list[FrameRow]] = []
    for row in ordered:
        session = _session_continued_by(row, sessions, interval_ns)
        if session is None:
            session = []
            sessions.append(session)
        session.append(row)
    return [sorted(session, key=lambda r: r.frame_seq) for session in sessions]


def estimate_frame_interval_ns(rows_in_t0_order: list[FrameRow]) -> float | None:
    """The run's t0 step between consecutive frames: the median over the
    neighbours in t0 order whose frame_seq grows by one. None when there are
    none."""
    steps = [
        after.t0_ns - before.t0_ns
        for before, after in zip(rows_in_t0_order, rows_in_t0_order[1:])
        if after.frame_seq - before.frame_seq == 1
    ]
    return statistics.median(steps) if steps else None


def _session_continued_by(
    row: FrameRow, sessions: list[list[FrameRow]], interval_ns: float | None,
) -> list[FrameRow] | None:
    best, best_error_ns = None, SESSION_T0_TOLERANCE_NS
    for session in sessions:
        error_ns = _continuation_error_ns(session, row, interval_ns)
        if error_ns is not None and error_ns <= best_error_ns:
            best, best_error_ns = session, error_ns
    return best


def _continuation_error_ns(
    session: list[FrameRow], row: FrameRow, interval_ns: float | None,
) -> float | None:
    """How far row's t0 is from the closer of the t0s the session predicts for
    row's frame_seq, from its last frame and from its origin; None when row
    cannot follow the last frame because its seq does not grow. Without an
    interval estimate any growing seq follows."""
    last = session[-1]
    if (row.frame_seq, row.t0_ns) == (last.frame_seq, last.t0_ns):
        return 0
    if row.frame_seq <= last.frame_seq:
        return None
    if interval_ns is None:
        return 0
    from_last = abs((row.t0_ns - last.t0_ns) - (row.frame_seq - last.frame_seq) * interval_ns)
    from_origin = abs(row.t0_ns - row.frame_seq * interval_ns - _session_origin_ns(session, interval_ns))
    return min(from_last, from_origin)


def _session_origin_ns(session: list[FrameRow], interval_ns: float) -> float:
    return statistics.median(r.t0_ns - r.frame_seq * interval_ns for r in session[-SESSION_ORIGIN_FRAMES:])


@dataclass(frozen=True)
class FrameWindow:
    """A phase's t0 bounds, [start_ns, end_ns), over every frame of the run,
    split into sessions.

    Gap analysis needs the frames on both sides of the window: a run of missing
    frames can start before start_ns or end after end_ns, and only the received
    frames around it say how far it goes. Each missing frame is placed at the t0
    it would have had, interpolated between the received frames of its session
    around it (the encoder stamps t0 at a constant frame rate), and counts in
    the phase whose window holds that t0, the same rule the collector applies
    to received frames.

    A video drop is placed by arrival instead: it counts in the phase whose
    window holds the instant it became a drop, STALL_THRESHOLD_NS after the
    arrival (t1) of the last frame received before the gap (see
    _drop_instant_ns). The phases' bounds are the instants their changes took
    effect, so the same bounds read either clock.

    Seqs are compared inside one session only: frame_seq restarts with each
    one, so seqs of different sessions are not comparable. Between two
    sessions, the frames lost are the ones the publisher would have produced
    from the earlier session's last received frame to the later session's
    first, at the earlier session's frame interval, numbered as if the earlier
    session went on (see _missing_between_sessions). After the last
    session's last received frame, the frames lost are the ones the publisher
    would have produced up to run_end_ns, the end of the run's last phase
    (see _missing_after_last_frame); with no run_end_ns nothing is counted
    there. The switch from one session to the next is a video drop (see
    _stalls_between_sessions); sessions_started says a reconnection happened.
    """
    sessions: list[list[FrameRow]]
    start_ns: float
    end_ns: float
    # Whether the change at end_ns stops the traffic (see _stale_frames).
    path_breaks_at_end: bool = False
    # The end of the run's last phase, which bounds the loss after the last
    # received frame.
    run_end_ns: float | None = None

    @classmethod
    def over(cls, run_rows: list[FrameRow], start_ns: float, end_ns: float) -> FrameWindow:
        return cls(split_sessions(run_rows), start_ns, end_ns)

    @classmethod
    def of_run(cls, sessions: list[list[FrameRow]], run_end_ns: float | None = None) -> FrameWindow:
        return cls(sessions, float("-inf"), float("inf"), run_end_ns=run_end_ns)

    @classmethod
    def of(cls, rows: list[FrameRow]) -> FrameWindow:
        """The window that sees only the given rows, as if nothing came before
        or after them."""
        return cls.over(rows, float("-inf"), float("inf"))

    def holds(self, t0_ns: float) -> bool:
        return self.start_ns <= t0_ns < self.end_ns

    def rows_of(self, session: list[FrameRow]) -> list[FrameRow]:
        return [r for r in session if self.holds(r.t0_ns)]


def account_frames(
    sessions: list[list[FrameRow]],
    phase_bounds: list[tuple[int, int]],
    phase_results: list[dict],
    loss_from_gaps: bool = True,
) -> dict:
    """Checks that the phases count every frame of the run exactly once.

    received: every frame in the run's CSV against the phases' sample_count
    plus the frames whose t0 falls before the first phase or after the last.
    lost: the same for the frames lost by gap analysis over the whole run,
    against the phases' frames_lost; None when the loss came from
    sent_frames.csv, which this check does not cover. balanced is False when a
    frame is counted in two phases or in none of them and outside neither."""
    outside = _windows_outside(sessions, phase_bounds)
    run_end_ns = phase_bounds[-1][1] if phase_bounds else None
    received = _balance(
        total=sum(len(session) for session in sessions),
        in_phases=sum(result["sample_count"] for result in phase_results),
        outside=sum(len(window.rows_of(session)) for window in outside for session in sessions),
    )
    lost = None
    if loss_from_gaps:
        lost = _balance(
            total=_count_lost_by_gap_analysis(FrameWindow.of_run(sessions, run_end_ns))["total"],
            in_phases=sum(result["frames_lost"] or 0 for result in phase_results),
            outside=sum(_count_lost_by_gap_analysis(window)["total"] for window in outside),
        )
    return {
        "received": received,
        "lost": lost,
        "balanced": received["balanced"] and (lost is None or lost["balanced"]),
    }


def _windows_outside(sessions: list[list[FrameRow]], phase_bounds: list[tuple[int, int]]) -> list[FrameWindow]:
    if not phase_bounds:
        return [FrameWindow.of_run(sessions)]
    run_end_ns = phase_bounds[-1][1]
    return [
        FrameWindow(sessions, float("-inf"), phase_bounds[0][0], run_end_ns=run_end_ns),
        FrameWindow(sessions, run_end_ns, float("inf"), run_end_ns=run_end_ns),
    ]


def _balance(total: int, in_phases: int, outside: int) -> dict:
    return {
        "total": total,
        "in_phases": in_phases,
        "outside_phases": outside,
        "balanced": total == in_phases + outside,
    }


def compute_stall_stats(durations_ms: list[float]) -> dict:
    if not durations_ms:
        return {"count": 0, "avg_ms": None, "min_ms": None, "max_ms": None, "p50_ms": None, "p95_ms": None}
    percentiles = statistics.quantiles(durations_ms, n=100) if len(durations_ms) >= 2 else None
    return {
        "count": len(durations_ms),
        "avg_ms": round(statistics.fmean(durations_ms), 2),
        "min_ms": round(min(durations_ms), 2),
        "max_ms": round(max(durations_ms), 2),
        "p50_ms": round(percentiles[49], 2) if percentiles else None,
        "p95_ms": round(percentiles[94], 2) if percentiles else None,
    }


def compute(
    rows: list[FrameRow],
    sent_rows: list[SentFrame] | None = None,
    window: FrameWindow | None = None,
) -> dict:
    """Statistics of a phase. rows are the frames whose t0 falls in the phase;
    window, when given, is the phase over the whole run, so gaps and drops that
    cross its boundaries are split at them (see FrameWindow).

    frames_lost is every frame lost, the ones between two sessions included;
    frames_missing_between_sessions says how many of them fall in a gap
    between sessions, and session_gap_ms how much of those gaps (in t0) falls
    in the phase. They are None when the loss comes from sent_frames.csv,
    which does not tell sessions apart.

    The latency metrics leave out the phase's stale frames (see
    _stale_frames), and stale_frames_excluded says how many. Those frames
    were received: sample_count counts them, and so does frame_accounting.

    A phase with no samples says so with no_data: its latency and order
    metrics are None, not 0. Its loss and drops are None too, unless frames
    whose t0 falls in it are known to be lost: inside a session that delivered
    on both sides of it, in the gap between two sessions, or after the last
    received frame of a stream that stopped for good. Its drops are also
    known when a drop became one in it."""
    window = window or FrameWindow.of(rows)
    video_stalls = compute_stall_stats(_stall_durations_ms(window))
    loss = _count_frames_lost_by_type(rows, sent_rows, window)
    loss.update(_between_sessions(window) if not sent_rows else _UNKNOWN_BETWEEN_SESSIONS)
    sessions_started = _count_sessions_started(window)

    if not rows:
        return _no_data_result(loss, video_stalls, sessions_started, _count_lost_after_last_frame(window))

    stale = _stale_frames(rows, window)
    ordinary = [r for r in rows if all(r is not s for s in stale)]

    return {
        "sample_count": len(rows),
        "no_data": False,
        **_latency_fields(ordinary),
        "stale_frames_excluded": len(stale),
        "frames_lost": loss["total"],
        "frames_lost_i": loss["i"],
        "frames_lost_p": loss["p"],
        **_between_sessions_fields(loss),
        "frames_out_of_order": _count_out_of_order_frames(window),
        "frames_incomplete": _count_incomplete_frames(rows),
        **_video_drop_fields(video_stalls),
        "time_to_first_frame_ms": round(ordinary[0].latency_ns * NS_TO_MS, 2) if ordinary else None,
        "sessions_started": sessions_started,
    }


def _count_incomplete_frames(rows: list[FrameRow]) -> int | None:
    """Received frames whose access unit lacked slices. They are counted in
    sample_count and in the latency metrics as before, and not in frames_lost:
    this only says how many of the received ones a decoder could not show
    whole. None when the lane's receiver does not record it."""
    if all(r.complete is None for r in rows):
        return None
    return sum(1 for r in rows if r.complete is False)


def _latency_fields(rows: list[FrameRow]) -> dict:
    latencies = [r.latency_ns for r in rows]
    if not latencies:
        return {f"{name}_latency_ms": None for name in ("avg", "min", "max", "p50", "p95")}
    percentiles = statistics.quantiles(latencies, n=100) if len(latencies) >= 2 else None
    return {
        "avg_latency_ms": round(statistics.fmean(latencies) * NS_TO_MS, 2),
        "min_latency_ms": round(min(latencies) * NS_TO_MS, 2),
        "max_latency_ms": round(max(latencies) * NS_TO_MS, 2),
        "p50_latency_ms": round(percentiles[49] * NS_TO_MS, 2) if percentiles else None,
        "p95_latency_ms": round(percentiles[94] * NS_TO_MS, 2) if percentiles else None,
    }


def _stale_frames(rows: list[FrameRow], window: FrameWindow) -> list[FrameRow]:
    """The phase's frames that the next change held back: the change stops
    the traffic (a cut or an IP switch), and the frame was sent in the phase,
    arrived after the change took effect, and is late by more than a drop
    (STALL_THRESHOLD_NS) beyond the phase's ordinary latency.

    The case is a receiver that releases a frame the path broke on long
    after: SRT's demuxer hands over the last frame before a cut when the
    session ends or the next caller connects, 5-8 s late, and in a lane of
    ~113 ms it was the max of Baseline. Its latency measures the outage, not
    the phase it was sent in, and the outage is already a drop and loss.
    A change that only impairs the path is not an outage: a frame it delays
    mixes both phases' conditions, and how the transport takes the change
    is what the test measures, so it stays (a pilot run, S2, moq-obs: 62 frames
    of 3% loss arrived 14-17 s after 5% loss started, with 15.9-16.7 s of
    latency in a session of 0.7 s median).

    The ordinary latency is the phase's own: Tukey's far-out fence, Q3 +
    3 IQR, over every frame of the phase, which a handful of stale frames
    does not move. A frame that was merely in flight at the boundary arrives
    with that latency and stays; one late by less than a drop beyond it
    stays too, so a lane of sub-millisecond latency does not lose its frames
    to a few ms of jitter. A phase with fewer than two frames has no
    distribution and keeps all. A queue that grew in the last seconds before
    a cut or a switch would lose the frames it delivers after it; in every
    suite the phase before one is unimpaired."""
    if not window.path_breaks_at_end:
        return []
    late = [r for r in rows if r.t1_ns >= window.end_ns]
    if not late or len(rows) < 2:
        return []
    bound_ns = _ordinary_latency_bound_ns(rows) + STALL_THRESHOLD_NS
    return [r for r in late if r.latency_ns > bound_ns]


def _ordinary_latency_bound_ns(rows: list[FrameRow]) -> float:
    q1, _, q3 = statistics.quantiles([r.latency_ns for r in rows], n=4, method="inclusive")
    return q3 + ORDINARY_LATENCY_FENCE_IQRS * (q3 - q1)


def _no_data_result(loss: dict, video_stalls: dict, sessions_started: int, lost_after_last_frame: int) -> dict:
    """A phase without samples. Its loss is known when frames whose t0 falls
    in it are known to be lost. Its drops are known when a drop became one in
    it, or when frames received after it bracket its loss; the loss after
    the last received frame alone does not make them known: the stream
    stopped for good, and that stop ends no drop."""
    lost_across = loss["total"] > 0
    drops_known = loss["total"] > lost_after_last_frame or video_stalls["count"] > 0
    return {
        "sample_count": 0,
        "no_data": True,
        "avg_latency_ms": None,
        "min_latency_ms": None,
        "max_latency_ms": None,
        "p50_latency_ms": None,
        "p95_latency_ms": None,
        "stale_frames_excluded": None,
        "frames_lost": loss["total"] if lost_across else None,
        "frames_lost_i": loss["i"] if lost_across else None,
        "frames_lost_p": loss["p"] if lost_across else None,
        **_between_sessions_fields(loss, known=lost_across),
        "frames_out_of_order": None,
        "frames_incomplete": None,
        **_video_drop_fields(video_stalls if drops_known else compute_stall_stats([]), no_data=not drops_known),
        "time_to_first_frame_ms": None,
        "sessions_started": sessions_started,
    }


_UNKNOWN_BETWEEN_SESSIONS = {"between_sessions": None, "session_gap_ms": None}


def _between_sessions_fields(loss: dict, known: bool = True) -> dict:
    return {
        "frames_missing_between_sessions": loss["between_sessions"] if known else None,
        "session_gap_ms": loss["session_gap_ms"] if known else None,
    }


def _between_sessions(window: FrameWindow) -> dict:
    """The part of frames_lost that falls between two sessions, and the t0
    span of those gaps inside the window, in ms."""
    pairs = list(zip(window.sessions, window.sessions[1:]))
    gap_ns = sum(
        max(0.0, min(later[0].t0_ns, window.end_ns) - max(earlier[-1].t0_ns, window.start_ns))
        for earlier, later in pairs
    )
    return {
        "between_sessions": sum(len(_missing_between_sessions(earlier, later, window)) for earlier, later in pairs),
        "session_gap_ms": round(gap_ns * NS_TO_MS, 2),
    }


def _video_drop_fields(video_stalls: dict, no_data: bool = False) -> dict:
    return {
        "video_drop_count": None if no_data else video_stalls["count"],
        "video_drop_avg_ms": video_stalls["avg_ms"],
        "video_drop_min_ms": video_stalls["min_ms"],
        "video_drop_max_ms": video_stalls["max_ms"],
        "video_drop_p50_ms": video_stalls["p50_ms"],
        "video_drop_p95_ms": video_stalls["p95_ms"],
    }


def _count_frames_lost_by_type(
    rows: list[FrameRow], sent_rows: list[SentFrame] | None, window: FrameWindow,
) -> dict:
    if sent_rows:
        return _count_lost_against_sent(rows, sent_rows)
    return _count_lost_by_gap_analysis(window)


def _count_lost_against_sent(rows: list[FrameRow], sent_rows: list[SentFrame]) -> dict:
    sent_by_seq = {s.frame_seq: s.frame_type for s in sent_rows}
    received_seqs = {r.frame_seq for r in rows if r.frame_seq in sent_by_seq}
    missing = set(sent_by_seq) - received_seqs
    total = len(missing)
    if total == 0:
        return {"total": 0, "i": 0, "p": 0}
    i_lost = sum(1 for seq in missing if sent_by_seq[seq] == "I")
    return {"total": total, "i": i_lost, "p": total - i_lost}


def _count_lost_by_gap_analysis(window: FrameWindow) -> dict:
    """Sums each session's loss, the gap up to the next session included.
    The I/P split needs two I frames of the session to know its GOP: of its
    rows in the window for the frames missing inside it, of all its rows for
    the gap after it, which the window may not reach. Without them it is None."""
    total, i_lost, typed = 0, 0, True
    for missing, gop_rows in _missing_frames_by_session(window):
        if not missing:
            continue
        total += len(missing)
        session_i_lost = _count_i_frames(missing, gop_rows)
        if session_i_lost is None:
            typed = False
        else:
            i_lost += session_i_lost

    if total == 0:
        return {"total": 0, "i": 0, "p": 0}
    if not typed:
        return {"total": total, "i": None, "p": None}
    return {"total": total, "i": i_lost, "p": total - i_lost}


def _missing_frames_by_session(window: FrameWindow) -> Iterator[tuple[list[int], list[FrameRow]]]:
    """Each session's missing seqs with the rows that give their GOP: first
    the ones inside the session, then the gap up to the next session, or,
    for the last one, up to the end of the run."""
    for session, later in zip(window.sessions, window.sessions[1:] + [None]):
        yield list(_missing_seqs_in(session, window)), window.rows_of(session)
        if later is not None:
            yield _missing_between_sessions(session, later, window), session
        else:
            yield _missing_after_last_frame(session, window), session


def _count_i_frames(missing: list[int], rows: list[FrameRow]) -> int | None:
    i_seqs = sorted({r.frame_seq for r in rows if r.frame_type == "I"})
    if len(i_seqs) < 2:
        return None
    gop = min(b - a for a, b in zip(i_seqs, i_seqs[1:]))
    anchor = i_seqs[0]
    return sum(1 for seq in missing if (seq - anchor) % gop == 0)


def _missing_seqs_in(session: list[FrameRow], window: FrameWindow) -> Iterator[int]:
    for before, after in zip(session, session[1:]):
        for seq in range(before.frame_seq + 1, after.frame_seq):
            if window.holds(_interpolated_t0_ns(before, after, seq)):
                yield seq


def _missing_between_sessions(earlier: list[FrameRow], later: list[FrameRow], window: FrameWindow) -> list[int]:
    """The frames the publisher would have produced between the earlier
    session's last received frame and the later session's first one: the t0
    gap divided by the earlier session's frame interval (the later one's when
    the earlier has a single frame). They are numbered and placed as if the
    earlier session went on, so each falls in the phase that holds its t0 and
    takes the earlier session's GOP for the I/P split.

    The receiver cannot tell the frames that were sent and never arrived from
    the ones the publisher did not encode while it reconnected (OBS waits 2 s
    before retrying): both are frames the viewer did not get, and both count.
    """
    interval_ns = _frame_interval_ns(earlier) or _frame_interval_ns(later)
    if interval_ns is None:
        return []
    last = earlier[-1]
    gap_ns = later[0].t0_ns - last.t0_ns
    count = max(0, round(gap_ns / interval_ns) - 1)
    return [
        last.frame_seq + k
        for k in range(1, count + 1)
        if window.holds(last.t0_ns + k * interval_ns)
    ]


def _count_lost_after_last_frame(window: FrameWindow) -> int:
    return len(_missing_after_last_frame(window.sessions[-1], window)) if window.sessions else 0


def _missing_after_last_frame(last_session: list[FrameRow], window: FrameWindow) -> list[int]:
    """The frames the publisher would have produced after the last session's
    last received frame, up to the end of the run's last phase, at the
    session's frame interval, numbered and placed like the frames between two
    sessions (see _missing_between_sessions).

    A lane whose stream stops for good mid-run (FFmpeg's MoQ publisher dies
    13 s into an outage and never reconnects) leaves its viewer without video
    until the run ends. The receiver cannot tell the frames sent and never
    delivered from the ones never encoded after the publisher exited, and
    both count, as between two sessions: either way it is video the viewer did not get. The run's
    last phase bounds the count: what the publisher was meant to send after
    it is no part of any measurement. A lane that streams to the end
    receives frames with t0 past that bound, so nothing is counted for it."""
    if window.run_end_ns is None:
        return []
    interval_ns = _frame_interval_ns(last_session)
    if interval_ns is None:
        return []
    last = last_session[-1]
    count = max(0, math.ceil((window.run_end_ns - last.t0_ns) / interval_ns) - 1)
    # The offset is rounded before it is added: a float t0 of ~1.8e18 ns
    # is only good to 256 ns and would move a frame across a phase boundary.
    return [
        last.frame_seq + k
        for k in range(1, count + 1)
        if window.holds(last.t0_ns + round(k * interval_ns))
    ]


def _frame_interval_ns(session: list[FrameRow]) -> float | None:
    """The session's t0 step per frame_seq, the median over its received
    frames; None when it has fewer than two or its t0 does not advance."""
    steps = [
        (after.t0_ns - before.t0_ns) / (after.frame_seq - before.frame_seq)
        for before, after in zip(session, session[1:])
        if after.frame_seq > before.frame_seq
    ]
    interval_ns = statistics.median(steps) if steps else None
    return interval_ns if interval_ns and interval_ns > 0 else None


def _interpolated_t0_ns(before: FrameRow, after: FrameRow, seq: int) -> float:
    """The t0 frame `seq` would have had, between two received frames."""
    span = after.frame_seq - before.frame_seq
    if span <= 0:
        return after.t0_ns
    return before.t0_ns + (after.t0_ns - before.t0_ns) * (seq - before.frame_seq) / span


def _count_out_of_order_frames(window: FrameWindow) -> int:
    """Frames that arrived after a later frame of their own session."""
    count = 0
    for session in window.sessions:
        max_seq = -1
        for row in sorted(window.rows_of(session), key=lambda r: r.t1_ns):
            if row.frame_seq < max_seq:
                count += 1
            else:
                max_seq = row.frame_seq
    return count


def _count_sessions_started(window: FrameWindow) -> int:
    """Sessions after the run's first whose first frame falls in the window:
    each one is a publisher reconnection."""
    return sum(1 for session in window.sessions[1:] if window.holds(session[0].t0_ns))


def _stall_durations_ms(window: FrameWindow) -> list[float]:
    return _stalls_inside_sessions(window) + _stalls_between_sessions(window)


def _stalls_inside_sessions(window: FrameWindow) -> list[float]:
    return [
        round((after.t1_ns - before.t1_ns) * NS_TO_MS, 2)
        for session in window.sessions
        for before, after in zip(session, session[1:])
        if _is_drop_of(window, before, after)
    ]


def _stalls_between_sessions(window: FrameWindow) -> list[float]:
    """A switch to the next session is a drop like any other: the video stops
    at the earlier session's last frame and comes back with the later one's
    first. A later session that starts arriving before the earlier one's last
    frame is no drop."""
    return [
        round((later[0].t1_ns - earlier[-1].t1_ns) * NS_TO_MS, 2)
        for earlier, later in zip(window.sessions, window.sessions[1:])
        if _is_drop_of(window, earlier[-1], later[0])
    ]


def _is_drop_of(window: FrameWindow, last_before: FrameRow, first_after: FrameRow) -> bool:
    return (
        first_after.t1_ns - last_before.t1_ns > STALL_THRESHOLD_NS
        and window.holds(_drop_instant_ns(last_before))
    )


def _drop_instant_ns(last_before: FrameRow) -> int:
    """The arrival instant a gap becomes a drop: STALL_THRESHOLD_NS without a
    frame after the last one received.

    It is not that frame's own arrival. A change that cuts the path at a
    phase's applied instant lets through, last, a frame that arrives a few
    tens of ms before or after that instant, by chance (13-30 ms before it in
    the three outages of srt-relisten-verify2), so the drop of an outage would
    fall in the phase before it as often as not. STALL_THRESHOLD_NS later, the
    video has been stopped by the condition of the phase that caused it."""
    return last_before.t1_ns + STALL_THRESHOLD_NS
