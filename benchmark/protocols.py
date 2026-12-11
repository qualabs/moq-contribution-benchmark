from dataclasses import dataclass, field


@dataclass(frozen=True)
class Protocol:
    name: str
    profile: str
    publisher_container: str
    subscriber_container: str
    csv_columns: tuple[str, ...]
    output_dir: str
    env: dict[str, str] = field(default_factory=dict)
    ready_timeout_seconds: int = 60

# The receivers that count frames with the shared SEI probe (RTMP, SRT and
# WebRTC, subscribers/shared/decoder) also say whether each access unit came
# with all its slices. The MoQ receiver writes no such column: libmoq hands it
# whole objects only (see README, "Complete access units").
SEI_PROBE_COLUMNS = ("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type", "complete")

PROTOCOLS: dict[str, Protocol] = {
    "rtmp-ffmpeg": Protocol(
        name="RTMP FFmpeg",
        profile="rtmp-ffmpeg",
        publisher_container="rtmp-ffmpeg-publisher",
        subscriber_container="rtmp-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="rtmp-ffmpeg",
    ),
    "rtmp-ffmpeg-nodelay": Protocol(
        name="RTMP FFmpeg TCP_NODELAY",
        profile="rtmp-ffmpeg",
        publisher_container="rtmp-ffmpeg-publisher",
        subscriber_container="rtmp-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="rtmp-ffmpeg-nodelay",
        env={"RTMP_TCP_NODELAY": "1"},
    ),
    "rtmp-obs": Protocol(
        name="RTMP OBS",
        profile="rtmp-obs",
        publisher_container="rtmp-obs-publisher",
        subscriber_container="rtmp-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="rtmp-obs",
        ready_timeout_seconds=180,
    ),
    "srt-ffmpeg-0": Protocol(
        name="SRT FFmpeg 0ms",
        profile="srt-ffmpeg",
        publisher_container="srt-ffmpeg-publisher",
        subscriber_container="srt-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="srt-ffmpeg-0",
        env={"SRT_LATENCY_MS": "0"},
    ),
    "srt-ffmpeg-120": Protocol(
        name="SRT FFmpeg 120ms",
        profile="srt-ffmpeg",
        publisher_container="srt-ffmpeg-publisher",
        subscriber_container="srt-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="srt-ffmpeg-120",
        env={"SRT_LATENCY_MS": "120"},
    ),
    "srt-ffmpeg-250": Protocol(
        name="SRT FFmpeg 250ms",
        profile="srt-ffmpeg",
        publisher_container="srt-ffmpeg-publisher",
        subscriber_container="srt-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="srt-ffmpeg-250",
        env={"SRT_LATENCY_MS": "250"},
    ),
    "srt-ffmpeg-450": Protocol(
        name="SRT FFmpeg 450ms",
        profile="srt-ffmpeg",
        publisher_container="srt-ffmpeg-publisher",
        subscriber_container="srt-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="srt-ffmpeg-450",
        env={"SRT_LATENCY_MS": "450"},
    ),
    "srt-obs-0": Protocol(
        name="SRT OBS 0ms",
        profile="srt-obs",
        publisher_container="srt-obs-publisher",
        subscriber_container="srt-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="srt-obs-0",
        env={"SRT_LATENCY_MS": "0"},
        ready_timeout_seconds=180,
    ),
    "srt-obs-120": Protocol(
        name="SRT OBS 120ms",
        profile="srt-obs",
        publisher_container="srt-obs-publisher",
        subscriber_container="srt-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="srt-obs-120",
        env={"SRT_LATENCY_MS": "120"},
        ready_timeout_seconds=180,
    ),
    "srt-obs-250": Protocol(
        name="SRT OBS 250ms",
        profile="srt-obs",
        publisher_container="srt-obs-publisher",
        subscriber_container="srt-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="srt-obs-250",
        env={"SRT_LATENCY_MS": "250"},
        ready_timeout_seconds=180,
    ),
    "srt-obs-450": Protocol(
        name="SRT OBS 450ms",
        profile="srt-obs",
        publisher_container="srt-obs-publisher",
        subscriber_container="srt-server",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="srt-obs-450",
        env={"SRT_LATENCY_MS": "450"},
        ready_timeout_seconds=180,
    ),
    "webrtc-ffmpeg": Protocol(
        name="WebRTC FFmpeg",
        profile="webrtc-ffmpeg",
        publisher_container="webrtc-ffmpeg-publisher",
        subscriber_container="webrtc-receiver",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="webrtc-ffmpeg",
    ),
    "webrtc-obs": Protocol(
        name="WebRTC OBS",
        profile="webrtc-obs",
        publisher_container="webrtc-obs-publisher",
        subscriber_container="webrtc-receiver",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="webrtc-obs",
        ready_timeout_seconds=180,
    ),
    # The lanes above run webrtcbin with a 0 ms jitter buffer and no NACK, so
    # a lost packet is never asked for again. These let the receiver repair
    # loss with generic NACK on video, as a browser does (RTX when the
    # publisher offers it), wait webrtcbin's default 200 ms for it, and answer
    # reduced-size RTCP when offered, which FFmpeg's whip muxer needs to read
    # a NACK at all. "nack" in the key marks the repair, and the number is
    # how long the jitter buffer waits for it, as srt-<publisher>-<ms> names
    # SRT's latency.
    "webrtc-ffmpeg-nack200": Protocol(
        name="WebRTC FFmpeg NACK 200ms",
        profile="webrtc-ffmpeg",
        publisher_container="webrtc-ffmpeg-publisher",
        subscriber_container="webrtc-receiver",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="webrtc-ffmpeg-nack200",
        env={"WEBRTC_JITTER_BUFFER_MS": "200", "WEBRTC_NACK": "1", "WEBRTC_RTCP_RSIZE": "1"},
    ),
    "webrtc-obs-nack200": Protocol(
        name="WebRTC OBS NACK 200ms",
        profile="webrtc-obs",
        publisher_container="webrtc-obs-publisher",
        subscriber_container="webrtc-receiver",
        csv_columns=SEI_PROBE_COLUMNS,
        output_dir="webrtc-obs-nack200",
        env={"WEBRTC_JITTER_BUFFER_MS": "200", "WEBRTC_NACK": "1", "WEBRTC_RTCP_RSIZE": "1"},
        ready_timeout_seconds=180,
    ),
    "moq-ffmpeg": Protocol(
        name="MoQ FFmpeg",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg",
    ),
    # What moq-lite's max-latency and ascending flag were, on MoQ: the receiver
    # asks for an OBJECT_DELIVERY_TIMEOUT (an object older than that is never
    # sent) and a group order. moq-ffmpeg-<ms> takes the newest group first,
    # as moq-lite did by default; -asc the oldest. A group order shows once
    # the backlog spans groups, past the 2 s GOP: hence 4000.
    "moq-ffmpeg-70": Protocol(
        name="MoQ FFmpeg 70ms",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-70",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "70", "MOQ_GROUP_ORDER": "desc"},
    ),
    "moq-ffmpeg-125": Protocol(
        name="MoQ FFmpeg 125ms",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-125",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "125", "MOQ_GROUP_ORDER": "desc"},
    ),
    "moq-ffmpeg-200": Protocol(
        name="MoQ FFmpeg 200ms",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-200",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "200", "MOQ_GROUP_ORDER": "desc"},
    ),
    "moq-ffmpeg-500": Protocol(
        name="MoQ FFmpeg 500ms",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-500",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "500", "MOQ_GROUP_ORDER": "desc"},
    ),
    "moq-ffmpeg-1000": Protocol(
        name="MoQ FFmpeg 1000ms",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-1000",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "1000", "MOQ_GROUP_ORDER": "desc"},
    ),
    "moq-ffmpeg-2000": Protocol(
        name="MoQ FFmpeg 2000ms",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-2000",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "2000", "MOQ_GROUP_ORDER": "desc"},
    ),
    "moq-ffmpeg-4000": Protocol(
        name="MoQ FFmpeg 4000ms",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-4000",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "4000", "MOQ_GROUP_ORDER": "desc"},
    ),
    # Newest group first with no timeout, said explicitly: moq-ffmpeg sends no
    # group order, which leaves it to the publisher's preference and, absent
    # one, to Ascending, so it is not the descending baseline.
    "moq-ffmpeg-inf": Protocol(
        name="MoQ FFmpeg desc",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-inf",
        env={"MOQ_GROUP_ORDER": "desc"},
    ),
    "moq-ffmpeg-inf-asc": Protocol(
        name="MoQ FFmpeg asc",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-inf-asc",
        env={"MOQ_GROUP_ORDER": "asc"},
    ),
    "moq-ffmpeg-70-asc": Protocol(
        name="MoQ FFmpeg 70ms asc",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-70-asc",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "70", "MOQ_GROUP_ORDER": "asc"},
    ),
    "moq-ffmpeg-125-asc": Protocol(
        name="MoQ FFmpeg 125ms asc",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-125-asc",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "125", "MOQ_GROUP_ORDER": "asc"},
    ),
    "moq-ffmpeg-200-asc": Protocol(
        name="MoQ FFmpeg 200ms asc",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-200-asc",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "200", "MOQ_GROUP_ORDER": "asc"},
    ),
    "moq-ffmpeg-500-asc": Protocol(
        name="MoQ FFmpeg 500ms asc",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-500-asc",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "500", "MOQ_GROUP_ORDER": "asc"},
    ),
    "moq-ffmpeg-1000-asc": Protocol(
        name="MoQ FFmpeg 1000ms asc",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-1000-asc",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "1000", "MOQ_GROUP_ORDER": "asc"},
    ),
    "moq-ffmpeg-4000-asc": Protocol(
        name="MoQ FFmpeg 4000ms asc",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-4000-asc",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "4000", "MOQ_GROUP_ORDER": "asc"},
    ),
    # The same request with a SUBGROUP_DELIVERY_TIMEOUT instead: the publisher
    # gives up on a whole subgroup once it is older than that, rather than on
    # each object. "sg" in the key marks the subgroup timeout, so these never
    # read as the OBJECT ones above; no suffix is descending, as there.
    "moq-ffmpeg-sg125": Protocol(
        name="MoQ FFmpeg subgroup 125ms",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-sg125",
        env={"MOQ_SUBGROUP_DELIVERY_TIMEOUT_MS": "125", "MOQ_GROUP_ORDER": "desc"},
    ),
    "moq-ffmpeg-sg2000": Protocol(
        name="MoQ FFmpeg subgroup 2000ms",
        profile="moq-ffmpeg",
        publisher_container="moq-ffmpeg-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-ffmpeg-sg2000",
        env={"MOQ_SUBGROUP_DELIVERY_TIMEOUT_MS": "2000", "MOQ_GROUP_ORDER": "desc"},
    ),
    "moq-obs": Protocol(
        name="MoQ OBS",
        profile="moq-obs",
        publisher_container="moq-obs-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-obs",
        ready_timeout_seconds=180,
    ),
    # OBS reaches the same moq-receiver, which states these on every media
    # track whether it subscribes or answers a PUBLISH, so the variants apply
    # to OBS as they do to FFmpeg.
    "moq-obs-inf": Protocol(
        name="MoQ OBS desc",
        profile="moq-obs",
        publisher_container="moq-obs-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-obs-inf",
        env={"MOQ_GROUP_ORDER": "desc"},
        ready_timeout_seconds=180,
    ),
    "moq-obs-125": Protocol(
        name="MoQ OBS 125ms",
        profile="moq-obs",
        publisher_container="moq-obs-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-obs-125",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "125", "MOQ_GROUP_ORDER": "desc"},
        ready_timeout_seconds=180,
    ),
    "moq-obs-500": Protocol(
        name="MoQ OBS 500ms",
        profile="moq-obs",
        publisher_container="moq-obs-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-obs-500",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "500", "MOQ_GROUP_ORDER": "desc"},
        ready_timeout_seconds=180,
    ),
    "moq-obs-2000": Protocol(
        name="MoQ OBS 2000ms",
        profile="moq-obs",
        publisher_container="moq-obs-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-obs-2000",
        env={"MOQ_OBJECT_DELIVERY_TIMEOUT_MS": "2000", "MOQ_GROUP_ORDER": "desc"},
        ready_timeout_seconds=180,
    ),
    "moq-obs-inf-asc": Protocol(
        name="MoQ OBS asc",
        profile="moq-obs",
        publisher_container="moq-obs-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-obs-inf-asc",
        env={"MOQ_GROUP_ORDER": "asc"},
        ready_timeout_seconds=180,
    ),
    "moq-obs-sg125": Protocol(
        name="MoQ OBS subgroup 125ms",
        profile="moq-obs",
        publisher_container="moq-obs-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-obs-sg125",
        env={"MOQ_SUBGROUP_DELIVERY_TIMEOUT_MS": "125", "MOQ_GROUP_ORDER": "desc"},
        ready_timeout_seconds=180,
    ),
    "moq-obs-sg2000": Protocol(
        name="MoQ OBS subgroup 2000ms",
        profile="moq-obs",
        publisher_container="moq-obs-publisher",
        subscriber_container="moq-receiver",
        csv_columns=("t1_ns", "t0_ns", "latency_ns", "frame_seq", "frame_type"),
        output_dir="moq-obs-sg2000",
        env={"MOQ_SUBGROUP_DELIVERY_TIMEOUT_MS": "2000", "MOQ_GROUP_ORDER": "desc"},
        ready_timeout_seconds=180,
    ),
}
