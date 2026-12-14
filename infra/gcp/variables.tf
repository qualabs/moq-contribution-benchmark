variable "project_id" {
  description = "GCP project that hosts the benchmark cells. No default on purpose."
  type        = string

  validation {
    condition     = var.project_id == var.expected_project_id
    error_message = "project_id does not match expected_project_id: refusing to deploy into an unexpected project."
  }
}

variable "expected_project_id" {
  description = "Project the operator means to deploy into, set separately from project_id as a guard."
  type        = string
}

variable "credentials_file" {
  description = "Path to the deployer service account key. Set this or impersonate_service_account, not both."
  type        = string
  default     = null

  validation {
    condition     = var.credentials_file == null || try(fileexists(var.credentials_file), false)
    error_message = "credentials_file must point to an existing service account key file."
  }
}

variable "impersonate_service_account" {
  description = "Deployer service account to impersonate from the operator's own ADC (gcloud auth application-default login). Set this or credentials_file, not both."
  type        = string
  default     = null

  validation {
    condition     = (var.credentials_file == null) != (var.impersonate_service_account == null)
    error_message = "Set exactly one of credentials_file and impersonate_service_account."
  }

  validation {
    condition     = var.impersonate_service_account == null || can(regex("^[a-z][-a-z0-9]{4,28}[a-z0-9]@[-a-z0-9]+\\.iam\\.gserviceaccount\\.com$", var.impersonate_service_account))
    error_message = "impersonate_service_account must be a service account email, like deployer@my-project.iam.gserviceaccount.com."
  }
}

variable "region" {
  description = "Region of the round: its subnet, its NAT if any, and every zone in zones."
  type        = string
  default     = "us-central1"
}

variable "zones" {
  description = "Zones of the region a cell may run in, in order of preference: run-round.sh moves a cell hit by a stockout to the next one. Check that each zone offers machine_type. No default on purpose."
  type        = list(string)

  validation {
    condition     = length(var.zones) > 0 && length(distinct(var.zones)) == length(var.zones)
    error_message = "zones must list at least one zone, each once."
  }

  validation {
    condition     = alltrue([for zone in var.zones : can(regex("^${var.region}-[a-z]$", zone))])
    error_message = "Every zone must belong to region, like us-west1-a for us-west1."
  }
}

variable "bucket" {
  description = "Existing GCS bucket (name only, no gs://) for sources, media builds and results. Created outside Terraform so that destroy never touches the data."
  type        = string
}

variable "round_id" {
  description = "Identifier of the round. Names its network, service account and cells, and its results prefix, gs://<bucket>/runs/<round_id>/. It is also the Terraform workspace name: one workspace per round."
  type        = string

  validation {
    condition     = can(regex("^[a-z][-a-z0-9]{0,40}[a-z0-9]$", var.round_id))
    error_message = "round_id must be lowercase letters, digits and dashes, start with a letter and be at most 42 characters."
  }
}

variable "harness_commit" {
  description = "Full commit SHA of the harness repository (this one, or a fork) that the source tarball was archived from."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{40}$", var.harness_commit))
    error_message = "harness_commit must be a full 40-character commit SHA."
  }
}

variable "media_build_id" {
  description = "Folder under gs://<bucket>/media-builds/ that holds exactly one ffmpeg tarball and its BUILDINFO.md: a benchmark cell reads it, a media-build VM writes it. Required, except with harness_layout = \"r1-v1.2.0\", which builds no media and must leave it unset."
  type        = string
  default     = null

  validation {
    condition     = var.harness_layout == "r1-v1.2.0" ? var.media_build_id == null : try(trimspace(var.media_build_id) != "", false)
    error_message = "media_build_id is required with harness_layout = \"current\", and must be left unset with \"r1-v1.2.0\", whose publishers use no media build."
  }
}

variable "tests" {
  description = "Test suite IDs every cell runs, in this order, each as one orchestrator invocation with --test <id>. The suites are the YAML files of benchmark/tests/ at harness_commit: run-round.sh check refuses an ID that has none there (no suite 4 so far)."
  type        = list(string)
  default     = ["1"]

  # The form only: which suites exist is a property of harness_commit, which
  # run-round.sh check reads (suite_path), and so does the cell (suite_file).
  validation {
    condition = length(var.tests) > 0 && length(distinct(var.tests)) == length(var.tests) && alltrue([
      for test in var.tests : can(regex("^[1-9][0-9]?$", test))
    ])
    error_message = "tests must list each test suite once, as its number without leading zeros, like \"1\" or \"12\"."
  }
}

variable "lanes" {
  description = "Protocol keys from benchmark/protocols.py passed to the orchestrator as --protocols. The compose profiles to build derive from them. run-round.sh check refuses a key that benchmark/protocols.py at harness_commit does not have, or whose profile there is not the one derived here."
  type        = list(string)
  default     = ["moq-ffmpeg"]

  # The form only, in the current layout: <family>-<publisher> and any number
  # of lowercase suffixes (srt-obs-120, moq-ffmpeg-inf-asc, a SUBGROUP lane
  # like moq-obs-sdt125-desc). Which keys exist, and the profile of each, are
  # properties of harness_commit, which run-round.sh check compares. The
  # charset keeps a key safe in the comma-separated metadata, in --protocols
  # and as a results directory.
  validation {
    condition = length(var.lanes) > 0 && length(distinct(var.lanes)) == length(var.lanes) && alltrue([
      for lane in var.lanes : var.harness_layout == "r1-v1.2.0" || (can(regex("^[a-z0-9]+(-[a-z0-9]+)+$", lane)) && length(lane) <= 48)
    ])
    error_message = "lanes must list protocol keys of benchmark/protocols.py, each once: lowercase letters and digits in two or more dash-separated parts, at most 48 characters, like moq-ffmpeg, srt-obs-120 or moq-ffmpeg-inf-asc."
  }

  # The keys of benchmark/protocols.py at v1.2.0 (6c128e7), the harness of R1.
  validation {
    condition = var.harness_layout != "r1-v1.2.0" || alltrue([for lane in var.lanes : contains([
      "rtmp", "srt-0", "srt-125", "webrtc-no-reconnect", "webrtc",
      "moq", "moq-70", "moq-125", "moq-200", "moq-500", "moq-1000",
      "moq-inf-asc", "moq-70-asc", "moq-125-asc", "moq-200-asc", "moq-500-asc", "moq-1000-asc",
      "moq-direct", "moq-direct-inf", "moq-direct-asc", "moq-direct-inf-asc",
      "moq-direct-70", "moq-direct-125", "moq-direct-200", "moq-direct-500",
      "moq-direct-70-asc", "moq-direct-125-asc", "moq-direct-200-asc", "moq-direct-500-asc",
      "moq-p2p", "moq-p2p-inf", "moq-p2p-asc", "moq-p2p-inf-asc",
      "moq-p2p-70", "moq-p2p-125", "moq-p2p-200", "moq-p2p-500",
      "moq-p2p-70-asc", "moq-p2p-125-asc", "moq-p2p-200-asc", "moq-p2p-500-asc",
    ], lane)])
    error_message = "With harness_layout = \"r1-v1.2.0\", every lane must be a protocol key of benchmark/protocols.py at v1.2.0, like rtmp, srt-0, webrtc or moq-direct-inf."
  }
}

variable "harness_layout" {
  description = "Which harness the cells run. \"current\" is the R2 harness: a media build, lanes named <family>-<publisher>[-<ms>], compose profiles derived from the lanes. \"r1-v1.2.0\" is R1's harness, tag v1.2.0: GStreamer publishers and no media build, the moq submodule in the source tarball, the compose profile of each lane from lane_profiles, and no CPU pinning."
  type        = string
  default     = "current"

  validation {
    condition     = contains(["current", "r1-v1.2.0"], var.harness_layout)
    error_message = "harness_layout must be \"current\" or \"r1-v1.2.0\"."
  }

  # v1.2.0 has no cpuset: in docker-compose.yml and no publishers/encoding.env.
  validation {
    condition = var.harness_layout != "r1-v1.2.0" || (var.publisher_cpuset == "" && var.subscriber_cpuset == ""
    && var.housekeeping_cpuset == "" && var.video_x264_threads == null)
    error_message = "harness_layout = \"r1-v1.2.0\" runs without CPU pinning: leave publisher_cpuset, subscriber_cpuset, housekeeping_cpuset and video_x264_threads unset."
  }

  validation {
    condition     = var.harness_layout != "r1-v1.2.0" || !var.allow_missing_buildinfo
    error_message = "harness_layout = \"r1-v1.2.0\" fetches no media build, so there is no BUILDINFO.md to waive: leave allow_missing_buildinfo false."
  }
}

variable "lane_profiles" {
  description = "Compose profile of each lane, as the profile field of its Protocol in benchmark/protocols.py at harness_commit (run-round.sh check compares them). Required with harness_layout = \"r1-v1.2.0\", where a lane's profile is not its key (webrtc runs webrtc-gstreamer, moq-direct-inf runs moq-direct); empty with \"current\", which derives the profiles from the lane keys."
  type        = map(string)
  default     = {}

  validation {
    condition = (var.harness_layout == "r1-v1.2.0"
      ? alltrue([for lane in var.lanes : can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", var.lane_profiles[lane]))]) && length(var.lane_profiles) == length(var.lanes)
    : length(var.lane_profiles) == 0)
    error_message = "With harness_layout = \"r1-v1.2.0\", lane_profiles must give the compose profile of every lane and of no other key; with \"current\" it must be empty."
  }
}

variable "measure_interface_rate" {
  description = "Record, every second while the benchmark runs, the byte and packet counters of the network interceptor's interfaces, into interceptor-net.csv in each lane's results directory: the send rate of every publisher, read off the wire."
  type        = bool
  default     = false
}

variable "measure_queue_backlog" {
  description = "Record, every 250 ms while the benchmark runs, `tc -s -j qdisc show` of the network interceptor's server-side interface, into interceptor-qdisc.jsonl in each lane's results directory: the backlog and the drops of the queue behind a rate cap (suite 8). One nsenter and tc per sample."
  type        = bool
  default     = false
}

variable "capture_pcap" {
  description = "Capture, with tcpdump, the traffic of the interceptor's publisher-side interface into interceptor-publisher-net.pcap in each lane's results directory, pcap_snaplen bytes per packet. About 60 MB per replica of suite 1 with 10 lanes at the default snaplen, about 0.4 GB with whole packets: meant for a smoke round."
  type        = bool
  default     = false
}

variable "pcap_snaplen" {
  description = "Bytes kept of each captured packet: 128 keeps the IP, UDP or TCP, and QUIC or SRT headers; 0 keeps the whole packet (some 40 MB per lane of a 4 Mbit/s publisher in suite 1)."
  type        = number
  default     = 128

  validation {
    condition     = var.pcap_snaplen == 0 || (var.pcap_snaplen >= 64 && var.pcap_snaplen <= 262144 && floor(var.pcap_snaplen) == var.pcap_snaplen)
    error_message = "pcap_snaplen must be 0 (whole packets) or a whole number of bytes from 64 to 262144."
  }
}

variable "replicas" {
  description = "Cells of the round: every replica runs every test on every lane, on its own VM."
  type        = number
  default     = 1

  validation {
    condition     = var.replicas >= 1 && var.replicas <= 99 && floor(var.replicas) == var.replicas
    error_message = "replicas must be a whole number from 1 to 99."
  }
}

variable "max_parallel" {
  description = "Most cells running at the same time. run-round.sh lowers it further to what the CPU quotas leave room for."
  type        = number
  default     = 2

  validation {
    condition     = var.max_parallel >= 1 && floor(var.max_parallel) == var.max_parallel
    error_message = "max_parallel must be a whole number of at least 1."
  }
}

variable "max_attempts" {
  description = "Attempts per replica. run-round.sh retries a replica only after an infrastructure failure (VM not created, VM gone without status.json, failure at stage install or qdiscs)."
  type        = number
  default     = 2

  validation {
    condition     = var.max_attempts >= 1 && var.max_attempts <= 9 && floor(var.max_attempts) == var.max_attempts
    error_message = "max_attempts must be a whole number from 1 to 9."
  }
}

variable "max_round_hours" {
  description = "Ceiling on a cell's hard cap: run-round.sh refuses a round whose estimated max_run_seconds exceeds it, and max_run_seconds is validated against it."
  type        = number
  default     = 4

  validation {
    condition     = var.max_round_hours >= 0.25 && var.max_round_hours <= 24
    error_message = "max_round_hours must be from 0.25 to 24."
  }
}

variable "cells" {
  description = "Cells that exist now, keyed by replica (r01, r02, ...): the zone each runs in and its attempt number. run-round.sh writes this map for every batch, zone change and retry; a replica left out of it is destroyed."
  type = map(object({
    zone    = string
    attempt = number
  }))
  default = {}

  validation {
    condition     = length(var.cells) <= var.max_parallel
    error_message = "cells must not hold more cells than max_parallel."
  }

  validation {
    condition = alltrue([
      for key in keys(var.cells) : can(regex("^r[0-9]{2}$", key)) && try(tonumber(substr(key, 1, 2)) >= 1 && tonumber(substr(key, 1, 2)) <= var.replicas, false)
    ])
    error_message = "Every key of cells must be a replica of the round: r01 up to r<replicas>, two digits."
  }

  validation {
    condition     = alltrue([for cell in values(var.cells) : contains(var.zones, cell.zone)])
    error_message = "Every cell must run in one of zones."
  }

  validation {
    condition = alltrue([
      for cell in values(var.cells) : cell.attempt >= 1 && cell.attempt <= var.max_attempts && floor(cell.attempt) == cell.attempt
    ])
    error_message = "Every cell's attempt must be a whole number from 1 to max_attempts."
  }
}

variable "machine_type" {
  description = "Machine type of the cell. t2d-standard-8 has 8 physical cores with SMT off; c2d-standard-16 with threads_per_core = 1 is the C2D equivalent."
  type        = string
  default     = "t2d-standard-8"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]*-[a-z]+-[0-9]+$", var.machine_type))
    error_message = "machine_type must be a predefined machine type such as t2d-standard-8 or c2d-standard-16."
  }
}

variable "threads_per_core" {
  description = "Threads per physical core (1 turns SMT off, 2 keeps it). null leaves the machine type's default. Billing and the vCPU count of the machine type do not change."
  type        = number
  default     = null

  validation {
    condition     = var.threads_per_core == null ? true : contains([1, 2], var.threads_per_core)
    error_message = "threads_per_core must be 1, 2 or null."
  }

  # Compute Engine rejects the setting on these series (docs: Set the number of
  # threads per core, Limitations). T2D is already one thread per core.
  validation {
    condition     = var.threads_per_core == null || !can(regex("^(t2d|t2a|c4a|n4a|h3|h4d)-", var.machine_type))
    error_message = "threads_per_core cannot be set on T2D, T2A, C4A, N4A, H3 or H4D machine types; leave it null."
  }
}

variable "boot_image" {
  description = "Boot image or image family of the cell."
  type        = string
  default     = "ubuntu-os-cloud/ubuntu-2604-lts-amd64"
}

variable "boot_disk_gb" {
  description = "Size of the balanced persistent boot disk, in GB."
  type        = number
  default     = 50
}

variable "max_run_seconds" {
  description = "Hard cap on each cell's run time, computed by run-round.sh from the tests and lanes. When it expires, GCE deletes the VM whatever the startup script is doing."
  type        = number
  default     = 7200

  validation {
    condition     = var.max_run_seconds >= 600 && var.max_run_seconds <= var.max_round_hours * 3600
    error_message = "max_run_seconds must be at least 600 and at most max_round_hours hours."
  }
}

variable "assign_external_ip" {
  description = "Give the cell an ephemeral external IP for outbound traffic. When false, a Cloud NAT gateway provides the egress instead. No ingress rule is created either way."
  type        = bool
  default     = true
}

variable "allow_iap_ssh" {
  description = "Allow SSH to the cell only from Google's IAP TCP forwarding range, for debugging."
  type        = bool
  default     = true
}

variable "allow_missing_buildinfo" {
  description = "Run with libmoq not verified: without BUILDINFO.md in the media build, or with one whose libmoq Commit is a branch or tag instead of a commit sha. The receiver then builds its Dockerfile's default LIBMOQ_COMMIT and the provenance says why. Smoke tests only; needs buildinfo_waiver."
  type        = bool
  default     = false
}

variable "buildinfo_waiver" {
  description = "Who allowed running without BUILDINFO.md, when and for what. Recorded verbatim in the provenance."
  type        = string
  default     = ""

  validation {
    condition     = !var.allow_missing_buildinfo || trimspace(var.buildinfo_waiver) != ""
    error_message = "allow_missing_buildinfo = true needs a buildinfo_waiver saying who allowed it, when and for what."
  }
}

variable "keep_vm_on_failure" {
  description = "Leave the VM running after a failed run instead of deleting it. max_run_seconds still applies."
  type        = bool
  default     = false
}

variable "docker_version" {
  description = "Version of the docker-ce and docker-ce-cli packages installed on the cell."
  type        = string
  default     = "5:29.9.2-1~ubuntu.26.04~resolute"
}

variable "compose_version" {
  description = "Version of the docker-compose-plugin package installed on the cell."
  type        = string
  default     = "5.6.1-1~ubuntu.26.04~resolute"
}

variable "cpu_sample_seconds" {
  description = "Interval of the CPU sampler that records /proc/stat and each container's cgroup usage from the build to the upload. 0 turns it off."
  type        = number
  default     = 1

  validation {
    condition     = var.cpu_sample_seconds >= 0 && var.cpu_sample_seconds <= 60
    error_message = "cpu_sample_seconds must be between 0 (off) and 60."
  }
}

variable "cell_mode" {
  description = "What the VMs do: \"benchmark\" runs the round's tests; \"media-build\" runs qualabs/moq-media-builds on one VM and uploads its output to gs://<bucket>/media-builds/<media_build_id>/. run-round.sh runs benchmark rounds only."
  type        = string
  default     = "benchmark"

  validation {
    condition     = contains(["benchmark", "media-build"], var.cell_mode)
    error_message = "cell_mode must be \"benchmark\" or \"media-build\"."
  }

  # A media build writes one fixed prefix, which objectCreator cannot overwrite.
  validation {
    condition     = var.cell_mode != "media-build" || length(var.cells) <= 1
    error_message = "A media build runs on a single VM: cells must hold at most one cell."
  }
}

variable "media_build_commits" {
  description = "Full commit SHAs a media-build VM builds: builder (qualabs/moq-media-builds), x264 (qualabs/moq-x264), ffmpeg (openmoq/FFmpeg) and libmoq (qualabs/moq5), all cloned from their public GitHub repositories. Required when cell_mode = \"media-build\"."
  type = object({
    builder = string
    x264    = string
    ffmpeg  = string
    libmoq  = string
  })
  default = null

  validation {
    condition = var.cell_mode != "media-build" || try(alltrue([
      for sha in values(var.media_build_commits) : can(regex("^[0-9a-f]{40}$", sha))
    ]), false)
    error_message = "With cell_mode = \"media-build\", media_build_commits must set builder, x264, ffmpeg and libmoq to full 40-character commit SHAs."
  }
}

variable "media_build_components" {
  description = "What a media-build VM passes to moq-media-builds: \"ffmpeg\", \"obs\" or both. x264 and libmoq are always built."
  type        = list(string)
  default     = ["ffmpeg"]

  validation {
    condition     = length(var.media_build_components) > 0 && alltrue([for c in var.media_build_components : contains(["ffmpeg", "obs"], c)])
    error_message = "media_build_components must list \"ffmpeg\", \"obs\" or both."
  }
}

variable "media_build_congestion_control" {
  description = "Congestion control a media-build VM bakes into libmoq's service tier (moq-media-builds' MOQ_CONGESTION_CONTROL, moq5's MOQ_SERVICE_CONGESTION_CONTROL): bbr, bbr1, newreno, cubic, dcubic, prague, fastcc or c4. Null keeps moq5's default (bbr). The VM checks that BUILDINFO.md declares it."
  type        = string
  default     = null

  validation {
    condition     = var.media_build_congestion_control == null || contains(["bbr", "bbr1", "newreno", "cubic", "dcubic", "prague", "fastcc", "c4"], coalesce(var.media_build_congestion_control, "bbr"))
    error_message = "media_build_congestion_control must be one of bbr, bbr1, newreno, cubic, dcubic, prague, fastcc or c4."
  }
}

# CPU pinning (the harness's PUBLISHER_CPUSET, SUBSCRIBER_CPUSET and
# HOUSEKEEPING_CPUSET, and VIDEO_X264_THREADS of publishers/encoding.env).
# Either all four are set or none: a partial allocation leaves a role on every
# core, and a pinned publisher with x264 picking its own thread count makes
# the encoder follow the box. The ids must exist on the guest; run-round.sh
# check compares them with the machine type and the cell again with the host.

variable "publisher_cpuset" {
  description = "CPU ids of the eight publisher services, in docker's --cpuset-cpus syntax (\"1-5\", \"0,2-3\"). Empty, the default, leaves the publishers unpinned."
  type        = string
  default     = ""

  validation {
    condition     = var.publisher_cpuset == "" || can(regex("^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$", var.publisher_cpuset))
    error_message = "publisher_cpuset must be CPU ids and ranges separated by commas, like \"1-5\" or \"0,2-3\", or empty."
  }

  validation {
    condition = try(alltrue([
      for part in split(",", var.publisher_cpuset) : length(split("-", part)) == 1 || tonumber(split("-", part)[0]) <= tonumber(split("-", part)[1])
    ]), true)
    error_message = "publisher_cpuset has a range that runs backwards, like \"5-1\"."
  }
}

variable "subscriber_cpuset" {
  description = "CPU ids of the four subscribers, in docker's --cpuset-cpus syntax. Empty, the default, leaves them unpinned."
  type        = string
  default     = ""

  validation {
    condition     = var.subscriber_cpuset == "" || can(regex("^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$", var.subscriber_cpuset))
    error_message = "subscriber_cpuset must be CPU ids and ranges separated by commas, like \"6\" or \"6-7\", or empty."
  }

  validation {
    condition = try(alltrue([
      for part in split(",", var.subscriber_cpuset) : length(split("-", part)) == 1 || tonumber(split("-", part)[0]) <= tonumber(split("-", part)[1])
    ]), true)
    error_message = "subscriber_cpuset has a range that runs backwards, like \"7-6\"."
  }
}

variable "housekeeping_cpuset" {
  description = "CPU ids of the network interceptor and the benchmark orchestrator, in docker's --cpuset-cpus syntax. Empty, the default, leaves them unpinned."
  type        = string
  default     = ""

  validation {
    condition     = var.housekeeping_cpuset == "" || can(regex("^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$", var.housekeeping_cpuset))
    error_message = "housekeeping_cpuset must be CPU ids and ranges separated by commas, like \"7\", or empty."
  }

  validation {
    condition = try(alltrue([
      for part in split(",", var.housekeeping_cpuset) : length(split("-", part)) == 1 || tonumber(split("-", part)[0]) <= tonumber(split("-", part)[1])
    ]), true)
    error_message = "housekeeping_cpuset has a range that runs backwards, like \"7-6\"."
  }
}

variable "video_x264_threads" {
  description = "x264 thread count of both publishers, written into publishers/encoding.env as VIDEO_X264_THREADS. Set it with the cpusets, normally to the number of publisher CPUs; null, the default, lets x264 count the CPUs it may run on."
  type        = number
  default     = null

  validation {
    condition     = var.video_x264_threads == null || try(var.video_x264_threads >= 1 && floor(var.video_x264_threads) == var.video_x264_threads, false)
    error_message = "video_x264_threads must be a whole number of at least 1, or null."
  }

  validation {
    condition = length(distinct([
      var.publisher_cpuset != "", var.subscriber_cpuset != "", var.housekeeping_cpuset != "", var.video_x264_threads != null
    ])) == 1
    error_message = "CPU pinning is all or none: set publisher_cpuset, subscriber_cpuset, housekeeping_cpuset and video_x264_threads together, or leave all four unset."
  }
}

variable "kernel_congestion_control" {
  description = "TCP congestion control of the cell's kernel (net.ipv4.tcp_congestion_control), set before the first container starts so that every container's network namespace takes it: \"cubic\" or \"bbr\". Only TCP lanes use it, that is, the RTMP publishers; MoQ, SRT and WebRTC run over UDP. null, the default, leaves the image's default (cubic on ubuntu-2604) and only records it."
  type        = string
  default     = null

  validation {
    condition     = var.kernel_congestion_control == null ? true : contains(["cubic", "bbr"], var.kernel_congestion_control)
    error_message = "kernel_congestion_control must be \"cubic\", \"bbr\" or null (leave the kernel's default)."
  }
}

variable "network_offloads" {
  description = "Segmentation and receive offloads of each lane's interfaces. \"off\" passes NETWORK_OFFLOADS=off to the orchestrator, which turns TSO, GSO, GRO, LRO, tx-udp-segmentation, rx-gro-list and rx-udp-gro-forwarding off on every eth* of the interceptor, the publisher and the subscriber and on their host-side veth peers before each lane's first phase, and writes ethtool -k before, after and at the end to the lane's offloads.json; the cell requires that record for every lane and copies its watched features to the provenance's run.network_offloads. Needs a harness with benchmark/offloads.py. null, the default, leaves docker's defaults and passes nothing."
  type        = string
  default     = null

  validation {
    condition     = var.network_offloads == null ? true : var.network_offloads == "off"
    error_message = "network_offloads must be \"off\" or null (leave docker's defaults)."
  }
}

variable "media_dump" {
  description = "Save the received media of every test case: true passes MEDIA_DUMP=all to the orchestrator, so each lane's subscriber writes video.h264 and audio.ogg (the FFmpeg publishers send no audio) in every suite, not only in those whose YAML says dump: true, and the cell uploads them with the rest of the lane's results. About 4 Mbit/s of video per lane-second: around 2 GB for a replica of suites 2 and 3 with 8 lanes. Needs a harness whose docker-compose.yml passes MEDIA_DUMP to the benchmark service; run-round.sh check and the cell refuse one that does not. false, the default, keeps each suite's own choice."
  type        = bool
  default     = false
}

variable "moq_binlog" {
  description = "Capture picoquic's binary log in the MoQ receiver: true passes MOQ_BINLOG_DIR=/output/binlog to the orchestrator, so moq-receiver writes one <initial-cid>.<n>.server.log per connection, every packet included, into each MoQ lane's results directory, and the cell uploads it with the rest (picolog_t in the receiver image converts it to qlog). It is the receiver's side of the connection. About 25 MB per MoQ lane and test case. Needs a harness whose docker-compose.yml passes MOQ_BINLOG_DIR to the benchmark service (feat/qlog-capture, e77ed03); run-round.sh check and the cell refuse one that does not. false, the default, writes no log."
  type        = bool
  default     = false
}

variable "moq_quic_stats" {
  description = "Print libmoq's QUIC summary in every MoQ service: true passes MOQ_PQ_THREADED_STATS=1 to the orchestrator, which hands it to moq-receiver and to both MoQ publishers, so each prints one MOQ_PQ_STATS line at stop (send-queue high water and would-block count, last cwin, RTT and pacing rate) into the lane's run.log. It is the publisher's side of the connection, which moq_binlog does not capture. Needs a harness whose docker-compose.yml passes MOQ_PQ_THREADED_STATS to the benchmark service (feat/qlog-capture, 127cffc); run-round.sh check and the cell refuse one that does not. false, the default, prints nothing."
  type        = bool
  default     = false
}

variable "ffmpeg_readrate_catchup" {
  description = "FFmpeg's -readrate_catchup for every FFmpeg publisher: the read rate, as a multiple of real time, at which ffmpeg catches up after a stall before going back to -re's 1x. A number passes FFMPEG_READRATE_CATCHUP=<n> to the orchestrator, which hands it to the FFmpeg publishers. Needs a harness whose docker-compose.yml passes FFMPEG_READRATE_CATCHUP to the benchmark service; run-round.sh check and the cell refuse one that does not. null, the default, passes nothing, and ffmpeg keeps its default of 1.05."
  type        = number
  default     = null

  validation {
    condition     = var.ffmpeg_readrate_catchup == null ? true : (var.ffmpeg_readrate_catchup >= 1 && var.ffmpeg_readrate_catchup <= 1000)
    error_message = "ffmpeg_readrate_catchup must be from 1 (ffmpeg's floor, the read rate) to 1000, or null (ffmpeg's default)."
  }
}

variable "seed_base" {
  description = "Base of the netem seed of each replica and suite. Replica rNN runs suite T with --seed equal to the first 8 hex digits of sha256(\"mhv27-seed:<seed_base>:rNN:T\"), as a number, modulo 2^31: the same for every attempt and in every round that sets the same seed_base (so rK of the CUBIC round and rK of the BBR round see the same loss and outages), and different between replicas and suites. null, the default, passes no --seed: each orchestrator run takes the suite's seed: or draws its own. Needs the current layout and a harness whose benchmark/runner.py takes --seed (main since #80); run-round.sh check and the cell refuse one that does not."
  type        = number
  default     = null

  validation {
    condition     = var.seed_base == null ? true : (var.seed_base >= 0 && var.seed_base < 2147483648 && floor(var.seed_base) == var.seed_base)
    error_message = "seed_base must be a whole number from 0 to 2147483647, or null (no --seed)."
  }

  validation {
    condition     = var.seed_base == null || var.harness_layout == "current"
    error_message = "seed_base needs harness_layout = \"current\": R1's harness has no --seed."
  }
}
