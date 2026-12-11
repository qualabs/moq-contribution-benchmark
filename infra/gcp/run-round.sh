#!/bin/bash
# Runs a round of benchmark cells on GCP: every replica runs every test of the
# round on every lane, each replica on its own VM, at most max_parallel at once.
#
#   run-round.sh check         rounds/<round_id>.tfvars          validate, preflight, estimate, quota
#   run-round.sh run           rounds/<round_id>.tfvars [--yes]  plan; with --yes, run the round
#   run-round.sh summary       rounds/<round_id>.tfvars          results and cost table
#   run-round.sh destroy       rounds/<round_id>.tfvars          destroy and inventory check
#   run-round.sh upload-source rounds/<round_id>.tfvars [--yes]  archive harness_commit; with --yes, upload it
#
# The round file holds the round's variables (see rounds/example.tfvars.example);
# terraform.tfvars holds what every round shares (project, deployer, bucket).
# One Terraform workspace per round, named after round_id. The orchestrator
# owns two inputs: var.cells, written to round-state/<round_id>/cells.tfvars.json
# for every batch, zone change and retry, and var.max_run_seconds, estimated
# from the test YAMLs at harness_commit. round-state/<round_id>/ also keeps the
# ledger of every replica and attempt, the VMs that deleted themselves, the
# Terraform logs and the summary.
# check and run first make sure that the bucket has what every cell fetches
# (the preflight), so a missing object stops the round before anything is paid.
#
# Needs bash, jq, git, python3, terraform and gcloud. Every gcloud call carries
# --project and, when the deployer is impersonated, --impersonate-service-account.
# Environment: POLL_SECONDS (60), HARNESS_REPO (this checkout),
# INVENTORY_CONTROL_NETWORK (default), ROUND_STATE_ROOT (./round-state),
# RATE_REFERENCES (a rates.json of rate-check: the summary checks each run's
# send rate against it; unset, the check is skipped).

set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly HARNESS_REPO="${HARNESS_REPO:-$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)}"
readonly STATE_ROOT="${ROUND_STATE_ROOT:-${SCRIPT_DIR}/round-state}"
readonly POLL_SECONDS="${POLL_SECONDS:-60}"
readonly INVENTORY_CONTROL_NETWORK="${INVENTORY_CONTROL_NETWORK:-default}"

# The estimate of a cell's run time, from the planning assumptions: image
# build (measured at about 4 minutes with OBS), each lane's start and stop per
# test case, and the phase durations of the test YAMLs; then a safety factor.
readonly BUILD_SECONDS=600
# R1's harness compiles the moq workspace in release twice (the moq-gst
# publisher and client images), with no shared cache: not measured yet; the
# harness review of 2026-09-29 put it at 20 to 40 minutes cold.
readonly R1_BUILD_SECONDS=1500
readonly FFMPEG_LANE_OVERHEAD_SECONDS=30
readonly OBS_LANE_OVERHEAD_SECONDS=50
readonly SAFETY_FACTOR_PERCENT=150

# On-demand USD per hour, with the 50 GB balanced disk and the external IP;
# the same in us-west1 and us-central1 (2026-10-22).
declare -A HOURLY_PRICE_USD=(
  [t2d-standard-8]=0.349768
  [c2d-standard-8]=0.374992
  [c2d-standard-16]=0.738184
)

# Compute Engine's answers when a zone cannot host the VM right now: a
# stockout, or a quota that binds per zone. Moving the cell to another zone can help.
readonly ZONE_UNAVAILABLE_PATTERN='ZONE_RESOURCE_POOL_EXHAUSTED|does not have enough resources|ZONAL_QUOTA_EXCEEDED|[Qq]uota .* exceeded in zone'
# Stages a cell fails at because of the VM, not the harness: retried.
readonly INFRA_STAGES_PATTERN='^(install|qdiscs)$'
# Terraform's delete of a cell VM that had already deleted itself, as Compute
# Engine answered it in a pilot round (2026-10-23); zone and VM name captured.
readonly GONE_ON_DELETE_PATTERN="^Error deleting instance: googleapi: Error 404: The resource 'projects/[^/']+/zones/([^/']+)/instances/([^/']+)' was not found"
# The state addresses of a cell's instance and IAM member.
readonly CELL_ADDRESS_PATTERN='^(google_compute_instance\.cell|google_compute_instance_iam_member\.cell_self_delete)\["r[0-9]{2}"\]$'

readonly R1_LAYOUT="r1-v1.2.0"

# What the summary downloads of a round: its *.json, *.jsonl, *.csv, *.log and
# *.md (report.json, provenance.json, status.json, interceptor-net.csv,
# interceptor-qdisc.jsonl, run.log, summary/report.md...). Everything else, the video.h264 and audio.ogg of each
# replica above all, stays in the bucket. rsync's --exclude is a Python regex
# matched from the start of each object's path relative to the source, so it
# excludes every path that does not end in one of those extensions.
readonly RESULTS_EXCLUDE_REGEX='^(?!.*\.(json|jsonl|csv|log|md)$).*'

# Prints {"<key>": {"profile": ..., "output_dir": ...}} for the PROTOCOLS dict
# of a benchmark/protocols.py read from stdin, whatever its spacing: v1.2.0
# writes `"srt-0":  Protocol(` and indents "moq-direct-asc" by six spaces. A
# field that is not a plain string (or an f-string without placeholders) is null.
readonly PROTOCOLS_PARSER='
import ast, json, sys

def text(node):
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return node.value
    if isinstance(node, ast.JoinedStr) and all(isinstance(part, ast.Constant) for part in node.values):
        return "".join(part.value for part in node.values)
    return None

def protocols(tree):
    for statement in tree.body:
        targets = statement.targets if isinstance(statement, ast.Assign) else [getattr(statement, "target", None)]
        if any(isinstance(t, ast.Name) and t.id == "PROTOCOLS" for t in targets) and isinstance(statement.value, ast.Dict):
            return statement.value
    sys.exit("benchmark/protocols.py defines no PROTOCOLS dict")

table = {}
entries = protocols(ast.parse(sys.stdin.read()))
for key, value in zip(entries.keys, entries.values):
    fields = {k.arg: text(k.value) for k in value.keywords} if isinstance(value, ast.Call) else {}
    table[text(key)] = {"profile": fields.get("profile"), "output_dir": fields.get("output_dir")}
print(json.dumps(table))
'

ROUND_FILE=""
ROUND_JSON=""
ROUND_ID=""
STATE_DIR=""
LEDGER=""
CELLS_FILE=""
SELF_DELETED_VMS=""
PLAN_FILE=""
MAX_RUN_SECONDS=""
UPLOAD_DIR=""
APPLY_LOG=""
APPLY_STATUS=0

log() {
  printf '%s [round] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

usage() {
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

main() {
  [[ $# -ge 2 ]] || usage
  local command="$1" yes=false
  ROUND_FILE="$(realpath "$2")"
  [[ "${3:-}" == "--yes" ]] && yes=true
  [[ -f "${ROUND_FILE}" ]] || die "no round file ${ROUND_FILE}"
  cd "${SCRIPT_DIR}"
  load_round

  case "${command}" in
    check) check_round ;;
    run) check_round && run_round "${yes}" ;;
    summary) write_summary ;;
    destroy) destroy_round ;;
    upload-source) upload_source "${yes}" ;;
    *) usage ;;
  esac
}

# --- the round file -----------------------------------------------------------

# Terraform reads the round file with terraform.tfvars, as plan and apply will,
# and runs every variable validation: a value it rejects stops here.
load_round() {
  local expression errors
  expression='jsonencode({
    round_id = var.round_id, harness_commit = var.harness_commit, tests = var.tests, lanes = var.lanes,
    machine_type = var.machine_type, replicas = var.replicas, region = var.region, zones = var.zones,
    max_parallel = var.max_parallel, max_attempts = var.max_attempts, max_round_hours = var.max_round_hours,
    project_id = var.project_id, impersonate_service_account = var.impersonate_service_account,
    bucket = var.bucket, assign_external_ip = var.assign_external_ip, cell_mode = var.cell_mode,
    media_build_id = var.media_build_id, allow_missing_buildinfo = var.allow_missing_buildinfo,
    buildinfo_waiver = var.buildinfo_waiver, compose_profiles = local.compose_profiles,
    source_uri = local.source_uri, media_build_uri = local.media_build_uri,
    threads_per_core = var.threads_per_core, publisher_cpuset = var.publisher_cpuset,
    subscriber_cpuset = var.subscriber_cpuset, housekeeping_cpuset = var.housekeeping_cpuset,
    video_x264_threads = var.video_x264_threads, pinned_cpu_ids = local.pinned_cpu_ids,
    harness_layout = var.harness_layout, lane_profiles = var.lane_profiles, lane_profiles_derived = local.lane_profiles,
    measure_interface_rate = var.measure_interface_rate, capture_pcap = var.capture_pcap, pcap_snaplen = var.pcap_snaplen,
    measure_queue_backlog = var.measure_queue_backlog,
    kernel_congestion_control = var.kernel_congestion_control, seed_base = var.seed_base, suite_seeds = local.suite_seeds,
    network_offloads = var.network_offloads, media_dump = var.media_dump, moq_binlog = var.moq_binlog,
    moq_quic_stats = var.moq_quic_stats, ffmpeg_readrate_catchup = var.ffmpeg_readrate_catchup
  })'
  errors="$(mktemp)"
  # console reads one expression per line. max_run_seconds is not known yet:
  # the smallest value its validation accepts keeps it out of the way.
  ROUND_JSON="$(env -u TF_WORKSPACE terraform console -var-file="${ROUND_FILE}" -var max_run_seconds=600 \
    <<< "$(tr '\n' ' ' <<< "${expression}")" 2> "${errors}" | tail -n 1)" || true
  if grep -q 'Error:' "${errors}"; then
    sed 's/\x1b\[[0-9;]*m//g' "${errors}" >&2
    rm -f "${errors}"
    die "terraform rejects ${ROUND_FILE}"
  fi
  rm -f "${errors}"
  ROUND_JSON="$(jq -r . <<< "${ROUND_JSON}")"
  jq -e . <<< "${ROUND_JSON}" >/dev/null || die "could not read ${ROUND_FILE} through terraform console"

  ROUND_ID="$(round .round_id)"
  [[ "$(basename "${ROUND_FILE}" .tfvars)" == "${ROUND_ID}" ]] \
    || die "the round file must be named after its round_id: rounds/${ROUND_ID}.tfvars"
  [[ "$(round .cell_mode)" == "benchmark" ]] || die "run-round.sh runs benchmark rounds only (cell_mode = benchmark)"
  STATE_DIR="${STATE_ROOT}/${ROUND_ID}"
  LEDGER="${STATE_DIR}/ledger.json"
  CELLS_FILE="${STATE_DIR}/cells.tfvars.json"
  SELF_DELETED_VMS="${STATE_DIR}/self-deleted-vms"
  PLAN_FILE="${STATE_DIR}/round.tfplan"
  mkdir -p "${STATE_DIR}"
  touch "${SELF_DELETED_VMS}"
}

round() {
  jq -r "$1" <<< "${ROUND_JSON}"
}

r1_layout() {
  [[ "$(round .harness_layout)" == "${R1_LAYOUT}" ]]
}

# --- check: the harness commit, the bucket, the estimate and the quota ---------

# An index.lock that git left behind (a git status killed halfway, for one)
# does not stop the round, whose git commands only read, but it does stop the
# next merge or checkout of HARNESS_REPO. The check names it and leaves it:
# only whoever knows no git is using it may delete it.
readonly STALE_INDEX_LOCK_MINUTES=10

warn_stale_index_lock() {
  local lock
  lock="$(git -C "${HARNESS_REPO}" rev-parse --path-format=absolute --git-path index.lock)"
  [[ -n "$(find "${lock}" -maxdepth 0 -mmin "+${STALE_INDEX_LOCK_MINUTES}" 2>/dev/null)" ]] || return 0
  log "WARNING: ${lock} is $(( ($(date +%s) - $(stat -c %Y "${lock}")) / 60 )) min old: if no git process is using it, delete it, or the next merge or checkout of ${HARNESS_REPO} fails"
}

check_round() {
  log "round ${ROUND_ID}: tests $(round '.tests | join(",")'), lanes $(round '.lanes | join(",")'), $(round .replicas) replicas of $(round .machine_type) in $(round '.zones | join(",")'), harness layout $(round .harness_layout)"
  log "interceptor monitor: counters $(round .measure_interface_rate), pcap $(round .capture_pcap) (snaplen $(round .pcap_snaplen)), queue backlog $(round .measure_queue_backlog)"
  log_kernel_cc
  check_cpu_pinning
  check_harness_commit
  warn_stale_index_lock
  check_seeds
  check_network_offloads
  check_media_dump
  check_moq_binlog
  check_moq_quic_stats
  check_ffmpeg_readrate_catchup
  check_receiver_libmoq_arg
  preflight_bucket
  estimate_max_run_seconds
  local quota_room
  quota_room="$(cells_that_fit_quota)"
  [[ "${quota_room}" -ge 1 ]] || die "the free quota leaves room for no $(round .machine_type) cell"
  require_network_quota
  EFFECTIVE_PARALLEL="$(jq -n "[${quota_room}, $(round .max_parallel), $(round .replicas)] | min")"
  log "max_parallel $(round .max_parallel), quota room for ${quota_room} cell(s): running ${EFFECTIVE_PARALLEL} at a time"
  local waves=$(( ($(round .replicas) + EFFECTIVE_PARALLEL - 1) / EFFECTIVE_PARALLEL ))
  log "about ${waves} wave(s) of at most $((MAX_RUN_SECONDS / 60)) min each; cost cap $(cost_usd "$(round .machine_type)" "$(( MAX_RUN_SECONDS * $(round .replicas) ))") USD"
}

# The kernel's TCP congestion control only reaches the TCP lanes, RTMP's.
log_kernel_cc() {
  local cc tcp_lanes
  cc="$(round '.kernel_congestion_control // empty')"
  if [[ -z "${cc}" ]]; then
    log "kernel TCP congestion control: left as the image has it (recorded in the provenance)"
    return
  fi
  tcp_lanes="$(round '[.lanes[] | select(startswith("rtmp-"))] | join(",")')"
  log "kernel TCP congestion control: ${cc}, set by each cell before its first container; TCP lanes it applies to: ${tcp_lanes:-none}"
}

# The cpusets name CPUs a cell of the machine type has. Terraform has checked
# their syntax and that pinning is all or none; the cell checks the host again.
check_cpu_pinning() {
  if [[ "$(round '.pinned_cpu_ids | length')" -eq 0 ]]; then
    log "CPU pinning: off"
    return
  fi
  local guest_cpus highest left_out
  guest_cpus="$(guest_cpu_count)"
  highest="$(round '.pinned_cpu_ids | max')"
  [[ "${highest}" -lt "${guest_cpus}" ]] \
    || die "CPU pinning names CPU ${highest}, but a $(round .machine_type) cell with threads_per_core $(round '.threads_per_core // "default"') has ${guest_cpus} CPUs (0-$((guest_cpus - 1)))"
  left_out="$(jq -r --argjson cpus "${guest_cpus}" '[range(0; $cpus)] - .pinned_cpu_ids | map(tostring) | join(",")' <<< "${ROUND_JSON}")"
  log "CPU pinning: publisher $(round .publisher_cpuset), subscriber $(round .subscriber_cpuset), housekeeping $(round .housekeeping_cpuset), x264 threads $(round .video_x264_threads); CPUs left to the kernel and dockerd: ${left_out:-none}"
  [[ -n "${left_out}" ]] || log "WARNING: every CPU is in a cpuset: nothing is left for dockerd and the softirq that dequeues netem"
}

# CPUs the guest sees: the machine type's vCPUs, halved by threads_per_core = 1
# (Compute Engine accepts the setting only on series with two threads per core).
guest_cpu_count() {
  local vcpus
  vcpus="$(machine_vcpus)"
  if [[ "$(round '.threads_per_core // 0')" -eq 1 ]]; then echo $((vcpus / 2)); else echo "${vcpus}"; fi
}

# Every test and lane of the round exists at harness_commit, and every lane's
# compose profile (lane_profiles with the R1 layout, derived from the key with
# the current one) is the one protocols.py gives it. variables.tf checks only
# the form of the keys, so this is what refuses a lane the harness lacks.
check_harness_commit() {
  local commit
  commit="$(round .harness_commit)"
  git -C "${HARNESS_REPO}" cat-file -e "${commit}^{commit}" 2>/dev/null \
    || die "harness_commit ${commit} is not in ${HARNESS_REPO}"
  local test_id lane protocols
  for test_id in $(round '.tests[]'); do
    suite_path "${test_id}" >/dev/null || die "benchmark/tests/ at ${commit} has no suite ${test_id}"
  done
  protocols="$(harness_protocols "${commit}")" || die "could not read the PROTOCOLS of benchmark/protocols.py at ${commit}"
  for lane in $(round '.lanes[]'); do
    jq -e --arg lane "${lane}" 'has($lane)' <<< "${protocols}" >/dev/null \
      || die "benchmark/protocols.py at ${commit} has no lane ${lane}"
  done
  local wanted actual index=0 source="lane_profiles says"
  r1_layout || source="the module derives"
  for lane in $(round '.lanes[]'); do
    wanted="$(round ".lane_profiles_derived[${index}]")"
    actual="$(jq -r --arg lane "${lane}" '.[$lane].profile // "unknown"' <<< "${protocols}")"
    [[ "${wanted}" == "${actual}" ]] \
      || die "lane ${lane} runs compose profile ${actual} at ${commit}, but ${source} ${wanted}"
    index=$((index + 1))
  done
  log "lanes and their compose profiles match benchmark/protocols.py at ${commit}: $(round '[.lanes, .lane_profiles_derived] | transpose | map("\(.[0])=\(.[1])") | join(",")')"
}

# With moq_binlog, every cell passes MOQ_BINLOG_DIR=/output/binlog, which the
# harness at harness_commit must hand to the orchestrator.
check_moq_binlog() {
  if [[ "$(round .moq_binlog)" != "true" ]]; then
    log "moq binlog: off (moq_binlog unset)"
    return
  fi
  local commit
  commit="$(round .harness_commit)"
  git -C "${HARNESS_REPO}" show "${commit}:docker-compose.yml" | grep -qE '^ *- MOQ_BINLOG_DIR$' \
    || die "moq_binlog = true, but docker-compose.yml at ${commit} does not pass MOQ_BINLOG_DIR to the benchmark service: use one with the receiver's binlog capture or unset moq_binlog"
  log "moq binlog: picoquic's binary log of every MoQ connection, in each lane's binlog/, uploaded with the results"
}

# With moq_quic_stats, every cell passes MOQ_PQ_THREADED_STATS=1, which the
# harness at harness_commit must hand to the orchestrator.
check_moq_quic_stats() {
  if [[ "$(round .moq_quic_stats)" != "true" ]]; then
    log "moq quic stats: off (moq_quic_stats unset)"
    return
  fi
  local commit
  commit="$(round .harness_commit)"
  git -C "${HARNESS_REPO}" show "${commit}:docker-compose.yml" | grep -qE '^ *- MOQ_PQ_THREADED_STATS$' \
    || die "moq_quic_stats = true, but docker-compose.yml at ${commit} does not pass MOQ_PQ_THREADED_STATS to the benchmark service: use one that does or unset moq_quic_stats"
  log "moq quic stats: one MOQ_PQ_STATS line per MoQ service at stop, in each lane's run.log"
}

# With ffmpeg_readrate_catchup, every cell passes FFMPEG_READRATE_CATCHUP, which
# the harness at harness_commit must hand to the orchestrator.
check_ffmpeg_readrate_catchup() {
  local catchup
  catchup="$(round .ffmpeg_readrate_catchup)"
  if [[ -z "${catchup}" || "${catchup}" == "null" ]]; then
    log "ffmpeg readrate catchup: ffmpeg's default (ffmpeg_readrate_catchup unset)"
    return
  fi
  local commit
  commit="$(round .harness_commit)"
  git -C "${HARNESS_REPO}" show "${commit}:docker-compose.yml" | grep -qE '^ *- FFMPEG_READRATE_CATCHUP$' \
    || die "ffmpeg_readrate_catchup = ${catchup}, but docker-compose.yml at ${commit} does not pass FFMPEG_READRATE_CATCHUP to the benchmark service: use one that does or unset ffmpeg_readrate_catchup"
  log "ffmpeg readrate catchup: every FFmpeg publisher catches up at ${catchup}x after a stall"
}

# With media_dump, every cell passes MEDIA_DUMP=all, which the harness at
# harness_commit must hand to the orchestrator.
check_media_dump() {
  if [[ "$(round .media_dump)" != "true" ]]; then
    log "media dump: each suite's own (media_dump unset)"
    return
  fi
  local commit
  commit="$(round .harness_commit)"
  git -C "${HARNESS_REPO}" show "${commit}:docker-compose.yml" | grep -qE '^ *- MEDIA_DUMP$' \
    || die "media_dump = true, but docker-compose.yml at ${commit} does not pass MEDIA_DUMP to the benchmark service: use one with #90 or unset media_dump"
  log "media dump: video.h264 and audio.ogg of every test case and lane, uploaded with the results"
}

# With network_offloads, every cell turns the offloads off on each lane's
# interfaces, which the harness at harness_commit must implement.
check_network_offloads() {
  local mode commit
  mode="$(round '.network_offloads // empty')"
  if [[ -z "${mode}" ]]; then
    log "network offloads: docker's defaults (network_offloads unset)"
    return
  fi
  commit="$(round .harness_commit)"
  git -C "${HARNESS_REPO}" cat-file -e "${commit}:benchmark/offloads.py" 2>/dev/null \
    || die "network_offloads = ${mode}, but the harness at ${commit} has no benchmark/offloads.py: use one with #88 or unset network_offloads"
  git -C "${HARNESS_REPO}" show "${commit}:docker-compose.yml" | grep -qE '^ *- NETWORK_OFFLOADS$' \
    || die "network_offloads = ${mode}, but docker-compose.yml at ${commit} does not pass NETWORK_OFFLOADS to the benchmark service"
  log "network offloads: ${mode} on every interface of each lane, recorded per lane in offloads.json and in run.network_offloads"
}

# With seed_base, every cell passes --seed per suite, which the
# runner at harness_commit must take. The seeds are the module's, from
# seed_base, the replica and the suite only: printed here, they are the ones
# another round with the same seed_base gives each replica.
check_seeds() {
  local seed_base commit
  seed_base="$(round '.seed_base // empty')"
  if [[ -z "${seed_base}" ]]; then
    log "netem seeds: no --seed (seed_base unset); each suite takes its own"
    return
  fi
  commit="$(round .harness_commit)"
  git -C "${HARNESS_REPO}" show "${commit}:benchmark/runner.py" 2>/dev/null | grep -qF -- '"--seed"' \
    || die "seed_base is set, but benchmark/runner.py at ${commit} takes no --seed: use a harness with #80 or unset seed_base"
  log "netem seeds of seed_base ${seed_base}, per replica and suite:"
  round '.tests as $tests | .suite_seeds | to_entries[] | "  \(.key): \([$tests[] as $t | "\($t)=\(.value[$t])"] | join(","))"' >&2
}

# Each cell builds the MoQ receiver with --build-arg LIBMOQ_COMMIT=<the libmoq
# commit sha of BUILDINFO.md>, as receiver_libmoq_from_buildinfo of
# cell-startup.sh. The receiver's Dockerfile at harness_commit must declare
# that ARG, or the build-arg would be ignored; its default (a branch, as main's
# "benchmark-system" since #81, or a sha) is only logged.
check_receiver_libmoq_arg() {
  r1_layout && return 0
  local commit dockerfile_path dockerfile
  commit="$(round .harness_commit)"
  dockerfile_path="$(cell_constant RECEIVER_DOCKERFILE_PATH)" || exit 1
  dockerfile="$(git -C "${HARNESS_REPO}" show "${commit}:${dockerfile_path}" 2>/dev/null)" || true
  grep -qE '^ARG LIBMOQ_COMMIT(=|[[:space:]]*$)' <<< "${dockerfile}" \
    || die "${dockerfile_path} at ${commit} declares no ARG LIBMOQ_COMMIT, so the cells could not build the receiver with the media build's libmoq: use a harness whose receiver takes LIBMOQ_COMMIT"
  log "libmoq: the cells build the receiver with BUILDINFO.md's libmoq commit (${dockerfile_path} at ${commit} defaults LIBMOQ_COMMIT to '$(sed -n 's/^ARG LIBMOQ_COMMIT=//p' <<< "${dockerfile}")')"
}

# harness_protocols COMMIT -- the PROTOCOLS table of benchmark/protocols.py at
# COMMIT, as PROTOCOLS_PARSER prints it.
harness_protocols() {
  git -C "${HARNESS_REPO}" show "$1:benchmark/protocols.py" | python3 -I -c "${PROTOCOLS_PARSER}"
}

# benchmark/tests/<NN>_<name>.yaml at harness_commit whose leading number is
# the suite ID, as benchmark/test_loader.py reads it.
suite_path() {
  local path number
  while read -r path; do
    number="$(basename "${path}")"
    number="${number%%_*}"
    [[ "${number}" =~ ^[0-9]+$ ]] && (( 10#${number} == 10#$1 )) && { echo "${path}"; return 0; }
  done < <(git -C "${HARNESS_REPO}" ls-tree --name-only "$(round .harness_commit)" benchmark/tests/ | grep '\.yaml$')
  return 1
}

suite_yaml() {
  git -C "${HARNESS_REPO}" show "$(round .harness_commit):$(suite_path "$1")"
}

# Every duration: key of a suite file is a phase duration, in seconds.
suite_phase_seconds() {
  suite_yaml "$1" | awk '/^[ -]*duration:/ { sub(/.*duration:[ ]*/, ""); total += $1 } END { print total + 0 }'
}

# Test cases in a suite: the entries of its top-level tests: list, or 1.
suite_case_count() {
  suite_yaml "$1" | awk '/^tests:/ { in_list = 1; next }
    /^[^ #-]/ { in_list = 0 }
    in_list && /^  - / { cases++ }
    END { print (cases > 0 ? cases : 1) }'
}

lane_overhead_seconds() {
  if [[ "$1" == *-obs* ]]; then echo "${OBS_LANE_OVERHEAD_SECONDS}"; else echo "${FFMPEG_LANE_OVERHEAD_SECONDS}"; fi
}

# max_run_seconds = (build + per test: phases x lanes + cases x lane overheads)
# x the safety factor. Refuses the round before anything is planned when it
# exceeds max_round_hours.
estimate_max_run_seconds() {
  local lanes overhead=0 lane
  lanes="$(round '.lanes | length')"
  for lane in $(round '.lanes[]'); do
    overhead=$((overhead + $(lane_overhead_seconds "${lane}")))
  done
  local build="${BUILD_SECONDS}"
  r1_layout && build="${R1_BUILD_SECONDS}"
  local total="${build}" test_id phases cases seconds
  log "estimate: build ${build} s; lane overhead ${overhead} s per test case"
  for test_id in $(round '.tests[]'); do
    phases="$(suite_phase_seconds "${test_id}")"
    cases="$(suite_case_count "${test_id}")"
    seconds=$((phases * lanes + cases * overhead))
    log "estimate: test ${test_id}: ${phases} s of phases x ${lanes} lanes + ${cases} case(s) x ${overhead} s = ${seconds} s"
    total=$((total + seconds))
  done
  MAX_RUN_SECONDS=$(( (total * SAFETY_FACTOR_PERCENT + 99) / 100 ))
  local ceiling
  ceiling="$(awk -v hours="$(round .max_round_hours)" 'BEGIN { printf "%d", hours * 3600 }')"
  log "estimate: ${total} s x ${SAFETY_FACTOR_PERCENT}% = max_run_seconds ${MAX_RUN_SECONDS} (max_round_hours $(round .max_round_hours) = ${ceiling} s)"
  [[ "${MAX_RUN_SECONDS}" -le "${ceiling}" ]] \
    || die "max_run_seconds ${MAX_RUN_SECONDS} exceeds max_round_hours $(round .max_round_hours): split the round or raise max_round_hours"
}

# --- preflight: what every cell fetches from the bucket ----------------------------
#
# cell-startup.sh fails at stage source or media-build when an object is
# missing, after the VMs were paid for. The URIs come from the module's locals
# (through terraform console) and the file names from the cell's own
# constants, so the preflight looks for exactly what the cell will fetch.

# Every problem is listed before the round stops, with what fixes it. The
# checks run in this shell, so a listing that fails stops the round too.
preflight_bucket() {
  local problems
  problems="$(mktemp)"
  source_problems > "${problems}"
  r1_layout || media_build_problems >> "${problems}"
  if [[ -s "${problems}" ]]; then
    sed 's/^/  /' "${problems}" >&2
    rm -f "${problems}"
    die "preflight: the bucket lacks what the cells fetch (above); nothing was planned"
  fi
  rm -f "${problems}"
  if r1_layout; then
    log "preflight: $(round .source_uri) is there; harness layout ${R1_LAYOUT} fetches no media build"
  else
    log "preflight: $(round .source_uri) and $(round .media_build_uri)/ have what the cells fetch"
  fi
}

source_problems() {
  local uri listing
  uri="$(round .source_uri)"
  listing="$(list_objects "${uri}")" || exit 1
  [[ "${listing}" == "${uri}" ]] \
    || echo "${uri} is missing: run ./run-round.sh upload-source ${ROUND_FILE} --yes"
}

# As fetch_media_build and require_media_build_not_failed of cell-startup.sh:
# exactly one ffmpeg tarball, exactly one of each OBS package when an OBS
# profile is built, BUILDINFO.md unless waived, and no status.json that says
# anything but succeeded.
media_build_problems() {
  local uri listing names=() line
  uri="$(round .media_build_uri)"
  listing="$(list_objects "${uri}/")" || exit 1
  while read -r line; do
    [[ "${line}" == "${uri}/"* && "${line#"${uri}/"}" != */* ]] && names+=("${line#"${uri}/"}")
  done <<< "${listing}"
  local fix="build it with a media-build VM or upload it, or point media_build_id at a complete build"

  local globs=() obs_globs=() glob
  globs[0]="$(cell_constant FFMPEG_TARBALL_GLOB)" || exit 1
  if round_builds_obs; then
    glob="$(cell_constant OBS_PACKAGE_GLOBS)" || exit 1
    read -ra obs_globs <<< "${glob}"
    globs+=("${obs_globs[@]}")
  fi
  local count
  for glob in "${globs[@]}"; do
    count="$(count_matching "${glob}" "${names[@]}")"
    [[ "${count}" -eq 1 ]] || echo "${uri}/ has ${count} ${glob}, the cells need exactly one: ${fix}"
  done

  local buildinfo
  buildinfo="$(cell_constant BUILDINFO_NAME)" || exit 1
  if [[ "$(count_matching "${buildinfo}" "${names[@]}")" -eq 1 ]]; then
    libmoq_problems "${uri}/${buildinfo}"
  else
    if [[ "$(round .allow_missing_buildinfo)" == "true" ]]; then
      log "preflight: WARNING: ${uri}/ has no ${buildinfo}; the cells will not verify libmoq (waiver: $(round .buildinfo_waiver))"
    else
      echo "${uri}/${buildinfo} is missing, so the cells cannot tell which libmoq the receiver must build: ${fix} (or, for a smoke test, set allow_missing_buildinfo with a buildinfo_waiver)"
    fi
  fi

  if [[ "$(count_matching status.json "${names[@]}")" -eq 1 ]]; then
    local status
    status="$(gcloud_project storage cat "${uri}/status.json")" || die "could not read ${uri}/status.json"
    jq -e '.outcome == "succeeded"' <<< "${status}" >/dev/null 2>&1 \
      || echo "${uri}/status.json does not say succeeded ($(tr -d '\n' <<< "${status}")): rebuild it or pick another media_build_id"
  fi
}

# libmoq_problems BUILDINFO_URI -- as receiver_libmoq_from_buildinfo of
# cell-startup.sh: the libmoq row of the build has a 40-hex commit sha, which
# the receiver is built with, unless the round waives the libmoq check.
libmoq_problems() {
  local sha_pattern built
  sha_pattern="$(cell_constant COMMIT_SHA_PATTERN)" || exit 1
  built="$(gcloud_project storage cat "$1" | buildinfo_commit libmoq)" || die "could not read $1"
  [[ "${built}" =~ ${sha_pattern} ]] && return 0
  if [[ "$(round .allow_missing_buildinfo)" == "true" ]]; then
    log "preflight: WARNING: $1 has libmoq '${built}', not a commit sha; the cells will build the receiver with the Dockerfile's default and not verify libmoq (waiver: $(round .buildinfo_waiver))"
  else
    echo "$1 has libmoq '${built}', not a 40-hex commit sha, so the cells cannot tell which libmoq the receiver must build: point media_build_id at a build that records its libmoq sha (or, for a smoke test, set allow_missing_buildinfo with a buildinfo_waiver)"
  fi
}

# buildinfo_commit COMPONENT -- the Commit column of that row of the
# BUILDINFO.md on stdin, as buildinfo_commit of cell-startup.sh reads it.
buildinfo_commit() {
  awk -F'|' -v component="$1" '{ gsub(/ /, "", $2) } $2 == component { gsub(/ /, "", $5); print $5 }'
}

# Object URIs under a gs:// URI, one per line; nothing when none matches. Any
# other failure of the listing stops the round: it proves nothing either way.
list_objects() {
  local errors listing
  errors="$(mktemp)"
  if listing="$(gcloud_project storage ls "$1" 2> "${errors}")"; then
    rm -f "${errors}"
    [[ -z "${listing}" ]] || printf '%s\n' "${listing}"
    return 0
  fi
  if grep -q 'matched no objects' "${errors}"; then
    rm -f "${errors}"
    return 0
  fi
  cat "${errors}" >&2
  rm -f "${errors}"
  die "could not list $1"
}

# count_matching GLOB NAME... — how many of the names the glob matches.
count_matching() {
  local glob="$1" name count=0
  shift
  for name in "$@"; do
    # shellcheck disable=SC2053 # the glob is meant to match
    [[ "${name}" == ${glob} ]] && count=$((count + 1))
  done
  echo "${count}"
}

# A single-quoted constant of cell-startup.sh, the one definition of what a
# media build holds.
cell_constant() {
  local value
  value="$(sed -n "s/^readonly $1='\(.*\)'\$/\1/p" "${SCRIPT_DIR}/cell-startup.sh")"
  [[ -n "${value}" ]] || die "cell-startup.sh defines no $1"
  echo "${value}"
}

# As builds_obs of cell-startup.sh, on the profiles the module derives.
round_builds_obs() {
  [[ ",$(round '.compose_profiles | join(",")')," == *-obs,* ]]
}

# --- quota ------------------------------------------------------------------------

gcloud_project() {
  local impersonate
  impersonate="$(round '.impersonate_service_account // empty')"
  gcloud "$@" --project "$(round .project_id)" ${impersonate:+--impersonate-service-account "${impersonate}"}
}

# vCPUs the quota counts for one cell: the machine type's, whatever its
# threads_per_core (c2d-standard-16 with one thread per core still uses 16).
machine_vcpus() {
  local machine_type
  machine_type="$(round .machine_type)"
  echo "${machine_type##*-}"
}

# Cells that fit the free CPU quota: the machine family's (T2D_CPUS, C2D_CPUS)
# and CPUS in the region, CPUS_ALL_REGIONS in the project, and one in-use
# address per cell when cells get an external IP.
cells_that_fit_quota() {
  local region_quotas project_quotas family vcpus
  region_quotas="$(gcloud_project compute regions describe "$(round .region)" --format=json)" \
    || die "could not read the quotas of region $(round .region)"
  project_quotas="$(gcloud_project compute project-info describe --format=json)" \
    || die "could not read the project quotas"
  family="$(round '.machine_type | split("-")[0] | ascii_upcase')_CPUS"
  vcpus="$(machine_vcpus)"
  jq -n --argjson region "${region_quotas}" --argjson project "${project_quotas}" \
    --arg family "${family}" --argjson vcpus "${vcpus}" --argjson external_ip "$(round .assign_external_ip)" '
    def room($quotas; $metric; $per_cell):
      [$quotas.quotas[] | select(.metric == $metric) | ((.limit - .usage) / $per_cell | floor)];
    (room($region; $family; $vcpus) + room($region; "CPUS"; $vcpus) + room($project; "CPUS_ALL_REGIONS"; $vcpus)
     + (if $external_ip then room($region; "IN_USE_ADDRESSES"; 1) else [] end))
    | if length == 0 then error("no CPU quota found") else min | if . < 0 then 0 else . end end'
}

# The round shares one VPC network, which counts against the project's NETWORKS
# quota (the default network already takes one). A resumed round reuses its own.
require_network_quota() {
  local network="mhv27-bench-${ROUND_ID}" existing project_quotas room
  existing="$(gcloud_project compute networks list --filter="name=${network}" --format="value(name)")" \
    || die "could not list the project's networks"
  if [[ -n "${existing}" ]]; then
    log "network ${network} already exists: the round reuses it"
    return 0
  fi
  project_quotas="$(gcloud_project compute project-info describe --format=json)" \
    || die "could not read the project quotas"
  room="$(jq -n --argjson project "${project_quotas}" \
    '[$project.quotas[] | select(.metric == "NETWORKS") | .limit - .usage] | if length == 0 then error("no NETWORKS quota found") else min end')" \
    || die "the project quotas have no NETWORKS metric"
  [[ "${room}" -ge 1 ]] || die "the NETWORKS quota is full (${room} free): the round needs one network for ${network}"
  log "NETWORKS quota: ${room} free, the round takes 1"
}

# --- terraform --------------------------------------------------------------------

terraform_round() {
  TF_WORKSPACE="${ROUND_ID}" terraform "$1" -input=false -no-color "${@:2}"
}

# For the state commands (show, state rm), which take no -input.
terraform_state() {
  TF_WORKSPACE="${ROUND_ID}" terraform "$@"
}

round_vars() {
  printf '%s\n' -var-file="${ROUND_FILE}" -var-file="${CELLS_FILE}" -var "max_run_seconds=${MAX_RUN_SECONDS}"
}

ensure_workspace() {
  env -u TF_WORKSPACE terraform workspace list | grep -qE "^[* ] ${ROUND_ID}$" && return 0
  env -u TF_WORKSPACE terraform workspace new "${ROUND_ID}" >/dev/null
  env -u TF_WORKSPACE terraform workspace select default >/dev/null
}

# cells.tfvars.json: every replica in state running, with its zone and attempt,
# but for one whose VM already deleted itself: the poll has not read its
# status.json yet, and an apply would create its VM again under the same name.
# The VM name is main.tf's.
write_cells_file() {
  jq --argjson zones "$(round .zones)" --arg round_id "${ROUND_ID}" --rawfile self_deleted "${SELF_DELETED_VMS}" \
    '($self_deleted | split("\n")) as $gone
    | {cells: (.replicas | with_entries(select(.value.state == "running"
        and ("mhv27-\($round_id)-\(.key)-a\(.value.attempt)" | IN($gone[]) | not))
      | .value = {zone: $zones[.value.zone_index], attempt: .value.attempt}))}' "${LEDGER}" > "${CELLS_FILE}.new"
  mv "${CELLS_FILE}.new" "${CELLS_FILE}"
}

# --- self-deleted cells ------------------------------------------------------------
#
# A cell deletes its own VM when its run ends (cell-startup.sh), while the
# Terraform state still has its instance and IAM member. Two cases follow.
#
# The VM is gone before Terraform reads it. The google provider drops from the
# state, during the refresh, a resource whose read answers 404, so plan, apply
# and destroy go on; but an apply would then create the VM again, under the same
# name, for a replica still running in the ledger because the poll has not read
# its status.json yet. So before the first plan, each later apply and the
# destroy, an instance whose VM Compute Engine reports as not found leaves the
# state with its IAM member, and its VM is recorded in self-deleted-vms, which
# keeps the replica out of the cells map. It also clears a state that still
# holds a gone VM for any other reason. Only "not found" counts: any other error proves nothing, and dropping
# a live VM from the state would leave it running outside Terraform.
#
# The VM is gone between that check and the refresh. The plan then creates it
# again, so every apply is of a saved plan, checked first (see plan_round):
# a saved plan does not refresh again, so what was checked is what runs.
#
# The VM is still deleting itself when Terraform reads it and is gone when
# Terraform deletes it (a pilot round, 2026-10-23: the final destroy failed with
# "Error deleting instance: googleapi: Error 404" on google_compute_instance.cell["r01"]).
# A destroy, or an apply that deletes or replaces cells, that fails so forgets
# the self-deleted cells, with the same check, and runs once more. A second such
# failure, or a 404 for a VM that Compute Engine still describes, stops the round.

forget_self_deleted_cells() {
  local key name zone addresses
  while IFS=$'\t' read -r key name zone addresses; do
    vm_exists "${name}" "${zone}" && continue
    # shellcheck disable=SC2086 # one word per address
    terraform_state state rm ${addresses} > /dev/null || die "terraform state rm ${addresses} failed"
    echo "${name}" >> "${SELF_DELETED_VMS}"
    log "${key}: VM ${name} in ${zone} deleted itself; removed ${addresses} from the Terraform state"
  done < <(cells_in_state)
}

# One line per cell instance in the round's state: its key, VM name, zone, and
# the state addresses of the instance and its IAM member, space-separated.
cells_in_state() {
  local state
  state="$(terraform_state show -json -no-color)" || die "could not read the Terraform state of workspace ${ROUND_ID}"
  jq -r '[.values.root_module.resources // [] | .[]
      | select((.type == "google_compute_instance" and .name == "cell")
        or (.type == "google_compute_instance_iam_member" and .name == "cell_self_delete"))] as $cells
    | $cells[] | select(.type == "google_compute_instance") | .index as $key
    | [$key, .values.name, (.values.zone | split("/") | last),
       ([$cells[] | select(.index == $key) | .address] | join(" "))]
    | @tsv' <<< "${state}"
}

# vm_exists NAME ZONE -- true when the VM exists, false when Compute Engine
# answers that it was not found; any other answer stops the round.
vm_exists() {
  local name="$1" zone="$2" errors found
  errors="$(mktemp)"
  if found="$(gcloud_project compute instances describe "${name}" --zone "${zone}" --format="value(name)" 2> "${errors}")"; then
    rm -f "${errors}"
    [[ "${found}" == "${name}" ]] || die "gcloud describes VM ${name} in ${zone} as '${found}'"
    return 0
  fi
  if grep -qF "/zones/${zone}/instances/${name}' was not found" "${errors}"; then
    rm -f "${errors}"
    return 1
  fi
  sed 's/^/  /' "${errors}" >&2
  rm -f "${errors}"
  die "could not tell whether VM ${name} in ${zone} still exists (gcloud above); the Terraform state is left as it is"
}

# Reads error diagnostics (see error_diagnostics) and prints <name> <tab> <zone>
# of every cell VM that Terraform could not delete because it was already gone.
# Terraform 1.17 with the google provider sends that diagnostic without an
# address (two rounds of 2026-10): one
# without an address counts only when its VM, by name and zone, is a cell
# instance in the round's state, which a failed delete leaves there. Any other
# diagnostic is not printed, and failed_cells takes it as a failure.
vms_gone_on_delete() {
  local address message name zone cells="" cells_read=false
  while IFS=$'\t' read -r address message; do
    [[ "${message}" =~ ${GONE_ON_DELETE_PATTERN} ]] || continue
    zone="${BASH_REMATCH[1]}" name="${BASH_REMATCH[2]}"
    if [[ "${address}" == "-" ]]; then
      [[ "${cells_read}" == "true" ]] || { cells="$(cells_in_state | cut -f2,3)"; cells_read=true; }
      grep -qFx "${name}"$'\t'"${zone}" <<< "${cells}" || continue
    else
      [[ "${address}" =~ ${CELL_ADDRESS_PATTERN} ]] || continue
    fi
    printf '%s\t%s\n' "${name}" "${zone}"
  done
  return 0
}

# forget_vms_gone_on_delete VMS -- after a delete that found the VMs of VMS
# (<name> <tab> <zone> per line) already gone: forgets the self-deleted cells,
# and stops the round if one of those VMs is still in the state, that is,
# Compute Engine still describes it.
forget_vms_gone_on_delete() {
  local remaining name zone
  forget_self_deleted_cells
  remaining="$(cells_in_state | cut -f2)"
  while IFS=$'\t' read -r name zone; do
    ! grep -qFx "${name}" <<< "${remaining}" \
      || die "terraform could not delete VM ${name} in ${zone} (404, not found), but Compute Engine still describes it; the Terraform state is left as it is"
  done <<< "$1"
}

# One line per error diagnostic of a terraform -json log: its address (or -)
# <tab> its summary and detail.
error_diagnostics() {
  jq -r 'select(.type? == "diagnostic" and .diagnostic.severity == "error")
    | (.diagnostic.detail // "") as $detail
    | [(.diagnostic.address // "-"), ((.diagnostic.summary // "") + (if $detail == "" then "" else ": " + $detail end) | gsub("[\t\n]"; " "))]
    | @tsv' "$1" 2>/dev/null || true
}

# Prints a terraform -json log for the operator: its error diagnostics, or the
# whole log when it has none.
show_terraform_errors() {
  local errors
  errors="$(error_diagnostics "$1")"
  if [[ -n "${errors}" ]]; then sed 's/^/  /' <<< "${errors}" >&2; else cat "$1" >&2; fi
}

# Plans the cells map into PLAN_FILE, which is what the next apply runs. A plan
# that creates the VM of a replica whose current attempt already started would
# relaunch it under the same name: its VM deleted itself after
# forget_self_deleted_cells asked about it, and the refresh dropped it from the
# state. Such a replica leaves the cells map, as forget_self_deleted_cells would
# have left it, and the cells map is planned again; the poll reads its
# status.json. Each pass leaves out at least one more replica, so this ends.
plan_round() {
  local replicas replica
  while true; do
    run_plan
    replicas="$(replicas_created_again)"
    [[ -n "${replicas}" ]] || return 0
    for replica in ${replicas}; do
      leave_out_created_again "${replica}"
    done
    write_cells_file
  done
}

run_plan() {
  local vars
  mapfile -t vars < <(round_vars)
  terraform_round plan "${vars[@]}" -out="${PLAN_FILE}" > "${STATE_DIR}/plan.log" 2>&1 \
    || { cat "${STATE_DIR}/plan.log" >&2; die "terraform plan failed"; }
  grep -E '^  # .* will be|^  # .* must be|^Plan:' "${STATE_DIR}/plan.log" >&2 || true
}

# The replicas whose cell instance the saved plan creates (or replaces) but
# which are not waiting for a VM: see ready_to_launch.
replicas_created_again() {
  local plan replica
  plan="$(terraform_state show -json -no-color "${PLAN_FILE}")" || die "could not read the saved plan ${PLAN_FILE}"
  for replica in $(jq -r '.resource_changes // [] | .[]
      | select(.type == "google_compute_instance" and .name == "cell" and (.change.actions | index("create")))
      | .index' <<< "${plan}"); do
    ready_to_launch "${replica}" || echo "${replica}"
  done
}

# A replica waits for a VM when it is running in the ledger and its current
# attempt has no started_at yet: mark_started sets it after the apply that
# creates the VM, and a new attempt or zone starts without it.
ready_to_launch() {
  jq -e --arg replica "$1" '.replicas[$replica] | .state == "running" and .started_at == null' "${LEDGER}" > /dev/null
}

# leave_out_created_again REPLICA -- keeps the replica out of the cells map when
# Compute Engine reports its VM not found. Otherwise nothing is applied and the
# round stops: the state has lost a VM that is still there, or the ledger and
# the cells map disagree, and creating it again or dropping it would both hide that.
leave_out_created_again() {
  local replica="$1" state name zone
  state="$(replica_field "${replica}" state)"
  [[ "${state}" == "running" ]] \
    || die "the plan creates the VM of ${replica}, which is ${state} in the ledger; nothing was applied; see ${STATE_DIR}/plan.log"
  name="$(cell_name "${replica}")"
  zone="$(zone_of "${replica}")"
  ! grep -qFx "${name}" "${SELF_DELETED_VMS}" \
    || die "the plan creates VM ${name} again, which is in ${SELF_DELETED_VMS} already; nothing was applied"
  ! vm_exists "${name}" "${zone}" \
    || die "the plan creates VM ${name} in ${zone} again, which is not in the Terraform state but Compute Engine still describes; nothing was applied; resume with run --yes or end the round with destroy"
  echo "${name}" >> "${SELF_DELETED_VMS}"
  log "${replica}: the plan creates VM ${name} in ${zone} again, which deleted itself after the check; leaving ${replica} out of the cells map and planning again"
}

# Applies the saved plan. Prints one line per cell the apply failed for:
# <replica> <tab> <message>.
apply_round() {
  run_apply
  local gone
  gone="$(error_diagnostics "${APPLY_LOG}" | vms_gone_on_delete)"
  if [[ -n "${gone}" ]]; then
    log "apply: $(describe_vms "${gone}") deleted itself while terraform deleted it; forgetting the self-deleted cells and applying once more"
    forget_vms_gone_on_delete "${gone}"
    write_cells_file
    plan_round >&2
    run_apply
    [[ -z "$(error_diagnostics "${APPLY_LOG}" | vms_gone_on_delete)" ]] \
      || { show_terraform_errors "${APPLY_LOG}"; die "terraform apply found a self-deleted cell VM again after forgetting the self-deleted cells; see ${APPLY_LOG}"; }
  fi
  failed_cells
}

# One terraform apply of the saved plan; sets APPLY_LOG and APPLY_STATUS.
run_apply() {
  APPLY_LOG="${STATE_DIR}/apply-$(date -u +%Y%m%dT%H%M%S)-${RANDOM}.jsonl"
  APPLY_STATUS=0
  terraform_round apply -json "${PLAN_FILE}" > "${APPLY_LOG}" 2>&1 || APPLY_STATUS=$?
}

# The cells the last apply failed for, from its diagnostics. A diagnostic only
# counts for a replica of the cells map just applied. One for a replica outside
# it (done already, say) stops the round instead: that replica's outcome is
# recorded and must not change, and an error on a resource the round no longer
# runs leaves its state in GCP unexplained, so the round spends no more on it.
# The cells still running end by themselves within max_run_seconds, and the
# ledger lets run --yes resume the round.
failed_cells() {
  local errors
  errors="$(error_diagnostics "${APPLY_LOG}")"
  [[ "${APPLY_STATUS}" -eq 0 || -n "${errors}" ]] || { cat "${APPLY_LOG}" >&2; die "terraform apply failed without a diagnostic"; }
  local address message replica outside=0
  while IFS=$'\t' read -r address message; do
    [[ -n "${message}" ]] || continue
    replica="$(replica_of_address "${address}")"
    [[ -n "${replica}" ]] || die "terraform apply failed on a shared resource (${address:-no address}): ${message}; see ${APPLY_LOG}"
    in_cells_map "${replica}" && continue
    log "apply: an error on ${address}, of replica ${replica}, which this apply does not run ($(replica_field "${replica}" state)): ${message}"
    outside=1
  done <<< "${errors}"
  [[ "${outside}" -eq 0 ]] \
    || die "terraform apply failed on a replica it does not run (above), whose state is left as it is; resume with run --yes or end the round with destroy; see ${APPLY_LOG}"
  while IFS=$'\t' read -r address message; do
    [[ -n "${message}" ]] && printf '%s\t%s\n' "$(replica_of_address "${address}")" "${message}"
  done <<< "${errors}"
  return 0
}

# The replica in a state address, such as google_compute_instance.cell["r01"];
# nothing for a shared resource.
replica_of_address() {
  [[ "$1" =~ \[\"(r[0-9]{2})\"\] ]] && echo "${BASH_REMATCH[1]}"
  return 0
}

in_cells_map() {
  jq -e --arg replica "$1" '.cells | has($replica)' "${CELLS_FILE}" > /dev/null
}

# "VM <name> in <zone>" for each line of <name> <tab> <zone>, comma-separated.
describe_vms() {
  awk -F'\t' '{ printf "%sVM %s in %s", (NR > 1 ? ", " : ""), $1, $2 }' <<< "$1"
}

# --- the ledger: one entry per replica --------------------------------------------
#
# state: pending (needs a VM), running (in the cells map; started_at once the
# apply created its VM), succeeded, failed (harness failure, not retried),
# exhausted (stockout in every zone), gave-up (infra failures up to
# max_attempts). attempts[]: zone, start and end, outcome and why.

init_ledger() {
  [[ -f "${LEDGER}" ]] && { log "resuming from ${LEDGER}"; return 0; }
  jq -n --argjson replicas "$(round .replicas)" '{replicas: ([range(1; $replicas + 1)
    | {key: ("r" + (if . < 10 then "0" else "" end) + tostring), value: {state: "pending", zone_index: 0, attempt: 1, attempts: []}}]
    | from_entries)}' > "${LEDGER}"
}

ledger_update() {
  jq "$@" "${LEDGER}" > "${LEDGER}.new" && mv "${LEDGER}.new" "${LEDGER}"
}

replicas_in() {
  jq -r --arg state "$1" '.replicas | to_entries[] | select(.value.state == $state) | .key' "${LEDGER}"
}

replica_field() {
  jq -r --arg replica "$1" ".replicas[\$replica].$2" "${LEDGER}"
}

zone_of() {
  jq -r --argjson zones "$(round .zones)" --argjson index "$(replica_field "$1" zone_index)" -n '$zones[$index]'
}

cell_name() {
  echo "mhv27-${ROUND_ID}-$1-a$(replica_field "$1" attempt)"
}

cell_prefix() {
  echo "gs://$(round .bucket)/runs/${ROUND_ID}/$1/a$(replica_field "$1" attempt)"
}

# Marks pending replicas running, up to the parallel limit.
fill_slots() {
  local limit="$1" running replica
  running="$(replicas_in running | wc -l)"
  for replica in $(replicas_in pending); do
    [[ "${running}" -lt "${limit}" ]] || break
    ledger_update --arg r "${replica}" '.replicas[$r].state = "running"'
    running=$((running + 1))
  done
}

# Closes the replica's current attempt with an outcome and a reason.
close_attempt() {
  local replica="$1" outcome="$2" reason="$3" ended_at="${4:-$(date +%s)}"
  ledger_update --arg r "${replica}" --arg zone "$(zone_of "${replica}")" --arg outcome "${outcome}" \
    --arg reason "${reason}" --argjson ended "${ended_at}" '
    .replicas[$r] as $cell
    | .replicas[$r].attempts += [{attempt: $cell.attempt, zone: $zone, started_at: $cell.started_at,
                                  ended_at: $ended, outcome: $outcome, reason: $reason}]
    | del(.replicas[$r].started_at)'
}

set_state() {
  ledger_update --arg r "$1" --arg state "$2" '.replicas[$r].state = $state'
}

# An infrastructure failure: a new attempt, in the same zone, until max_attempts.
retry_or_give_up() {
  local replica="$1" reason="$2" ended_at="${3:-}"
  close_attempt "${replica}" infra-failure "${reason}" ${ended_at:+"${ended_at}"}
  if [[ "$(replica_field "${replica}" attempt)" -lt "$(round .max_attempts)" ]]; then
    ledger_update --arg r "${replica}" '.replicas[$r].attempt += 1 | .replicas[$r].state = "pending"'
    log "${replica}: ${reason}; retrying as attempt $(replica_field "${replica}" attempt)"
  else
    set_state "${replica}" gave-up
    log "${replica}: ${reason}; no attempts left (max_attempts $(round .max_attempts))"
  fi
}

# A zone that cannot host the cell: the next zone of the list, same attempt.
move_to_next_zone() {
  local replica="$1" message="$2"
  local zone next
  zone="$(zone_of "${replica}")"
  next="$(( $(replica_field "${replica}" zone_index) + 1 ))"
  if [[ "${next}" -lt "$(round '.zones | length')" ]]; then
    ledger_update --arg r "${replica}" --argjson next "${next}" '.replicas[$r].zone_index = $next | .replicas[$r].state = "pending"'
    log "${replica}: ${zone} cannot host it (${message:0:120}); moving to $(zone_of "${replica}")"
  else
    close_attempt "${replica}" exhausted "no zone could host it; last: ${message:0:200}"
    set_state "${replica}" exhausted
    log "${replica}: no zone of $(round '.zones | join(",")') could host it; the round goes on without it"
  fi
}

handle_apply_failures() {
  local replica message
  while IFS=$'\t' read -r replica message; do
    [[ -n "${replica}" ]] || continue
    if [[ "${message}" =~ ${ZONE_UNAVAILABLE_PATTERN} ]]; then
      move_to_next_zone "${replica}" "${message}"
    else
      ledger_update --arg r "${replica}" --argjson now "$(date +%s)" '.replicas[$r].started_at //= $now'
      retry_or_give_up "${replica}" "VM not created: ${message:0:200}"
    fi
  done
}

mark_started() {
  local replica
  for replica in $(replicas_in running); do
    ledger_update --arg r "${replica}" --argjson now "$(date +%s)" '.replicas[$r].started_at //= $now'
  done
}

# One look at every running cell: its status.json, or whether its VM is gone.
poll_cells() {
  local instances replica status outcome stage at
  instances="$(gcloud_project compute instances list --filter="labels.round=${ROUND_ID}" --format="value(name)")" \
    || { log "could not list the instances; trying again at the next poll"; return 0; }
  for replica in $(replicas_in running); do
    status="$(gcloud_project storage cat "$(cell_prefix "${replica}")/status.json" 2>/dev/null)" || status=""
    if [[ -n "${status}" ]]; then
      outcome="$(jq -r .outcome <<< "${status}")"
      stage="$(jq -r .stage <<< "${status}")"
      at="$(date -d "$(jq -r .at <<< "${status}")" +%s 2>/dev/null || date +%s)"
      if [[ "${outcome}" == "succeeded" ]]; then
        close_attempt "${replica}" succeeded "" "${at}"
        set_state "${replica}" succeeded
        log "${replica}: succeeded"
      elif [[ "${stage}" =~ ${INFRA_STAGES_PATTERN} ]]; then
        retry_or_give_up "${replica}" "failed at stage ${stage}" "${at}"
      else
        close_attempt "${replica}" failed "failed at stage ${stage}$(jq -r '.test // empty | " (test \(.))"' <<< "${status}")" "${at}"
        set_state "${replica}" failed
        log "${replica}: failed at stage ${stage}; not retried"
      fi
    elif ! grep -qx "$(cell_name "${replica}")" <<< "${instances}"; then
      retry_or_give_up "${replica}" "VM gone without status.json"
    fi
  done
}

# --- run ------------------------------------------------------------------------

run_round() {
  local yes="$1"
  init_ledger
  ensure_workspace
  fill_slots "${EFFECTIVE_PARALLEL}"
  forget_self_deleted_cells
  write_cells_file
  log "plan of the first batch: $(jq -c '.cells | keys' "${CELLS_FILE}")"
  plan_round
  if [[ "${yes}" != "true" ]]; then
    log "stopping after plan: a round spends money; run again with --yes to apply"
    return 0
  fi

  # The saved plan was made against the state as it is now.
  local planned=true applied=""
  while true; do
    fill_slots "${EFFECTIVE_PARALLEL}"
    write_cells_file
    if [[ "$(jq -cS .cells "${CELLS_FILE}")" != "${applied}" && "$(jq '.cells | length' "${CELLS_FILE}")" -gt 0 ]]; then
      if [[ "${planned}" != "true" ]]; then
        forget_self_deleted_cells
        write_cells_file
        plan_round
      fi
      log "apply: $(jq -c '.cells' "${CELLS_FILE}")"
      apply_round | handle_apply_failures
      planned=false
      mark_started
      write_cells_file
      applied="$(jq -cS .cells "${CELLS_FILE}")"
      # A cell moved to another zone or retried is pending again: apply now.
      [[ -n "$(replicas_in pending)" && "$(replicas_in running | wc -l)" -lt "${EFFECTIVE_PARALLEL}" ]] && continue
    fi
    [[ -n "$(replicas_in running)$(replicas_in pending)" ]] || break
    sleep "${POLL_SECONDS}"
    poll_cells
  done

  log "every replica is done: $(jq -c '[.replicas | to_entries[] | {(.key): .value.state}] | add' "${LEDGER}")"
  destroy_round
  write_summary
  [[ -z "$(jq -r '.replicas[] | select(.state != "succeeded") | .state' "${LEDGER}")" ]] \
    || die "not every replica succeeded; see the summary"
}

# --- destroy and inventory -----------------------------------------------------

destroy_round() {
  # Any value the validation accepts will do: destroy creates nothing.
  [[ -n "${MAX_RUN_SECONDS}" ]] || MAX_RUN_SECONDS="$(round '[600, (.max_round_hours * 3600 | floor)] | max')"
  echo '{"cells": {}}' > "${CELLS_FILE}"
  if env -u TF_WORKSPACE terraform workspace list | grep -qE "^[* ] ${ROUND_ID}$"; then
    forget_self_deleted_cells
    destroy_workspace destroy.log || destroy_again_after_self_deletion
    env -u TF_WORKSPACE terraform workspace delete "${ROUND_ID}" >/dev/null
    log "destroyed workspace ${ROUND_ID}"
  fi
  check_inventory
}

# destroy_workspace LOG_NAME -- terraform destroy of the round, its -json log
# in round-state/<round_id>/LOG_NAME.
destroy_workspace() {
  local vars
  mapfile -t vars < <(round_vars)
  terraform_round destroy -json -auto-approve "${vars[@]}" > "${STATE_DIR}/$1" 2>&1
}

# After a failed destroy: once more when it failed on cell VMs that had already
# deleted themselves, after forgetting them; otherwise the round stops.
destroy_again_after_self_deletion() {
  local first="${STATE_DIR}/destroy.log" gone
  gone="$(error_diagnostics "${first}" | vms_gone_on_delete)"
  [[ -n "${gone}" ]] || { show_terraform_errors "${first}"; die "terraform destroy failed; see ${first}"; }
  log "destroy: $(describe_vms "${gone}") deleted itself while terraform deleted it; forgetting the self-deleted cells and destroying once more"
  forget_vms_gone_on_delete "${gone}"
  destroy_workspace destroy-retry.log \
    || { show_terraform_errors "${STATE_DIR}/destroy-retry.log"; die "terraform destroy failed again after forgetting the self-deleted cells; see ${STATE_DIR}/destroy-retry.log"; }
}

# Names of the shared resources, derived as main.tf derives them.
service_account_id() {
  local prefix="${ROUND_ID:0:16}"
  while [[ "${prefix}" == *- ]]; do prefix="${prefix%-}"; done
  echo "mhv27-${prefix}-$(printf '%s' "${ROUND_ID}" | sha1sum | cut -c1-7)"
}

# What is left of the round in the project must be nothing. The same listing
# must find a resource known to exist, or an empty answer proves nothing.
# gcloud's name= filter is not an exact match: name=mhv27-bench-r2-verify-e also
# lists mhv27-bench-r2-verify-e-bbr. The filter only narrows the listing; this
# keeps the lines that are exactly the round's resource.
only_named() {
  awk -v name="$1" '$0 == name'
}

check_inventory() {
  local control
  control="$(gcloud_project compute networks list --filter="name=${INVENTORY_CONTROL_NETWORK}" --format="value(name)")" || control=""
  [[ "${control}" == "${INVENTORY_CONTROL_NETWORK}" ]] \
    || die "inventory inconclusive: the listing does not find the ${INVENTORY_CONTROL_NETWORK} network (set INVENTORY_CONTROL_NETWORK to a network that exists)"

  local leftovers
  leftovers="$({
    gcloud_project compute instances list --filter="labels.round=${ROUND_ID}" --format="value(name)" | sed 's/^/instance /'
    gcloud_project compute disks list --filter="labels.round=${ROUND_ID}" --format="value(name)" | sed 's/^/disk /'
    gcloud_project compute networks list --filter="name=mhv27-bench-${ROUND_ID}" --format="value(name)" \
      | only_named "mhv27-bench-${ROUND_ID}" | sed 's/^/network /'
    gcloud_project compute networks subnets list --filter="name=mhv27-cells-${ROUND_ID}" --format="value(name)" \
      | only_named "mhv27-cells-${ROUND_ID}" | sed 's/^/subnet /'
    gcloud_project compute firewall-rules list --filter="name=mhv27-allow-iap-ssh-${ROUND_ID}" --format="value(name)" \
      | only_named "mhv27-allow-iap-ssh-${ROUND_ID}" | sed 's/^/firewall /'
    gcloud_project compute routers list --filter="name=mhv27-nat-router-${ROUND_ID}" --format="value(name)" \
      | only_named "mhv27-nat-router-${ROUND_ID}" | sed 's/^/router /'
    gcloud_project iam service-accounts list --filter="email:$(service_account_id)@" --format="value(email)" | sed 's/^/service-account /'
  })" || die "inventory incomplete: a listing failed"
  if [[ -n "${leftovers}" ]]; then
    printf '%s\n' "${leftovers}" >&2
    die "inventory not empty: the round left the resources above"
  fi
  log "inventory: nothing of round ${ROUND_ID} left (control: found network ${control})"
}

# --- upload-source: the harness tarball the cells fetch ----------------------------

# git archive of harness_commit, from HARNESS_REPO, to the source_uri the
# cells read; with the R1 layout, with the content of every submodule at the
# commit harness_commit records for it. It never overwrites: the bucket may
# keep versions or hold its objects, and a cell may be reading the object.
# When it already exists, it is downloaded and checked instead. Writing to the
# bucket needs --yes.
upload_source() {
  local yes="$1" commit uri
  commit="$(round .harness_commit)"
  uri="$(round .source_uri)"
  git -C "${HARNESS_REPO}" cat-file -e "${commit}^{commit}" 2>/dev/null \
    || die "harness_commit ${commit} is not in ${HARNESS_REPO}: fetch it (git -C ${HARNESS_REPO} fetch origin ${commit}) or set HARNESS_REPO to a checkout that has it"
  UPLOAD_DIR="$(mktemp -d)"
  trap 'rm -rf "${UPLOAD_DIR}"' EXIT
  local tarball="${UPLOAD_DIR}/$(basename "${uri}")" listing
  listing="$(list_objects "${uri}")" || exit 1
  if [[ "${listing}" == "${uri}" ]]; then
    gcloud_project storage cp "${uri}" "${tarball}" >/dev/null 2>&1 || die "could not download ${uri} to check it"
    local archived
    archived="$(archive_commit "${tarball}")"
    [[ "${archived}" == "${commit}" ]] \
      || die "${uri} exists but is ${archived:-not a git archive}, not ${commit}, so the cells will refuse it; upload-source does not overwrite: check where it came from and remove it by hand (gcloud storage rm ${uri}), then run upload-source again"
    ! r1_layout || require_archived_submodules "${tarball}" \
      || die "${uri} exists but lacks the submodules, so the cells will refuse it; remove it by hand (gcloud storage rm ${uri}), then run upload-source again"
    log "${uri} already exists and is a git archive of ${commit}: nothing to upload"
    return 0
  fi

  archive_source "${commit}" "${tarball}"
  [[ "$(archive_commit "${tarball}")" == "${commit}" ]] || die "git archive of ${commit} does not carry that commit ID"
  ! r1_layout || require_archived_submodules "${tarball}" || die "the tarball of ${commit} lacks the content of its submodules"
  log "will upload $(basename "${tarball}") ($(du -h "${tarball}" | cut -f1)), git archive of ${commit} from ${HARNESS_REPO}, to ${uri}"
  if [[ "${yes}" != "true" ]]; then
    log "stopping before the upload: it writes to the bucket; run again with --yes"
    return 0
  fi
  gcloud_project storage cp --no-clobber "${tarball}" "${uri}" >&2 || die "could not upload ${uri}"
  listing="$(list_objects "${uri}")" || exit 1
  [[ "${listing}" == "${uri}" ]] || die "the upload did not create ${uri}"
  log "uploaded ${uri}"
}

# archive_source COMMIT TARBALL -- the git archive the cells take. The current
# layout archives no submodules, so a commit with any is refused there. With
# the R1 layout, each submodule is archived as a tree (no commit header of its
# own) under its path and appended to the superproject's archive, whose
# header, read by get-tar-commit-id, stays the first; the manifest of
# cell-startup.sh records each submodule's path, commit and URL.
archive_source() {
  local commit="$1" tarball="$2" gitlinks
  gitlinks="$(git -C "${HARNESS_REPO}" ls-tree -r "${commit}" | awk -F'\t' '$1 ~ / commit / { split($1, mode, " "); print mode[3] "\t" $2 }')"
  if ! r1_layout; then
    [[ -z "${gitlinks}" ]] \
      || die "harness_commit ${commit} has submodules ($(cut -f2 <<< "${gitlinks}" | paste -sd ' ' -)), which harness layout $(round .harness_layout) does not archive"
    git -C "${HARNESS_REPO}" archive --format=tar.gz -o "${tarball}" "${commit}"
    return
  fi
  [[ -n "${gitlinks}" ]] || die "harness layout ${R1_LAYOUT} takes the moq submodule from harness_commit ${commit}, which has no submodules"

  local tar="${UPLOAD_DIR}/source.tar" manifest_dir="${UPLOAD_DIR}/manifest" manifest sha path url repo
  manifest="$(cell_constant SUBMODULES_MANIFEST)" || exit 1
  mkdir -p "${manifest_dir}"
  git -C "${HARNESS_REPO}" archive --format=tar -o "${tar}" "${commit}"
  while IFS=$'\t' read -r sha path; do
    url="$(submodule_url "${commit}" "${path}")"
    repo="$(submodule_repo "${path}" "${sha}" "${url}")"
    git -C "${repo}" archive --format=tar --prefix="${path}/" -o "${UPLOAD_DIR}/submodule.tar" "${sha}^{tree}"
    tar -A -f "${tar}" "${UPLOAD_DIR}/submodule.tar"
    printf '%s\t%s\t%s\n' "${path}" "${sha}" "${url}" >> "${manifest_dir}/${manifest}"
    log "submodule ${path}: ${sha} from ${repo}"
  done <<< "${gitlinks}"
  tar -r -f "${tar}" -C "${manifest_dir}" "${manifest}"
  gzip -n -c "${tar}" > "${tarball}"
}

# submodule_url COMMIT PATH -- the URL .gitmodules gives the submodule at PATH.
submodule_url() {
  local modules name url
  modules="$(git -C "${HARNESS_REPO}" show "$1:.gitmodules")" || die "harness_commit $1 has a submodule at $2 but no .gitmodules"
  name="$(git config -f <(printf '%s\n' "${modules}") --get-regexp '^submodule\..*\.path$' \
    | awk -v path="$2" '$2 == path { sub(/^submodule\./, "", $1); sub(/\.path$/, "", $1); print $1 }')"
  url="$(git config -f <(printf '%s\n' "${modules}") --get "submodule.${name}.url")" \
    || die ".gitmodules at $1 has no url for the submodule at $2"
  [[ "${url}" != ./* && "${url}" != ../* ]] || die "the submodule at $2 has a relative url (${url}), which upload-source does not resolve"
  echo "${url}"
}

# submodule_repo PATH SHA URL -- a git directory that has SHA: the checkout's
# own submodule repository when it was initialised, or else a shallow fetch of
# SHA alone from URL into the upload's temporary directory.
submodule_repo() {
  local path="$1" sha="$2" url="$3" repo
  repo="$(git -C "${HARNESS_REPO}" rev-parse --path-format=absolute --git-path "modules/${path}")"
  if git -C "${repo}" cat-file -e "${sha}^{commit}" 2>/dev/null; then
    echo "${repo}"
    return
  fi
  repo="${UPLOAD_DIR}/submodules/${path//\//_}.git"
  git init -q --bare "${repo}"
  git -C "${repo}" fetch -q --depth 1 "${url}" "${sha}" >&2 || die "could not fetch ${sha} of the submodule at ${path} from ${url}"
  git -C "${repo}" cat-file -e "${sha}^{commit}" || die "fetching ${sha} from ${url} did not bring that commit"
  echo "${repo}"
}

# require_archived_submodules TARBALL -- the tarball has the manifest, and
# files under the path of every submodule the manifest lists.
require_archived_submodules() {
  local tarball="$1" manifest entries path sha url
  manifest="$(cell_constant SUBMODULES_MANIFEST)" || exit 1
  entries="$(tar -tzf "${tarball}")" || return 1
  grep -qxF "${manifest}" <<< "${entries}" || { log "$(basename "${tarball}") has no ${manifest}"; return 1; }
  while IFS=$'\t' read -r path sha url; do
    grep -q "^${path}/." <<< "${entries}" || { log "$(basename "${tarball}") has nothing under ${path}/ (submodule ${sha})"; return 1; }
    log "$(basename "${tarball}"): $(grep -c "^${path}/." <<< "${entries}") entries under ${path}/, submodule at ${sha}"
  done < <(tar -xzOf "${tarball}" "${manifest}")
}

# The commit a git archive (.tar.gz) was made from, as the cell reads it;
# nothing when it is not one. get-tar-commit-id stops reading after the
# header, so gzip writes to a process substitution, where SIGPIPE is harmless.
archive_commit() {
  git get-tar-commit-id < <(gzip -dc "$1" 2>/dev/null) || true
}

# --- summary --------------------------------------------------------------------

cost_usd() {
  local price="${HOURLY_PRICE_USD[$1]:-}"
  [[ -n "${price}" ]] || { echo "n/a"; return; }
  awk -v price="${price}" -v seconds="$2" 'BEGIN { printf "%.2f", price * seconds / 3600 }'
}

write_summary() {
  [[ -f "${LEDGER}" ]] || die "no ledger for round ${ROUND_ID}: nothing ran"
  local results="${STATE_DIR}/results" summary="${STATE_DIR}/summary.md"
  rm -rf "${results}"
  mkdir -p "${results}/${ROUND_ID}"
  gcloud_project storage rsync -r --exclude="${RESULTS_EXCLUDE_REGEX}" \
    "gs://$(round .bucket)/runs/${ROUND_ID}" "${results}/${ROUND_ID}" >/dev/null 2>&1 \
    || log "could not copy gs://$(round .bucket)/runs/${ROUND_ID}; the summary has no metrics"
  {
    echo "# Round ${ROUND_ID}"
    echo
    congestion_control_line "${results}/${ROUND_ID}"
    echo
    echo "$(round .machine_type), tests $(round '.tests | join(", ")'), lanes $(round '.lanes | join(", ")')."
    echo
    cell_table
    echo
    metrics_table "${results}/${ROUND_ID}"
    echo
    rate_check_section "${results}/${ROUND_ID}"
  } > "${summary}"
  cat "${summary}"
}

# What tags the round's results: the media build, the libmoq congestion
# control its BUILDINFO.md declares and the one its MoQ publishers logged
# (from the provenance of the succeeded attempts), the kernel's the round
# sets, and seed_base.
congestion_control_line() {
  local -a provenances=()
  mapfile -t provenances < <(succeeded_provenances "$1")
  echo "Media build $(round '.media_build_id // "none"') (libmoq congestion control: $(declared_libmoq_cc "${provenances[@]}"), observed: $(observed_libmoq_cc "${provenances[@]}")), kernel congestion control $(round '.kernel_congestion_control // "unset (kernel default)"')$(round 'if .network_offloads then ", network offloads \(.network_offloads)" else "" end'), seed_base $(round '.seed_base // "unset"')."
}

# succeeded_provenances RUNS -- the provenance.json of every succeeded attempt
# that has one.
succeeded_provenances() {
  local runs="$1" replica attempt provenance
  while IFS=$'\t' read -r replica attempt; do
    provenance="${runs}/${replica}/a${attempt}/provenance.json"
    [[ -f "${provenance}" ]] && echo "${provenance}"
  done < <(jq -r '.replicas | to_entries[] | .key as $r | .value.attempts[] | select(.outcome == "succeeded")
    | [$r, .attempt] | @tsv' "${LEDGER}")
}

# declared_libmoq_cc PROVENANCE... -- their builds.libmoq_congestion_control:
# the common value, "not declared" when it is null in all, "mixed" when they
# differ.
declared_libmoq_cc() {
  if [[ $# -eq 0 ]]; then
    echo "unknown, no provenance of a succeeded attempt"
    return
  fi
  jq -rs 'map(.builds | if type == "object" then .libmoq_congestion_control else null end) | unique
    | if length > 1 then "mixed" elif .[0] == null then "not declared" else .[0] end' "$@"
}

# observed_libmoq_cc PROVENANCE... -- what the publishers of their MoQ lanes
# logged (run.congestion_control_observed): "cubic in 6/6 MoQ lanes", one
# entry per set of values, "not logged" for lanes without the line; "not
# recorded" when no provenance has it, as cells before it did.
observed_libmoq_cc() {
  if [[ $# -eq 0 ]]; then
    echo "unknown"
    return
  fi
  jq -rs 'map(.run.congestion_control_observed | objects) as $observed
    | ($observed | map(.lanes[])) as $lanes
    | if ($observed | length) == 0 then "not recorded"
      elif ($lanes | length) == 0 then "no MoQ lanes"
      else $lanes | group_by(.publisher_values)
        | map({values: (.[0].publisher_values | if . == [] then "not logged" else join("+") end), lanes: length})
        | sort_by(-.lanes, .values) | map("\(.values) in \(.lanes)/\($lanes | length) MoQ lanes") | join(", ")
      end' "$@"
}

# One row per attempt: real duration from the apply that created the VM to
# its status.json (or to when the orchestrator saw it gone), and its cost.
cell_table() {
  local machine_type total_seconds=0 replica attempt zone started ended outcome reason seconds
  machine_type="$(round .machine_type)"
  echo "| Replica | Attempt | Zone | Outcome | Detail | Duration | Cost USD |"
  echo "|---|---|---|---|---|---|---|"
  while IFS=$'\t' read -r replica attempt zone started ended outcome reason; do
    if [[ "${started}" =~ ^[0-9]+$ && "${ended}" =~ ^[0-9]+$ ]]; then
      seconds=$((ended - started))
      total_seconds=$((total_seconds + seconds))
      printf '| %s | %s | %s | %s | %s | %dm%02ds | %s |\n' "${replica}" "${attempt}" "${zone}" "${outcome}" "${reason}" \
        $((seconds / 60)) $((seconds % 60)) "$(cost_usd "${machine_type}" "${seconds}")"
    else
      printf '| %s | %s | %s | %s | %s | - | - |\n' "${replica}" "${attempt}" "${zone}" "${outcome}" "${reason}"
    fi
  done < <(jq -r '.replicas | to_entries[] | .key as $r | .value.attempts[]
    | [$r, .attempt, .zone, (.started_at // "-"), (.ended_at // "-"), .outcome, (if .reason == "" then "-" else .reason end)]
    | map(tostring) | join("\t")' "${LEDGER}")
  echo
  echo "Total: $((total_seconds / 60)) min of ${machine_type}, about $(cost_usd "${machine_type}" "${total_seconds}") USD (real hours x on-demand price with disk and IP)."
}

# One row per test case, phase, lane and replica, from each report.json of a
# succeeded attempt.
metrics_table() {
  local runs="$1" replica attempt report
  echo "| Test | Phase | Lane | Replica | P50 ms | P95 ms | Frames lost |"
  echo "|---|---|---|---|---|---|---|"
  while IFS=$'\t' read -r replica attempt; do
    while read -r report; do
      jq -r --arg replica "${replica}" '.test_id as $test | .csv_dirs as $lanes | .phases[] | .label as $phase
        | .results | to_entries[] | select($lanes[.key] != null)
        | [$test, $phase, $lanes[.key], $replica,
           (.value.p50_latency_ms // "-"), (.value.p95_latency_ms // "-"), (.value.frames_lost // "-")]
        | map(tostring) | join("\t")' "${report}"
    done < <(find "${runs}/${replica}/a${attempt}/results" -name report.json 2>/dev/null | sort)
  done < <(jq -r '.replicas | to_entries[] | .key as $r | .value.attempts[] | select(.outcome == "succeeded")
    | [$r, .attempt] | @tsv' "${LEDGER}") | sort -t $'\t' -k1,1V -k3,3 -k4,4 -s | awk -F'\t' '{ printf "| %s | %s | %s | %s | %s | %s | %s |\n", $1, $2, $3, $4, $5, $6, $7 }'
}

# The send-rate check (rate-check), against the references
# RATE_REFERENCES names, on the succeeded attempts. It never fails the
# summary: its verdicts are in the table and in rate-check.json.
rate_check_section() {
  if [[ -z "${RATE_REFERENCES:-}" ]]; then
    echo "Send-rate check: skipped, RATE_REFERENCES is not set."
    return
  fi
  local code=0
  python3 -I "${SCRIPT_DIR}/rate-check" check --results "$1" --references "${RATE_REFERENCES}" \
    --ledger "${LEDGER}" --lanes "$(round '.lanes | join(",")')" --tests "$(round '.tests | join(",")')" \
    --json "${STATE_DIR}/rate-check.json" --report-only || code=$?
  [[ "${code}" -eq 0 ]] || echo "Send-rate check: rate-check exited ${code} on ${RATE_REFERENCES}; see the log."
}

main "$@"
