from __future__ import annotations

import csv
import io
from dataclasses import dataclass
from typing import TYPE_CHECKING

from benchmark.stats import STALL_THRESHOLD_NS, compute_stall_stats

if TYPE_CHECKING:
    from benchmark.collector import FrameRow

NS_TO_MS = 1e-6
VIDEO_DROP_THRESHOLD_NS = 500_000_000


@dataclass
class AudioRow:
    t1_ns: int
    frame_index: int


def parse_audio_rows(raw_csv: str, start_ns: int, end_ns: int) -> list[AudioRow]:
    rows = []
    for row in csv.reader(io.StringIO(raw_csv)):
        if len(row) < 2:
            continue
        try:
            t1 = int(row[0])
            idx = int(row[1])
        except ValueError:
            continue
        if start_ns <= t1 < end_ns:
            rows.append(AudioRow(t1_ns=t1, frame_index=idx))
    return rows


def compute_audio_stalls(audio_rows: list[AudioRow]) -> dict:
    durations_ms = [
        round((audio_rows[i].t1_ns - audio_rows[i - 1].t1_ns) * NS_TO_MS, 2)
        for i in range(1, len(audio_rows))
        if audio_rows[i].t1_ns - audio_rows[i - 1].t1_ns > STALL_THRESHOLD_NS
    ]
    return compute_stall_stats(durations_ms)


def compute_track_drop_time_ms(
    video_rows: list[FrameRow], applied_ns: int, end_ns: int
) -> float | None:
    if not video_rows:
        return None
    last = max(video_rows, key=lambda r: r.t1_ns)
    if end_ns - last.t1_ns < VIDEO_DROP_THRESHOLD_NS:
        return None
    return round((last.t1_ns - applied_ns) * NS_TO_MS, 2)


def parse_bandwidth_mbps(rate: str | None) -> float | None:
    if not rate:
        return None
    normalized = rate.lower().strip()
    if normalized.endswith("mbit"):
        return float(normalized[:-4])
    if normalized.endswith("kbit"):
        return float(normalized[:-4]) / 1000
    if normalized.endswith("gbit"):
        return float(normalized[:-4]) * 1000
    return None
