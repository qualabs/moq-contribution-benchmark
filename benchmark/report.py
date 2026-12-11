import json
from datetime import datetime, timezone
from pathlib import Path

from benchmark import cpuset, outages, seeding
from benchmark.phase_window import PhaseWindow
from benchmark.protocols import PROTOCOLS
from benchmark.test_loader import Phase, TestCase

METRIC_LABELS = [
    ("avg_latency_ms", "Avg latency (ms)"),
    ("min_latency_ms", "Min latency (ms)"),
    ("max_latency_ms", "Max latency (ms)"),
    ("p95_latency_ms", "P-95 latency (ms)"),
    ("p50_latency_ms", "P-50 latency (ms)"),
    ("stale_frames_excluded", "Stale frames left out of latency"),
    ("frames_lost", "Frames lost"),
    ("frames_lost_i", "Frames lost (I)"),
    ("frames_lost_p", "Frames lost (P)"),
    ("frames_missing_between_sessions", "Frames lost between sessions"),
    ("session_gap_ms", "Gap between sessions (ms)"),
    ("frames_out_of_order", "Frames out of order"),
    ("frames_incomplete", "Frames received incomplete"),
    ("video_drop_count", "Video drops"),
    ("video_drop_avg_ms", "Video drop avg (ms)"),
    ("video_drop_min_ms", "Video drop min (ms)"),
    ("video_drop_max_ms", "Video drop max (ms)"),
    ("video_drop_p50_ms", "Video drop P-50 (ms)"),
    ("video_drop_p95_ms", "Video drop P-95 (ms)"),
    ("time_to_first_frame_ms", "Time to first frame (ms)"),
    ("sample_count", "Video samples"),
    ("sessions_started", "Publisher sessions started"),
]

VIDEO_METRIC_KEYS = {key for key, _ in METRIC_LABELS}
STALE_FRAMES_KEY = "stale_frames_excluded"
LATENCY_METRIC_KEYS = {key for key in VIDEO_METRIC_KEYS if key.endswith("_latency_ms")}
NO_DATA = "no data"

TRACK_METRIC_LABELS = [
    ("bandwidth_mbps", "Bandwidth (Mbit/s)"),
    ("audio_sample_count", "Audio samples"),
    ("audio_drop_count", "Audio drops"),
    ("audio_drop_avg_ms", "Audio drop avg (ms)"),
    ("audio_drop_min_ms", "Audio drop min (ms)"),
    ("audio_drop_max_ms", "Audio drop max (ms)"),
    ("audio_drop_p50_ms", "Audio drop P-50 (ms)"),
    ("audio_drop_p95_ms", "Audio drop P-95 (ms)"),
    ("track_drop_time_ms", "Track drop time (ms)"),
]

RECOVERY_METRIC_LABELS = [
    ("recovered", "Recovered"),
    ("disconnection_time_ms", "Disconnection time (ms)"),
    ("time_without_video_ms", "Time without video (ms)"),
    ("reconnection_time_ms", "Reconnection time (ms)"),
    ("reconnection_attempts", "Reconnection attempts"),
    ("post_recovery_latency_ms.avg", "Post-recovery avg latency (ms)"),
    ("post_recovery_latency_ms.min", "Post-recovery min latency (ms)"),
    ("post_recovery_latency_ms.max", "Post-recovery max latency (ms)"),
    ("post_recovery_latency_ms.p50", "Post-recovery P-50 latency (ms)"),
    ("post_recovery_latency_ms.p95", "Post-recovery P-95 latency (ms)"),
]

TIME_WITHOUT_VIDEO_KEY = "time_without_video_ms"


def generate(
    test_case: TestCase,
    results: dict[str, dict],
    run_dir: Path,
    phase_windows_by_protocol: dict[str, list[PhaseWindow]],
) -> tuple[Path, Path]:
    run_dir.mkdir(parents=True, exist_ok=True)

    md_path = run_dir / "report.md"
    md_path.write_text(to_markdown(test_case, results))

    json_path = run_dir / "report.json"
    json_path.write_text(to_json(test_case, results, phase_windows_by_protocol))

    return md_path, json_path


def _phase_data(result: dict, phase_label: str) -> dict:
    if result.get("status") in ("skipped", "error"):
        return result
    return result.get("phases", {}).get(phase_label, {})


def _filter_metrics(
    metric_labels: list[tuple[str, str]],
    allowed: list[str] | None,
) -> list[tuple[str, str]]:
    if allowed is None:
        return metric_labels
    allowed_set = dict(metric_labels)
    return [(k, allowed_set[k]) for k in allowed if k in allowed_set]


def _render_phase_table(
    metric_labels: list[tuple[str, str]],
    protocol_keys: list[str],
    results: dict[str, dict],
    phase_label: str,
) -> list[str]:
    protocol_names = [PROTOCOLS[k].name for k in protocol_keys]
    header = "| Metric | " + " | ".join(protocol_names) + " |"
    separator = "|---|" + "|".join(["---"] * len(protocol_names)) + "|"
    rows = [header, separator]

    for metric_key, metric_label in metric_labels:
        cells = []
        for pk in protocol_keys:
            data = _phase_data(results[pk], phase_label)
            if data.get("status") in ("skipped", "error"):
                cells.append("N/A")
            else:
                cells.append(_render_cell(data, metric_key))
        rows.append(f"| {metric_label} | " + " | ".join(cells) + " |")

    return rows


def _render_cell(data: dict, metric_key: str) -> str:
    """A video metric with no value reads "no data" when the lane delivered no
    video samples in the phase; any other missing value reads "N/A"."""
    val = data.get(metric_key)
    if val is not None:
        return str(val)
    return NO_DATA if data.get("no_data") and metric_key in VIDEO_METRIC_KEYS else "N/A"


def _with_stale_frames(allowed: list[str] | None) -> list[str] | None:
    """A test that shows latency also shows how many frames its latency left
    out, right after its last latency metric, whether it lists it or not."""
    if allowed is None or STALE_FRAMES_KEY in allowed:
        return allowed
    latency_positions = [i for i, key in enumerate(allowed) if key in LATENCY_METRIC_KEYS]
    if not latency_positions:
        return allowed
    after_latency = latency_positions[-1] + 1
    return allowed[:after_latency] + [STALE_FRAMES_KEY] + allowed[after_latency:]


def _render_table(
    protocol_keys: list[str],
    results: dict[str, dict],
    phase_label: str,
    allowed_metrics: list[str] | None = None,
) -> list[str]:
    return _render_phase_table(
        _filter_metrics(METRIC_LABELS, _with_stale_frames(allowed_metrics)),
        protocol_keys,
        results,
        phase_label,
    )


def _get_recovery_value(data: dict, key: str):
    if "." in key:
        outer, inner = key.split(".", 1)
        nested = data.get(outer, {})
        if not isinstance(nested, dict):
            return None
        return nested.get(inner)
    return data.get(key)


def _render_track_table(
    protocol_keys: list[str],
    results: dict[str, dict],
    phase_label: str,
    allowed_metrics: list[str] | None = None,
) -> list[str]:
    return _render_phase_table(
        _filter_metrics(TRACK_METRIC_LABELS, allowed_metrics),
        protocol_keys,
        results,
        phase_label,
    )


def _render_recovery_table(protocol_keys: list[str], results: dict[str, dict]) -> list[str]:
    protocol_names = [PROTOCOLS[k].name for k in protocol_keys]
    header = "| Metric | " + " | ".join(protocol_names) + " |"
    separator = "|---|" + "|".join(["---"] * len(protocol_names)) + "|"
    rows = [header, separator]

    for metric_key, metric_label in RECOVERY_METRIC_LABELS:
        cells = []
        for pk in protocol_keys:
            result = results[pk]
            recovery = result.get("recovery", {})
            if result.get("status") in ("skipped", "error") or not recovery:
                cells.append("N/A")
                continue
            if metric_key == TIME_WITHOUT_VIDEO_KEY:
                cells.append(_render_time_without_video(recovery))
                continue
            val = _get_recovery_value(recovery, metric_key)
            if val is None:
                cells.append("N/A")
            elif isinstance(val, bool):
                cells.append("Yes" if val else "DNR")
            else:
                cells.append(str(val))
        rows.append(f"| {metric_label} | " + " | ".join(cells) + " |")

    return rows


def _render_time_without_video(outage: dict) -> str:
    """A measured time, or the lower bound of a lane that did not come back
    within the window, which is never shown as a measured time."""
    measured = outage.get(TIME_WITHOUT_VIDEO_KEY)
    if isinstance(measured, dict):
        return _render_aggregated_time_without_video(measured, outage)
    if measured is not None:
        return str(measured)
    lower_bound = outage.get("time_without_video_lower_bound_ms")
    if lower_bound is not None:
        return f">= {lower_bound} ms (no recovery in window)"
    return "N/A"


def _render_aggregated_time_without_video(measured: dict, recovery: dict) -> str:
    """A lane with several disconnect cycles: the average over the ones that
    recovered, and how many did not, whose lower bounds are in the cycles."""
    average = "N/A" if measured.get("avg") is None else f"avg {measured['avg']}"
    unrecovered = recovery["cycle_count"] - recovery["recovery_success_count"]
    return average if not unrecovered else f"{average}, {unrecovered} of {recovery['cycle_count']} cycles DNR"


def _render_ip_change_table(protocol_keys: list[str], results: dict[str, dict]) -> list[str]:
    """One pair of rows per ip_change phase: whether video came back after the
    switch within the phase, and the time without video around it."""
    protocol_names = [PROTOCOLS[k].name for k in protocol_keys]
    rows = [
        "| Metric | " + " | ".join(protocol_names) + " |",
        "|---|" + "|".join(["---"] * len(protocol_names)) + "|",
    ]
    outages_by_lane = [results[k].get("ip_changes", []) for k in protocol_keys]
    for index in range(max((len(outages) for outages in outages_by_lane), default=0)):
        outages = [lane[index] if index < len(lane) else None for lane in outages_by_lane]
        label = next(o["phase"] for o in outages if o is not None)
        recovered = ["N/A" if o is None else ("Yes" if o["recovered"] else "DNR") for o in outages]
        times = ["N/A" if o is None else _render_time_without_video(o) for o in outages]
        rows.append(f"| Recovered, {label} | " + " | ".join(recovered) + " |")
        rows.append(f"| Time without video (ms), {label} | " + " | ".join(times) + " |")
    return rows


def _has_track_metrics(
    results: dict[str, dict],
    protocol_keys: list[str],
    allowed_metrics: list[str] | None,
) -> bool:
    track_keys = {k for k, _ in TRACK_METRIC_LABELS}
    if allowed_metrics is not None and not any(m in track_keys for m in allowed_metrics):
        return False
    return any(
        phase_data.get("audio_drop_count") is not None
        for k in protocol_keys
        for phase_data in results.get(k, {}).get("phases", {}).values()
    )




def to_markdown(test_case: TestCase, results: dict[str, dict]) -> str:
    protocol_keys = [k for k in test_case.protocols if k in results]
    now = datetime.now(timezone.utc).strftime('%Y-%m-%d %H:%M UTC')

    lines = [
        f"# Test {test_case.id}: {test_case.name}",
        "",
        *([f"**Seed:** {seeding.describe(test_case.seed, test_case.seed_source)}", ""]
          if test_case.seed is not None else []),
        f"**Date:** {now}",
        "",
        f"**CPU pinning:** {cpuset.describe()}",
        "",
    ]

    for phase in test_case.phases:
        lines.append(f"## {phase.label} ({phase.duration_seconds}s)")
        lines.append("")
        lines.extend(_render_table(protocol_keys, results, phase.label, test_case.metrics))
        lines.append("")
        if _has_track_metrics(results, protocol_keys, test_case.metrics):
            lines.append("### Track Preservation")
            lines.append("")
            lines.extend(_render_track_table(protocol_keys, results, phase.label, test_case.metrics))
            lines.append("")

    lines.extend(_render_teardown_errors(protocol_keys, results))
    lines.extend(_render_unbalanced_frame_accounting(protocol_keys, results))

    has_recovery = any(
        results.get(k, {}).get("recovery") for k in protocol_keys
    )
    if has_recovery:
        lines.append("## Recovery Summary")
        lines.append("")
        lines.extend(_render_recovery_table(protocol_keys, results))
        lines.append("")

    if any(results.get(k, {}).get("ip_changes") for k in protocol_keys):
        lines.append("## IP Change Summary")
        lines.append("")
        lines.extend(_render_ip_change_table(protocol_keys, results))
        lines.append("")

    return "\n".join(lines)


def _render_unbalanced_frame_accounting(protocol_keys: list[str], results: dict[str, dict]) -> list[str]:
    """Lanes whose phases do not add up to the run's frames (see
    stats.account_frames); report.json has the numbers of every lane."""
    unbalanced = [
        PROTOCOLS[k].name for k in protocol_keys
        if results.get(k, {}).get("frame_accounting", {}).get("balanced") is False
    ]
    if not unbalanced:
        return []
    lines = ["## Frame Accounting Mismatch", ""]
    lines += [f"- **{name}**: the phases do not add up to the run's frames; see `frame_accounting` in report.json"
              for name in unbalanced]
    return lines + [""]


def _teardown_errors(protocol_keys: list[str], results: dict[str, dict]) -> dict[str, str]:
    return {
        PROTOCOLS[k].name: results[k]["teardown_error"]
        for k in protocol_keys
        if results.get(k, {}).get("teardown_error")
    }


def _render_teardown_errors(protocol_keys: list[str], results: dict[str, dict]) -> list[str]:
    """Lanes whose teardown network reset failed. Their measurements are
    complete and reported; the error says the reset did not run to the end."""
    errors = _teardown_errors(protocol_keys, results)
    if not errors:
        return []
    lines = ["## Teardown Errors", ""]
    lines += [f"- **{name}**: {error}" for name, error in errors.items()]
    return lines + [""]


def _window_timing(window: PhaseWindow) -> dict:
    return {
        "requested_epoch_ms": window.requested_ns // 1_000_000,
        "applied_epoch_ms": window.applied_ns // 1_000_000,
        "apply_latency_ms": round(window.apply_latency_ns / 1_000_000, 2),
        "start_epoch_ms": window.start_ns // 1_000_000 if window.start_ns else None,
        "end_epoch_ms": window.end_ns // 1_000_000,
    }


def _phase_timing(
    phase_label: str,
    phase_windows_by_protocol: dict[str, list[PhaseWindow]],
) -> dict:
    """The phase's timing at the top level, kept for readers of earlier
    reports: it is the first lane's. timing_by_lane has every lane's, keyed
    like results."""
    timing_by_lane = {
        PROTOCOLS[protocol_key].name: _window_timing(window)
        for protocol_key, windows in phase_windows_by_protocol.items()
        for window in windows
        if window.phase.label == phase_label
    }
    if not timing_by_lane:
        return {}
    return {**next(iter(timing_by_lane.values())), "timing_by_lane": timing_by_lane}


def _by_lane_name(test_case: TestCase, results: dict[str, dict], key: str) -> dict:
    return {
        PROTOCOLS[k].name: results[k][key]
        for k in test_case.protocols
        if k in results and results[k].get(key)
    }


def _phase_seed(test_case: TestCase, index: int) -> int | None:
    if test_case.seed is None:
        return None
    return seeding.phase_seed(test_case.seed, test_case.id, index)


def _outage_record(phase: Phase, seed: int | None) -> dict:
    """The outages a loss_burst_ms phase cut the link for, as [start, duration]
    pairs in ms from the phase's applied instant, and the share of the phase
    they cover."""
    if phase.network.loss_burst_ms is None:
        return {}
    phase_outages = outages.for_phase(phase.network, phase.duration_seconds, seed)
    return {
        "time_in_outage_pct": round(outages.time_in_outage_percent(phase_outages, phase.duration_seconds), 3),
        "outages_ms": [
            [outage.start_us / outages.US_PER_MS, outage.duration_us / outages.US_PER_MS]
            for outage in phase_outages
        ],
    }


def to_json(
    test_case: TestCase,
    results: dict[str, dict],
    phase_windows_by_protocol: dict[str, list[PhaseWindow]] | None = None,
) -> str:
    now = datetime.now(timezone.utc).isoformat()
    windows = phase_windows_by_protocol or {}

    def _phase_results(phase_label: str) -> dict:
        return {
            PROTOCOLS[k].name: _phase_data(results[k], phase_label)
            for k in test_case.protocols
            if k in results
        }

    recovery_data = _by_lane_name(test_case, results, "recovery")
    ip_change_data = _by_lane_name(test_case, results, "ip_changes")

    csv_dirs = {
        PROTOCOLS[k].name: PROTOCOLS[k].output_dir
        for k in test_case.protocols
        if k in results and results[k].get("status") != "error"
    }

    payload = {
        "test_id": test_case.id,
        "test_name": test_case.name,
        "seed": test_case.seed,
        "seed_source": test_case.seed_source,
        "timestamp": now,
        "cpu_pinning": cpuset.recorded(),
        "csv_dirs": csv_dirs,
        "phases": [
            {
                "label": phase.label,
                "network": {
                    "rate": phase.network.rate,
                    "delay": phase.network.delay,
                    "loss": phase.network.loss,
                    "jitter": phase.network.jitter,
                    "disconnect": phase.network.disconnect,
                    "loss_burst": phase.network.loss_burst,
                    "loss_burst_ms": phase.network.loss_burst_ms,
                    "queue_limit": phase.network.queue_limit,
                    "preserve_order": phase.network.preserve_order,
                },
                "seed": _phase_seed(test_case, index),
                "duration_seconds": phase.duration_seconds,
                **_outage_record(phase, _phase_seed(test_case, index)),
                **_phase_timing(phase.label, windows),
                "results": _phase_results(phase.label),
            }
            for index, phase in enumerate(test_case.phases)
        ],
    }

    if recovery_data:
        payload["recovery"] = recovery_data
    if ip_change_data:
        payload["ip_changes"] = ip_change_data

    frame_accounting = {
        PROTOCOLS[k].name: results[k]["frame_accounting"]
        for k in test_case.protocols
        if k in results and "frame_accounting" in results[k]
    }
    if frame_accounting:
        payload["frame_accounting"] = frame_accounting

    teardown_errors = _teardown_errors([k for k in test_case.protocols if k in results], results)
    if teardown_errors:
        payload["teardown_errors"] = teardown_errors

    return json.dumps(payload, indent=2)
