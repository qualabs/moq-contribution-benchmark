import csv
import io
from dataclasses import dataclass


@dataclass
class FrameRow:
    t1_ns: int
    t0_ns: int
    latency_ns: int
    frame_seq: int
    frame_type: str = ""
    # Whether the access unit came with all its slices; None when the lane's
    # receiver does not say (see protocols.SEI_PROBE_COLUMNS).
    complete: bool | None = None


@dataclass
class SentFrame:
    t0_ns: int
    frame_seq: int
    frame_type: str


def parse(raw_logs: str, columns: tuple[str, ...], start_ns: int, end_ns: int) -> list[int]:
    t1_idx = columns.index("t1_ns")
    latency_idx = columns.index("latency_ns")

    latencies = []
    for row in csv.reader(io.StringIO(raw_logs)):
        if len(row) <= max(t1_idx, latency_idx):
            continue
        try:
            t1 = int(row[t1_idx])
            latency = int(row[latency_idx])
        except ValueError:
            continue
        if start_ns <= t1 <= end_ns:
            latencies.append(latency)

    return latencies


def parse_rows(raw_logs: str, columns: tuple[str, ...], start_ns: int, end_ns: int) -> list[FrameRow]:
    t1_idx = columns.index("t1_ns")
    t0_idx = columns.index("t0_ns")
    latency_idx = columns.index("latency_ns")
    seq_idx = columns.index("frame_seq")
    ft_idx = columns.index("frame_type") if "frame_type" in columns else None
    complete_idx = columns.index("complete") if "complete" in columns else None

    rows = []
    for row in csv.reader(io.StringIO(raw_logs)):
        if len(row) <= max(t1_idx, t0_idx, latency_idx, seq_idx):
            continue
        try:
            t1 = int(row[t1_idx])
            t0 = int(row[t0_idx])
            latency = int(row[latency_idx])
            seq = int(row[seq_idx])
        except ValueError:
            continue
        ft = row[ft_idx].strip() if ft_idx is not None and ft_idx < len(row) else ""
        complete = _parse_complete(row[complete_idx]) if complete_idx is not None and complete_idx < len(row) else None
        if start_ns <= t0 < end_ns:
            rows.append(FrameRow(t1_ns=t1, t0_ns=t0, latency_ns=latency, frame_seq=seq, frame_type=ft,
                                 complete=complete))

    rows.sort(key=lambda r: r.frame_seq)
    return rows


def _parse_complete(field: str) -> bool | None:
    return {"1": True, "0": False}.get(field.strip())


def parse_sent_rows(raw_logs: str, start_ns: int, end_ns: int) -> list[SentFrame]:
    rows = []
    for row in csv.reader(io.StringIO(raw_logs)):
        if len(row) < 3:
            continue
        try:
            t0 = int(row[0])
            seq = int(row[1])
        except ValueError:
            continue
        ft = row[2].strip()
        if start_ns <= t0 < end_ns:
            rows.append(SentFrame(t0_ns=t0, frame_seq=seq, frame_type=ft))

    rows.sort(key=lambda r: r.frame_seq)
    return rows
