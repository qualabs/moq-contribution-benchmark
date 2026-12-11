#!/bin/bash
# Startup script of a benchmark cell: one VM runs the tests of its round end to
# end and then deletes itself. With mhv27-mode = media-build the same VM runs
# qualabs/moq-media-builds instead (see "media-build mode" below).
#
#   1. installs Docker Engine and Compose v2 at pinned versions;
#   2. checks that the kernel can run sch_htb and sch_netem and, when the
#      round asks for one, sets the kernel's TCP congestion control;
#   3. fetches the harness source tarball and the moq-media-builds ffmpeg
#      tarball (and its OBS packages, when an OBS profile is built) from GCS,
#      and verifies the commit; takes the libmoq commit sha BUILDINFO.md
#      records, which the receiver is built with, and the libmoq congestion
#      control BUILDINFO.md declares;
#      when the round pins CPUs,
#      checks that this host has them and writes the allocation into the
#      checkout (.env and publishers/encoding.env). With harness layout
#      r1-v1.2.0 (R1's harness, tag v1.2.0) there is no media build: the
#      tarball must carry the moq submodule instead;
#   4. builds the images of the configured compose profiles on this VM, the
#      MoQ receiver with the media build's libmoq (--build-arg), then
#      pulls the images the profiles take from a registry, so no lane pulls
#      one; with harness layout r1-v1.2.0, retags coturn/coturn:latest to the
#      digest R1_IMAGE_PINS names;
#   5. runs the orchestrator once per test suite of the round, in order, each
#      time on every lane (with the suite's --seed when the round sets one),
#      and requires results of every test and lane; when
#      asked, records the network interceptor's interface counters every
#      second and captures its publisher-side traffic, into each lane's results;
#      meanwhile it saves the log of every container that exits non-zero to
#      container-deaths/;
#   6. reads the congestion control libmoq logged in every MoQ lane's run.log
#      and compares the publishers' with the one BUILDINFO.md declares;
#      uploads the results, a provenance JSON, the CPU samples taken from the
#      build to the upload, the log and a status JSON to
#      gs://<bucket>/runs/<round_id>/<replica>/a<attempt>/;
#   7. deletes the VM, whatever the outcome (unless keep-vm-on-failure is set).
#
# Everything comes from instance metadata attributes (mhv27-*), so the script
# itself is static. CELL_ROOT, METADATA_URL, COMPUTE_API_URL, APT_ETC, PROC_STAT,
# CGROUP_ROOT, CPU_ONLINE, PROC_ROOT, PROC_SYS, NET_SAMPLE_SECONDS and
# QUEUE_SAMPLE_SECONDS can be overridden to run it outside GCE against stubbed
# commands and files (tests/dry-run.sh).

set -Eeuo pipefail

readonly CELL_ROOT="${CELL_ROOT:-/opt/mhv27}"
readonly METADATA_URL="${METADATA_URL:-http://metadata.google.internal/computeMetadata/v1}"
readonly APT_ETC="${APT_ETC:-/etc/apt}"
readonly COMPUTE_API_URL="${COMPUTE_API_URL:-https://compute.googleapis.com/compute/v1}"
readonly PROC_STAT="${PROC_STAT:-/proc/stat}"
readonly CGROUP_ROOT="${CGROUP_ROOT:-/sys/fs/cgroup}"
readonly CPU_ONLINE="${CPU_ONLINE:-/sys/devices/system/cpu/online}"
readonly PROC_ROOT="${PROC_ROOT:-/proc}"
readonly PROC_SYS="${PROC_SYS:-/proc/sys}"
readonly NET_SAMPLE_SECONDS="${NET_SAMPLE_SECONDS:-1}"
readonly QUEUE_SAMPLE_SECONDS="${QUEUE_SAMPLE_SECONDS:-0.25}"
readonly CHECKOUT_DIR="${CELL_ROOT}/moq-benchmark"
readonly STATE_DIR="${CELL_ROOT}/state"
readonly LOG_FILE="${CELL_ROOT}/cell.log"
readonly CPU_DIR="${STATE_DIR}/cpu"
readonly SELF_DELETE_ATTEMPTS=10
readonly SELF_DELETE_RETRY_SECONDS=30
readonly MEDIA_BUILD_DIR="${CELL_ROOT}/media-build"
readonly MEDIA_BUILDER_IMAGE="moq-media-builder"
# What a media build holds in media-builds/<media_build_id>/ and a benchmark
# cell takes from it: exactly one file per glob, the OBS packages only when an
# OBS profile is built. run-round.sh reads these three lines to check the
# bucket before a round, so they stay single-quoted literals.
readonly FFMPEG_TARBALL_GLOB='ffmpeg-*-linux-x86_64.tar.gz'
readonly OBS_PACKAGE_GLOBS='obs-studio-*.deb obs-moq-*.deb'
readonly BUILDINFO_NAME='BUILDINFO.md'
# The only Dockerfile of the harness that builds libmoq. run-round.sh reads
# this line, so it stays a single-quoted literal.
readonly RECEIVER_DOCKERFILE_PATH='subscribers/moq/Dockerfile'
# A full git commit ID, the only form of a libmoq ref that names one commit.
# run-round.sh reads this line, so it stays a single-quoted literal.
readonly COMMIT_SHA_PATTERN='^[0-9a-f]{40}$'
# docker's --cpuset-cpus syntax, as the harness's benchmark/cpuset.py reads it.
readonly CPUSET_PATTERN='^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$'
readonly CPUSET_VARIABLES=(PUBLISHER_CPUSET SUBSCRIBER_CPUSET HOUSEKEEPING_CPUSET)
readonly R1_LAYOUT="r1-v1.2.0"
# What run-round.sh upload-source adds to the tarball of a harness with
# submodules: one line per submodule, <path> <tab> <commit> <tab> <url>.
# run-round.sh reads this line, so it stays a single-quoted literal.
readonly SUBMODULES_MANIFEST='.mhv27-submodules.tsv'
# The moq-gst images of v1.2.0 build from these (publishers/moq/moq-gstreamer/
# Dockerfile and subscribers/moq/moq-gstreamer/Dockerfile, COPY moq/ moq/).
readonly R1_REQUIRED_FILES=(moq/Cargo.toml moq/Cargo.lock)
# The harness's router between publisher-net (10.0.1.0/24) and server-net
# (10.0.2.0/24), and what the interceptor monitor writes into each lane's
# results directory.
readonly INTERCEPTOR_CONTAINER="network-interceptor"
readonly INTERFACE_RATE_FILE="interceptor-net.csv"
readonly PCAP_FILE="interceptor-publisher-net.pcap"
readonly QUEUE_FILE="interceptor-qdisc.jsonl"
# The death watcher's output: one log per container that exited non-zero and
# an index of them, uploaded as the run's container-deaths/.
readonly DEATHS_DIR="${STATE_DIR}/container-deaths"
readonly DEATHS_INDEX="${DEATHS_DIR}/deaths.csv"
# What libmoq prints on stderr at every connect since qualabs/moq5#9, and
# where the cell keeps what it read of it from the lanes' run.log.
readonly CC_LOG_MARKER="MOQ_CC congestion_control="
readonly CC_OBSERVED_FILE="${STATE_DIR}/congestion-control-observed.json"
# Images R1's compose takes by tag, pinned by digest in layout r1-v1.2.0. The
# coturn that R1 itself ran is unknown: v1.2.0 says coturn/coturn:latest. This
# is coturn 4.15.0, the :latest of 2026-07-22 to 2026-07-30 (Docker Hub
# tag_last_pushed), the week before R1's report v1.2 (2026-07-30). Since 4.18.0
# turnserver rejects R1's --no-dtls (coturn/coturn#2079) and exits 255; up to
# 4.16.0 --no-dtls still turns DTLS off, as in R1. The orchestrator of v1.2.0 runs compose with
# -f docker-compose.yml, so it reads no override file; the pin is a local tag,
# which compose up uses without pulling.
declare -rA R1_IMAGE_PINS=(
  [coturn/coturn:latest]="coturn/coturn@sha256:0feee4fc1f45c7c053c8fee3e1ab941b1a1b9a0429bc01e18126735410770bfd"
)

current_stage="init"
current_test=""
cpu_sampler_pid=""
net_monitor_pid=""
queue_monitor_pid=""
death_watcher_pid=""
declare -A cpu_container_names=()
# The --build-arg options compose build passes so that the MoQ receiver builds
# the media build's libmoq; empty in layout r1-v1.2.0 and when waived.
LIBMOQ_BUILD_ARGS=()

log() {
  printf '%s [cell] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

fail() {
  log "ERROR: $*"
  exit 1
}

metadata() {
  curl -fsS -H "Metadata-Flavor: Google" "${METADATA_URL}/$1"
}

attribute() {
  metadata "instance/attributes/$1"
}

stamp() {
  date -u +%Y-%m-%dT%H:%M:%SZ > "${STATE_DIR}/$1.at"
}

enter_stage() {
  current_stage="$1"
  log "stage: ${current_stage}"
  stamp "${current_stage}-start"
}

load_config() {
  MODE="$(attribute mhv27-mode)"
  RUN_PREFIX="$(attribute mhv27-run-prefix)"
  SOURCE_URI="$(attribute mhv27-source-uri)"
  HARNESS_COMMIT="$(attribute mhv27-harness-commit)"
  HARNESS_LAYOUT="$(attribute mhv27-harness-layout 2>/dev/null || echo current)"
  MEDIA_BUILD_URI="$(attribute mhv27-media-build-uri)"
  ROUND_ID="$(attribute mhv27-round-id)"
  REPLICA="$(attribute mhv27-replica)"
  ATTEMPT="$(attribute mhv27-attempt)"
  TESTS="$(attribute mhv27-tests)"
  LANES="$(attribute mhv27-lanes)"
  COMPOSE_PROFILES_CSV="$(attribute mhv27-compose-profiles)"
  DOCKER_VERSION="$(attribute mhv27-docker-version)"
  COMPOSE_VERSION="$(attribute mhv27-compose-version)"
  KEEP_VM_ON_FAILURE="$(attribute mhv27-keep-vm-on-failure)"
  CPU_SAMPLE_SECONDS="$(attribute mhv27-cpu-sample-seconds)"
  ALLOW_MISSING_BUILDINFO="$(attribute mhv27-allow-missing-buildinfo 2>/dev/null || echo false)"
  BUILDINFO_WAIVER="$(attribute mhv27-buildinfo-waiver 2>/dev/null || true)"
  PUBLISHER_CPUSET="$(attribute mhv27-publisher-cpuset 2>/dev/null || true)"
  SUBSCRIBER_CPUSET="$(attribute mhv27-subscriber-cpuset 2>/dev/null || true)"
  HOUSEKEEPING_CPUSET="$(attribute mhv27-housekeeping-cpuset 2>/dev/null || true)"
  VIDEO_X264_THREADS="$(attribute mhv27-video-x264-threads 2>/dev/null || true)"
  MEASURE_INTERFACE_RATE="$(attribute mhv27-measure-interface-rate 2>/dev/null || echo false)"
  CAPTURE_PCAP="$(attribute mhv27-capture-pcap 2>/dev/null || echo false)"
  MEASURE_QUEUE_BACKLOG="$(attribute mhv27-measure-queue-backlog 2>/dev/null || echo false)"
  PCAP_SNAPLEN="$(attribute mhv27-pcap-snaplen 2>/dev/null || echo 128)"
  KERNEL_CC="$(attribute mhv27-kernel-cc 2>/dev/null || true)"
  SEED_BASE="$(attribute mhv27-seed-base 2>/dev/null || true)"
  SUITE_SEEDS="$(attribute mhv27-suite-seeds 2>/dev/null || true)"
  NETWORK_OFFLOADS="$(attribute mhv27-network-offloads 2>/dev/null || true)"
  MEDIA_DUMP_REQUESTED="$(attribute mhv27-media-dump 2>/dev/null || echo false)"
  MOQ_BINLOG_REQUESTED="$(attribute mhv27-moq-binlog 2>/dev/null || echo false)"
  MOQ_QUIC_STATS_REQUESTED="$(attribute mhv27-moq-quic-stats 2>/dev/null || echo false)"
  FFMPEG_READRATE_CATCHUP_REQUESTED="$(attribute mhv27-ffmpeg-readrate-catchup 2>/dev/null || true)"
  INSTANCE_NAME="$(metadata instance/name)"
  INSTANCE_ZONE="$(metadata instance/zone)"
  INSTANCE_ZONE="${INSTANCE_ZONE##*/}"
  PROJECT_ID="$(metadata project/project-id)"
  if [[ "${MODE}" == "media-build" ]]; then
    SOURCES_PREFIX="$(attribute mhv27-sources-prefix)"
    BUILDER_COMMIT="$(attribute mhv27-builder-commit)"
    X264_COMMIT="$(attribute mhv27-x264-commit)"
    FFMPEG_COMMIT="$(attribute mhv27-ffmpeg-commit)"
    LIBMOQ_COMMIT="$(attribute mhv27-libmoq-commit)"
    MEDIA_BUILD_COMPONENTS="$(attribute mhv27-media-build-components)"
    MEDIA_BUILD_CC="$(attribute mhv27-media-build-cc 2>/dev/null || true)"
  fi
}

run_already_finished() {
  gcloud storage ls "${RUN_PREFIX}/status.json" >/dev/null 2>&1
}

install_packages() {
  enter_stage install
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get install -yq ca-certificates curl jq git
  [[ "${CAPTURE_PCAP}" != "true" ]] || apt-get install -yq tcpdump
  install -m 0755 -d "${APT_ETC}/keyrings"
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o "${APT_ETC}/keyrings/docker.asc"
  chmod a+r "${APT_ETC}/keyrings/docker.asc"
  local codename
  codename="$(. /etc/os-release && echo "${VERSION_CODENAME}")"
  echo "deb [arch=amd64 signed-by=${APT_ETC}/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${codename} stable" \
    > "${APT_ETC}/sources.list.d/docker.list"
  apt-get update -q
  apt-get install -yq \
    "docker-ce=${DOCKER_VERSION}" \
    "docker-ce-cli=${DOCKER_VERSION}" \
    containerd.io docker-buildx-plugin \
    "docker-compose-plugin=${COMPOSE_VERSION}"
  apt-mark hold docker-ce docker-ce-cli docker-compose-plugin
  systemctl enable --now docker
  docker version
  docker compose version
}

ensure_qdiscs() {
  enter_stage qdiscs
  if ! modprobe sch_netem || ! modprobe sch_htb; then
    log "sch_netem or sch_htb not in the base modules; installing linux-modules-extra"
    apt-get install -yq "linux-modules-extra-$(uname -r)"
    modprobe sch_netem
    modprobe sch_htb
  fi
  tc qdisc add dev lo root netem delay 1ms
  tc qdisc del dev lo root
  tc qdisc add dev lo root handle 1: htb default 10
  tc qdisc del dev lo root
  log "sch_netem and sch_htb work on $(uname -r)"
}

# --- kernel TCP congestion control ----------------------------------------------
#
# Only TCP traffic uses it, that is, the RTMP publishers': MoQ, SRT and WebRTC
# run over UDP. net.ipv4.tcp_congestion_control is per network namespace
# since Linux 4.15, and a new namespace starts with the initial namespace's
# value (tcp_sk_init in net/ipv4/tcp_ipv4.c), so what is set here, before the
# first container exists, is what every container of the round starts with.
# It also goes into tcp_allowed_congestion_control, which a namespace other
# than the initial one needs to pick it itself (net/ipv4/tcp_cong.c). The
# host's read-back must say it here, and a container's namespace must say it
# too once the images exist (congestion-probe), or the cell fails before any
# lane runs.

readonly KERNEL_CONGESTION_CONTROLS='cubic bbr'

kernel_cc_requested() {
  [[ -n "${KERNEL_CC}" ]]
}

# tcp_sysctl NAME -- net.ipv4.NAME as the kernel reads it back.
tcp_sysctl() {
  cat "${PROC_SYS}/net/ipv4/$1"
}

# has_word LIST WORD -- WORD is one of the space-separated words of LIST.
has_word() {
  [[ " $1 " == *" $2 "* ]]
}

configure_kernel_cc() {
  if ! kernel_cc_requested; then
    log "kernel TCP congestion control: left as is, $(tcp_sysctl tcp_congestion_control) (available: $(tcp_sysctl tcp_available_congestion_control))"
    return 0
  fi
  enter_stage congestion-control
  has_word "${KERNEL_CONGESTION_CONTROLS}" "${KERNEL_CC}" \
    || fail "kernel TCP congestion control '${KERNEL_CC}' is none of ${KERNEL_CONGESTION_CONTROLS}"
  if ! has_word "$(tcp_sysctl tcp_available_congestion_control)" "${KERNEL_CC}"; then
    if ! modprobe "tcp_${KERNEL_CC}"; then
      log "tcp_${KERNEL_CC} not in the base modules; installing linux-modules-extra"
      apt-get install -yq "linux-modules-extra-$(uname -r)"
      modprobe "tcp_${KERNEL_CC}"
    fi
    has_word "$(tcp_sysctl tcp_available_congestion_control)" "${KERNEL_CC}" \
      || fail "tcp_${KERNEL_CC} loaded, but tcp_available_congestion_control is '$(tcp_sysctl tcp_available_congestion_control)'"
  fi
  sysctl -w "net.ipv4.tcp_congestion_control=${KERNEL_CC}"
  local allowed
  allowed="$(tcp_sysctl tcp_allowed_congestion_control)"
  has_word "${allowed}" "${KERNEL_CC}" || sysctl -w "net.ipv4.tcp_allowed_congestion_control=${allowed} ${KERNEL_CC}"
  [[ "$(tcp_sysctl tcp_congestion_control)" == "${KERNEL_CC}" ]] \
    || fail "net.ipv4.tcp_congestion_control reads '$(tcp_sysctl tcp_congestion_control)' after setting it to ${KERNEL_CC}"
  has_word "$(tcp_sysctl tcp_allowed_congestion_control)" "${KERNEL_CC}" \
    || fail "net.ipv4.tcp_allowed_congestion_control reads '$(tcp_sysctl tcp_allowed_congestion_control)', without ${KERNEL_CC}"
  log "kernel TCP congestion control: ${KERNEL_CC} on the host (allowed: $(tcp_sysctl tcp_allowed_congestion_control))"
}

# A container's own network namespace, made by the same docker as the
# publishers', reads the value back: the benchmark image, which every round
# builds, runs cat once instead of the orchestrator.
require_container_kernel_cc() {
  kernel_cc_requested || return 0
  enter_stage congestion-probe
  CONTAINER_CC="$(cd "${CHECKOUT_DIR}" && compose --profile benchmark run --rm -T --no-deps --entrypoint cat benchmark \
    /proc/sys/net/ipv4/tcp_congestion_control)"
  CONTAINER_CC="${CONTAINER_CC//[$'\r\n']/}"
  [[ "${CONTAINER_CC}" == "${KERNEL_CC}" ]] \
    || fail "a container's network namespace has tcp_congestion_control '${CONTAINER_CC}', not ${KERNEL_CC}: the publishers would not run it"
  log "kernel TCP congestion control: ${CONTAINER_CC} in a container's network namespace"
}

# The provenance's run.kernel_congestion_control: what the round asked for and
# what the kernel reads back now, on the host and, when probed, in a container.
kernel_cc_json() {
  jq -n --arg requested "${KERNEL_CC}" --arg container "${CONTAINER_CC:-}" \
    --arg host "$(tcp_sysctl tcp_congestion_control 2>/dev/null || echo unknown)" \
    --arg available "$(tcp_sysctl tcp_available_congestion_control 2>/dev/null || echo unknown)" \
    --arg allowed "$(tcp_sysctl tcp_allowed_congestion_control 2>/dev/null || echo unknown)" \
    '{requested: (if $requested == "" then null else $requested end), host: $host,
      container: (if $container == "" then null else $container end), available: $available, allowed: $allowed,
      applies_to: "TCP lanes only (RTMP)"}'
}

fetch_source() {
  enter_stage source
  local tarball="${STATE_DIR}/source.tar.gz"
  gcloud storage cp "${SOURCE_URI}" "${tarball}"
  require_archive_commit "${tarball}" "${HARNESS_COMMIT}"
  rm -rf "${CHECKOUT_DIR}"
  mkdir -p "${CHECKOUT_DIR}"
  tar -xzf "${tarball}" -C "${CHECKOUT_DIR}"
  if r1_layout; then
    require_submodules
  fi
  require_suite_seeds
}

# --- netem seeds -----------------------------------------------------------------
#
# With seed_base, Terraform derives one seed per replica and suite
# and the metadata carries this replica's as "<suite>=<seed>,...". Each suite
# runs with --seed <its seed>, which the orchestrator's runner takes since #80
# (benchmark/seeding.py) and records in report.md and report.json. A seed that
# was asked for and cannot be passed fails the cell at stage source, before
# anything is built: a run that drew its own seed would not pair with the other
# round's.

seeded() {
  [[ -n "${SUITE_SEEDS}" ]]
}

require_suite_seeds() {
  seeded || { log "netem seeds: none passed (each suite takes its own)"; return 0; }
  ! r1_layout || fail "harness layout ${HARNESS_LAYOUT} has no --seed, but the metadata carries suite seeds"
  grep -qF -- '"--seed"' "${CHECKOUT_DIR}/benchmark/runner.py" \
    || fail "the round sets seed_base, but benchmark/runner.py at ${HARNESS_COMMIT} takes no --seed: use a harness with #80"
  [[ "${SUITE_SEEDS}" =~ ^[1-9][0-9]?=[0-9]+(,[1-9][0-9]?=[0-9]+)*$ ]] || fail "malformed suite seeds '${SUITE_SEEDS}'"
  local test_id
  for test_id in ${TESTS//,/ }; do
    [[ -n "$(suite_seed "${test_id}")" ]] || fail "suite seeds '${SUITE_SEEDS}' have none for test ${test_id}"
  done
  log "netem seeds (seed_base ${SEED_BASE}): ${SUITE_SEEDS}"
}

# suite_seed TEST -- the seed of that suite, or nothing.
suite_seed() {
  local entry
  for entry in ${SUITE_SEEDS//,/ }; do
    [[ "${entry%%=*}" == "$1" ]] && { echo "${entry#*=}"; return 0; }
  done
  return 0
}

r1_layout() {
  [[ "${HARNESS_LAYOUT}" == "${R1_LAYOUT}" ]]
}

# A plain git archive leaves each submodule an empty directory and carries the
# same commit ID as one with the submodules, so the commit check above cannot
# tell them apart: the files the build needs and the manifest can.
require_submodules() {
  local file path commit url
  for file in "${R1_REQUIRED_FILES[@]}"; do
    [[ -f "${CHECKOUT_DIR}/${file}" ]] \
      || fail "harness layout ${HARNESS_LAYOUT} needs ${file}, which $(basename "${SOURCE_URI}") lacks: it is not an upload-source tarball with the submodules"
  done
  [[ -f "${CHECKOUT_DIR}/${SUBMODULES_MANIFEST}" ]] \
    || fail "$(basename "${SOURCE_URI}") has no ${SUBMODULES_MANIFEST}, so its submodule commits are unknown"
  while IFS=$'\t' read -r path commit url; do
    [[ -n "$(ls -A "${CHECKOUT_DIR}/${path}" 2>/dev/null)" ]] || fail "submodule ${path} (${commit}) is empty in the source tarball"
    log "submodule ${path} at ${commit} (${url})"
  done < "${CHECKOUT_DIR}/${SUBMODULES_MANIFEST}"
}

# The provenance's code.submodules: [{path, commit, url}], [] without any.
submodules_json() {
  local manifest="${CHECKOUT_DIR}/${SUBMODULES_MANIFEST}"
  [[ -f "${manifest}" ]] || { echo '[]'; return; }
  jq -R 'split("\t") | {path: .[0], commit: .[1], url: .[2]}' "${manifest}" | jq -s .
}

# require_archive_commit TARBALL COMMIT — the tarball is a git archive of COMMIT.
require_archive_commit() {
  local archived_commit
  # get-tar-commit-id stops reading after the header; a pipe would SIGPIPE gzip.
  archived_commit="$(git get-tar-commit-id < <(gzip -dc "$1"))"
  [[ "${archived_commit}" == "$2" ]] \
    || fail "$(basename "$1") is ${archived_commit:-not a git archive}, expected $2"
}

fetch_media_build() {
  enter_stage media-build
  local media_dir="${STATE_DIR}/media-build"
  rm -rf "${media_dir}"
  mkdir -p "${media_dir}"
  require_media_build_not_failed
  gcloud storage cp "${MEDIA_BUILD_URI}/${FFMPEG_TARBALL_GLOB}" "${media_dir}/"

  local tarballs
  tarballs="$(find "${media_dir}" -maxdepth 1 -name "${FFMPEG_TARBALL_GLOB}" | wc -l)"
  [[ "${tarballs}" -eq 1 ]] || fail "expected exactly one ffmpeg tarball in ${MEDIA_BUILD_URI}, found ${tarballs}"

  require_receiver_libmoq_arg
  if gcloud storage ls "${MEDIA_BUILD_URI}/${BUILDINFO_NAME}" >/dev/null 2>&1; then
    gcloud storage cp "${MEDIA_BUILD_URI}/${BUILDINFO_NAME}" "${media_dir}/"
    BUILDINFO_STATE=present
    receiver_libmoq_from_buildinfo "${media_dir}/${BUILDINFO_NAME}"
    LIBMOQ_CC="$(buildinfo_congestion_control "${media_dir}/${BUILDINFO_NAME}")"
  elif [[ "${ALLOW_MISSING_BUILDINFO}" == "true" ]]; then
    log "WARNING: ${MEDIA_BUILD_URI} has no ${BUILDINFO_NAME}; libmoq is NOT verified (waiver: ${BUILDINFO_WAIVER})"
    BUILDINFO_STATE=missing
    LIBMOQ_VERIFIED=false
    LIBMOQ_CHECK="waived: no ${BUILDINFO_NAME}"
  else
    fail "${MEDIA_BUILD_URI} has no ${BUILDINFO_NAME}, so which libmoq the receiver must build is unknown"
  fi
  compare_congestion_controls
  cp "${media_dir}"/${FFMPEG_TARBALL_GLOB} "${CHECKOUT_DIR}/publishers/ffmpeg/dist/"

  if builds_obs; then
    fetch_obs_packages "${media_dir}"
  fi
}

# Every *-obs profile builds publishers/obs/Dockerfile, which installs exactly
# one obs-studio and one obs-moq package from publishers/obs/dist/.
builds_obs() {
  [[ ",${COMPOSE_PROFILES_CSV}," == *-obs,* ]]
}

fetch_obs_packages() {
  local media_dir="$1" packages package count
  read -ra packages <<< "${OBS_PACKAGE_GLOBS}"
  for package in "${packages[@]}"; do
    gcloud storage cp "${MEDIA_BUILD_URI}/${package}" "${media_dir}/" \
      || fail "an OBS profile is requested but ${MEDIA_BUILD_URI} has no ${package}"
    count="$(find "${media_dir}" -maxdepth 1 -name "${package}" | wc -l)"
    [[ "${count}" -eq 1 ]] || fail "expected exactly one ${package} in ${MEDIA_BUILD_URI}, found ${count}"
    cp "${media_dir}"/${package} "${CHECKOUT_DIR}/publishers/obs/dist/"
  done
  log "OBS packages: $(cd "${media_dir}" && ls ${OBS_PACKAGE_GLOBS} | paste -sd ' ' -)"
}

# A build uploaded by hand has no status.json; one made by a media-build VM
# has, and a failed one may have left part of its output behind.
require_media_build_not_failed() {
  local status
  status="$(gcloud storage cat "${MEDIA_BUILD_URI}/status.json" 2>/dev/null)" || return 0
  jq -e '.outcome == "succeeded"' <<< "${status}" >/dev/null \
    || fail "${MEDIA_BUILD_URI}/status.json does not say succeeded: ${status}"
}

# buildinfo_commit BUILDINFO COMPONENT — the Commit column of that row.
buildinfo_commit() {
  awk -F'|' -v component="$2" '{ gsub(/ /, "", $2) } $2 == component { gsub(/ /, "", $5); print $5 }' "$1"
}

# buildinfo_repository BUILDINFO COMPONENT -- the Repository column of that row.
buildinfo_repository() {
  awk -F'|' -v component="$2" '{ gsub(/ /, "", $2) } $2 == component { gsub(/ /, "", $3); print $3 }' "$1"
}

# buildinfo_congestion_control BUILDINFO -- the congestion control the build
# declares for libmoq's service tier, lowercased, from a line such as
# "Congestion control (libmoq service tier, build-time): cubic." or, since the
# builds of 2026-10-30 19:41, "QUIC congestion control: cubic."; nothing when
# BUILDINFO.md has no such line, as builds before 2026-10-30.
buildinfo_congestion_control() {
  sed -nE 's/^[[:space:]*_]*(quic )?congestion control( *\([^)]*\))?[[:space:]*_]*:[[:space:]*_`]*([a-z0-9_-]+).*/\3/Ip' "$1" \
    | head -n 1 | tr '[:upper:]' '[:lower:]'
}

# The libmoq congestion control the build declares and the kernel's the round
# sets are separate knobs (QUIC lanes and TCP lanes), but a round normally
# sets both alike (round A cubic/cubic, round B bbr/bbr). A difference is
# logged and recorded, never a failure.
compare_congestion_controls() {
  if [[ -z "${LIBMOQ_CC:-}" || -z "${KERNEL_CC}" ]]; then
    CC_CONSISTENCY="not compared: $([[ -z "${LIBMOQ_CC:-}" ]] && echo "the media build declares no libmoq congestion control" || echo "the round sets no kernel congestion control")"
  elif [[ "${LIBMOQ_CC}" == "${KERNEL_CC}" ]]; then
    CC_CONSISTENCY="matched"
  else
    CC_CONSISTENCY="mismatch"
    log "WARNING: the media build declares libmoq congestion control ${LIBMOQ_CC}, the round sets the kernel's to ${KERNEL_CC}; going on, they are independent"
  fi
  log "congestion control: libmoq ${LIBMOQ_CC:-not declared} (media build), kernel ${KERNEL_CC:-left as is} (round): ${CC_CONSISTENCY}"
}

# dockerfile_arg_default NAME -- the default the receiver's Dockerfile gives
# ARG NAME, as written; nothing when it gives none.
dockerfile_arg_default() {
  sed -n "s/^ARG $1=//p" "${CHECKOUT_DIR}/${RECEIVER_DOCKERFILE_PATH}"
}

# dockerfile_declares_arg NAME -- the receiver's Dockerfile has ARG NAME.
dockerfile_declares_arg() {
  grep -qE "^ARG $1(=|[[:space:]]*$)" "${CHECKOUT_DIR}/${RECEIVER_DOCKERFILE_PATH}"
}

# The ffmpeg tarball was built against the libmoq row of BUILDINFO.md; the
# receiver builds libmoq from source, at whatever ref its Dockerfile's
# LIBMOQ_COMMIT names. So that both ends speak the same drafts, the cell passes
# BUILDINFO.md's commit sha as --build-arg LIBMOQ_COMMIT. The Dockerfile's
# default may then be a branch (main's "benchmark-system" since #81): it is
# recorded, not used. A Dockerfile without ARG LIBMOQ_COMMIT would ignore the
# build-arg and build its own libmoq, so the cell refuses it.
require_receiver_libmoq_arg() {
  LIBMOQ_DOCKERFILE_DEFAULT="$(dockerfile_arg_default LIBMOQ_COMMIT)"
  LIBMOQ_REPO="$(dockerfile_arg_default LIBMOQ_REPO)"
  dockerfile_declares_arg LIBMOQ_COMMIT \
    || fail "${RECEIVER_DOCKERFILE_PATH} declares no ARG LIBMOQ_COMMIT, so the receiver would ignore --build-arg LIBMOQ_COMMIT and build a libmoq other than the media build's"
  log "libmoq: ${RECEIVER_DOCKERFILE_PATH} defaults LIBMOQ_COMMIT to '${LIBMOQ_DOCKERFILE_DEFAULT}'"
}

# receiver_libmoq_from_buildinfo BUILDINFO -- sets LIBMOQ_BUILD_ARGS to build
# the receiver with the libmoq commit sha BUILDINFO.md records and, when its
# Repository is owner/repo or an https URL and the Dockerfile takes
# LIBMOQ_REPO, that repository. A Commit that is not a full sha (a branch or
# a tag) names whatever it points at when the image is built, so it fails
# unless the round waives the libmoq check: the receiver then builds the
# Dockerfile's default and libmoq is recorded as not verified.
receiver_libmoq_from_buildinfo() {
  local buildinfo="$1" built_with repository
  built_with="$(buildinfo_commit "${buildinfo}" libmoq)"
  if ! [[ "${built_with}" =~ ${COMMIT_SHA_PATTERN} ]]; then
    [[ "${ALLOW_MISSING_BUILDINFO}" == "true" ]] \
      || fail "BUILDINFO.md's libmoq row has '${built_with}', not a 40-hex commit sha, so which libmoq the receiver must build is unknown: rebuild the media build, or waive the libmoq check (allow_missing_buildinfo with a buildinfo_waiver)"
    log "WARNING: BUILDINFO.md's libmoq row has '${built_with}', not a commit sha; the receiver builds the Dockerfile's '${LIBMOQ_DOCKERFILE_DEFAULT}' and libmoq is NOT verified (waiver: ${BUILDINFO_WAIVER})"
    LIBMOQ_VERIFIED=false
    LIBMOQ_CHECK="waived: BUILDINFO.md's libmoq commit is not a sha"
    return 0
  fi
  LIBMOQ_RECEIVER="${built_with}"
  LIBMOQ_BUILD_ARGS=(--build-arg "LIBMOQ_COMMIT=${LIBMOQ_RECEIVER}")
  repository="$(buildinfo_repository "${buildinfo}" libmoq)"
  if [[ "${repository}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    repository="https://github.com/${repository}"
  fi
  if [[ "${repository}" == https://* ]] && dockerfile_declares_arg LIBMOQ_REPO; then
    LIBMOQ_REPO="${repository}"
    LIBMOQ_BUILD_ARGS+=(--build-arg "LIBMOQ_REPO=${LIBMOQ_REPO}")
  else
    log "libmoq: BUILDINFO.md's libmoq repository '${repository}' is not passed; the receiver fetches from its Dockerfile's '${LIBMOQ_REPO}'"
  fi
  LIBMOQ_VERIFIED=true
  LIBMOQ_CHECK="receiver built with the media build's libmoq"
  log "libmoq: the receiver is built with ${LIBMOQ_RECEIVER} from ${LIBMOQ_REPO}, BUILDINFO.md's (${RECEIVER_DOCKERFILE_PATH} defaults to '${LIBMOQ_DOCKERFILE_DEFAULT}')"
}

# CPU sampler: every CPU_SAMPLE_SECONDS it appends the raw cpu lines of
# /proc/stat (user nice system idle iowait irq softirq steal, in USER_HZ ticks)
# to host.csv and each Docker container's cgroup v2 usage_usec to
# containers.csv. Rates are computed offline from consecutive rows. It uses
# builtins only, apart from one docker inspect per new container, so that its
# own load stays negligible next to what it measures.
start_cpu_sampler() {
  [[ "${CPU_SAMPLE_SECONDS}" != "0" ]] || { log "CPU sampler off"; return 0; }
  mkdir -p "${CPU_DIR}"
  echo "ts_us,cpu,user,nice,system,idle,iowait,irq,softirq,steal" > "${CPU_DIR}/host.csv"
  echo "ts_us,container,usage_usec" > "${CPU_DIR}/containers.csv"
  # The first sample is taken here, so every run has one from the build start.
  take_cpu_sample
  cpu_sampler_loop &
  cpu_sampler_pid=$!
  log "CPU sampler started (pid ${cpu_sampler_pid}, every ${CPU_SAMPLE_SECONDS} s)"
}

cpu_sampler_loop() {
  trap - EXIT
  # TERM waits for the command in progress, so no row is cut in half.
  trap 'exit 0' TERM
  set +e
  while true; do
    sleep "${CPU_SAMPLE_SECONDS}"
    take_cpu_sample
  done
}

take_cpu_sample() {
  local ts key value user nice system idle iowait irq softirq steal rest scope id usage
  ts="${EPOCHREALTIME/./}"
  while read -r key user nice system idle iowait irq softirq steal rest; do
    [[ "${key}" == cpu* ]] || continue
    echo "${ts},${key},${user},${nice},${system},${idle},${iowait},${irq},${softirq},${steal}"
  done < "${PROC_STAT}" >> "${CPU_DIR}/host.csv"
  for scope in "${CGROUP_ROOT}"/system.slice/docker-*.scope; do
    [[ -r "${scope}/cpu.stat" ]] || continue
    id="${scope##*/docker-}"
    id="${id%.scope}"
    [[ -n "${cpu_container_names[${id}]:-}" ]] || cpu_container_names[${id}]="$(container_name "${id}")"
    usage=""
    while read -r key value; do
      [[ "${key}" == usage_usec ]] && usage="${value}"
    done < "${scope}/cpu.stat"
    echo "${ts},${cpu_container_names[${id}]},${usage}"
  done >> "${CPU_DIR}/containers.csv"
}

# The compose service's container name, or the short ID if it is already gone.
container_name() {
  local name
  name="$(docker inspect -f '{{.Name}}' "$1" 2>/dev/null)"
  name="${name#/}"
  echo "${name:-${1:0:12}}"
}

stop_cpu_sampler() {
  [[ -n "${cpu_sampler_pid}" ]] || return 0
  kill "${cpu_sampler_pid}" 2>/dev/null || true
  wait "${cpu_sampler_pid}" 2>/dev/null || true
  cpu_sampler_pid=""
  log "CPU sampler stopped: $(cpu_rows host) host rows, $(cpu_rows containers) container rows"
  # No container rows means the sampler found no Docker cgroup, not that the
  # containers used no CPU.
  [[ "$(cpu_rows containers)" -gt 0 ]] || log "WARNING: no container CPU samples under ${CGROUP_ROOT}/system.slice"
}

# Data rows of one of the sampler's CSVs; 0 if it does not exist.
cpu_rows() {
  local file="${CPU_DIR}/$1.csv"
  if [[ -f "${file}" ]]; then echo $(($(wc -l < "${file}") - 1)); else echo 0; fi
}

# Which logical CPUs share a physical core, as the guest sees it: "0-1 2-3 ..."
# with SMT on, "0 1 2 ..." with one thread per core.
thread_siblings() {
  local file
  for file in /sys/devices/system/cpu/cpu[0-9]*/topology/thread_siblings_list; do
    [[ -r "${file}" ]] && cat "${file}"
  done | sort -un | paste -sd ' ' -
}

# --- CPU pinning ---------------------------------------------------------------
#
# The cpusets go into the checkout's .env. compose reads it from the project
# directory for the `compose run` below, which starts the orchestrator, and
# the benchmark service hands the three variables on, through its
# environment, to the compose the orchestrator runs inside its container. The
# x264 thread count goes into publishers/encoding.env, which every publisher
# sources and the orchestrator's preflight reads. A CPU id this host does not
# have would only fail at container start, reading as an unrelated error, so
# it fails here, before anything is built.

cpu_pinning_requested() {
  [[ -n "${PUBLISHER_CPUSET}${SUBSCRIBER_CPUSET}${HOUSEKEEPING_CPUSET}${VIDEO_X264_THREADS}" ]]
}

configure_cpu_pinning() {
  cpu_pinning_requested || { log "CPU pinning: off"; return 0; }
  enter_stage pinning
  ! r1_layout || fail "harness layout ${HARNESS_LAYOUT} has no CPU pinning, but the metadata asks for it"
  require_valid_pinning
  require_online_cpus
  write_cpuset_env
  write_encoder_threads
  log "CPU pinning: publisher ${PUBLISHER_CPUSET}, subscriber ${SUBSCRIBER_CPUSET}, housekeeping ${HOUSEKEEPING_CPUSET}, x264 threads ${VIDEO_X264_THREADS}"
}

# Terraform validates the round file; this guards the metadata as it arrived,
# since the values end up in a sed expression and in .env.
require_valid_pinning() {
  local name
  for name in "${CPUSET_VARIABLES[@]}"; do
    [[ "${!name}" =~ ${CPUSET_PATTERN} ]] || fail "CPU pinning is all or none, in --cpuset-cpus syntax: ${name}='${!name}'"
  done
  [[ "${VIDEO_X264_THREADS}" =~ ^[1-9][0-9]*$ ]] \
    || fail "CPU pinning needs a whole VIDEO_X264_THREADS of at least 1, got '${VIDEO_X264_THREADS}'"
}

require_online_cpus() {
  local online name cpu
  online=" $(expand_cpu_list "$(cat "${CPU_ONLINE}")" | paste -sd ' ' -) "
  for name in "${CPUSET_VARIABLES[@]}"; do
    for cpu in $(expand_cpu_list "${!name}"); do
      [[ "${online}" == *" ${cpu} "* ]] \
        || fail "${name}=${!name} names CPU ${cpu}, but this host's online CPUs are $(cat "${CPU_ONLINE}") (nproc $(nproc))"
    done
  done
  log "CPU pinning: every CPU id named is online ($(cat "${CPU_ONLINE}"))"
}

# expand_cpu_list "0,2-4" prints 0, 2, 3 and 4, one per line.
expand_cpu_list() {
  local parts part
  IFS=, read -ra parts <<< "$1"
  for part in "${parts[@]}"; do
    if [[ "${part}" == *-* ]]; then seq "${part%-*}" "${part#*-}"; else echo "${part}"; fi
  done
}

# .env is gitignored, so a git archive never carries one: finding one means
# the tarball is not what the round thinks it is.
write_cpuset_env() {
  local env_file="${CHECKOUT_DIR}/.env" name
  [[ ! -e "${env_file}" ]] || fail "the harness archive carries a .env of its own; refusing to overwrite it"
  for name in "${CPUSET_VARIABLES[@]}"; do
    echo "${name}=${!name}"
  done > "${env_file}"
}

write_encoder_threads() {
  local config="${CHECKOUT_DIR}/publishers/encoding.env" previous
  [[ "$(grep -c '^VIDEO_X264_THREADS=' "${config}")" -eq 1 ]] \
    || fail "publishers/encoding.env must have exactly one VIDEO_X264_THREADS= line for the encoder threads to be pinned"
  previous="$(sed -n 's/^VIDEO_X264_THREADS=//p' "${config}")"
  sed -i "s/^VIDEO_X264_THREADS=.*/VIDEO_X264_THREADS=${VIDEO_X264_THREADS}/" "${config}"
  log "publishers/encoding.env: VIDEO_X264_THREADS=${VIDEO_X264_THREADS} (was '${previous}')"
}

# The provenance's run.cpu_pinning: the requested allocation and the sha256 of
# the encoding.env the publishers read, or "unpinned".
cpu_pinning_json() {
  cpu_pinning_requested || { echo '"unpinned"'; return; }
  jq -n \
    --arg publisher "${PUBLISHER_CPUSET}" --arg subscriber "${SUBSCRIBER_CPUSET}" \
    --arg housekeeping "${HOUSEKEEPING_CPUSET}" --arg threads "${VIDEO_X264_THREADS}" \
    --arg encoding_env_sha256 "$(sha256_of "${CHECKOUT_DIR}/publishers/encoding.env")" \
    --arg online "$(cat "${CPU_ONLINE}" 2>/dev/null || echo unknown)" \
    '{publisher_cpuset: $publisher, subscriber_cpuset: $subscriber, housekeeping_cpuset: $housekeeping,
      video_x264_threads: ($threads | tonumber? // $threads), encoding_env_sha256: $encoding_env_sha256,
      host_online_cpus: $online}'
}

compose() {
  docker compose -f "${CHECKOUT_DIR}/docker-compose.yml" "$@"
}

profile_args() {
  local profile
  for profile in ${COMPOSE_PROFILES_CSV//,/ }; do
    printf -- '--profile\n%s\n' "${profile}"
  done
}

build_images() {
  enter_stage build
  start_cpu_sampler
  local profiles
  mapfile -t profiles < <(profile_args)
  # One compose build for every service: the build-args reach each Dockerfile,
  # and only the receiver's declares LIBMOQ_COMMIT and LIBMOQ_REPO (the others
  # ignore them). A second build of the receiver without them would replace
  # its image. Nothing builds afterwards: compose run and the orchestrator's
  # compose up inside the benchmark container take the images built here.
  compose "${profiles[@]}" build "${LIBMOQ_BUILD_ARGS[@]}"
  pull_images "${profiles[@]}"
}

# Without this, compose up pulls each registry image inside the first lane that
# needs it. The pins come after the pull, which would move their tags back.
pull_images() {
  enter_stage pull
  compose "$@" pull --ignore-buildable
  if r1_layout; then
    pin_r1_images
  fi
}

pin_r1_images() {
  local tag pinned
  for tag in "${!R1_IMAGE_PINS[@]}"; do
    pinned="${R1_IMAGE_PINS[${tag}]}"
    docker pull "${pinned}"
    docker tag "${pinned}" "${tag}"
    [[ " $(docker image inspect -f '{{join .RepoDigests " "}}' "${tag}") " == *" ${pinned} "* ]] \
      || fail "${tag} does not carry ${pinned} after the retag"
    log "${tag} pinned to ${pinned}"
  done
}

# The provenance's code.image_pins: {"<tag>": "<image>@<digest>"}, {} outside R1.
image_pins_json() {
  r1_layout || { echo '{}'; return; }
  local tag
  for tag in "${!R1_IMAGE_PINS[@]}"; do
    jq -n --arg tag "${tag}" --arg pinned "${R1_IMAGE_PINS[${tag}]}" '{($tag): $pinned}'
  done | jq -s 'add // {}'
}

run_benchmark() {
  enter_stage benchmark
  start_death_watcher
  start_net_monitor
  start_queue_monitor
  export HOST_PROJECT_ROOT="${CHECKOUT_DIR}"
  require_network_offloads_support
  require_media_dump_support
  require_moq_binlog_support
  require_moq_quic_stats_support
  require_ffmpeg_readrate_catchup_support
  local test_id
  for test_id in ${TESTS//,/ }; do
    run_test "${test_id}"
  done
  current_test=""
  stamp benchmark-end
}

# The invocation of ./run.sh benchmark for one suite, minus --build: the
# images exist.
run_test() {
  current_test="$1"
  local seed seed_args=()
  seed="$(suite_seed "${current_test}")"
  [[ -z "${seed}" ]] || seed_args=(--seed "${seed}")
  log "test ${current_test}: lanes ${LANES}${seed:+, seed ${seed}}"
  stamp "test-${current_test}-start"
  (cd "${CHECKOUT_DIR}" && compose --profile benchmark run --rm benchmark --test "${current_test}" --protocols "${LANES}" "${seed_args[@]}")
  stamp "test-${current_test}-end"
  require_test_results "${current_test}"
}

# The orchestrator catches a lane's failure and still exits 0, so success is
# read from what it wrote. A suite file with a tests: list has one test case
# per entry (test 5 has two), each in its own results/test<id>-<n>_<time>/;
# any other suite has one, in results/test<id>_<time>/. Every case needs a
# report.json that lists every lane with data, and a metrics.csv with data rows
# in each lane directory. A lane's directory is its output_dir, which
# report.json maps from its name in csv_dirs: R1's webrtc writes
# webrtc-gstreamer-reconnect/, not webrtc/.
require_test_results() {
  local test_id="$1"
  local expected found reports
  expected="$(suite_case_count "${test_id}")"
  mapfile -t reports < <(find "${CHECKOUT_DIR}/benchmark/results" -path "*/test${test_id}[_-]*/report.json" | sort)
  found="${#reports[@]}"
  [[ "${found}" -eq "${expected}" ]] \
    || fail "test ${test_id}: the orchestrator wrote ${found} report.json, expected ${expected} (one per test case)"
  local report
  for report in "${reports[@]}"; do
    require_lane_results "${report}"
  done
}

# Test cases in suite $1: the entries of its top-level tests: list, or 1.
suite_case_count() {
  local suite
  suite="$(suite_file "$1")" || fail "benchmark/tests/ has no suite $1"
  awk '/^tests:/ { in_list = 1; next }
       /^[^ #-]/ { in_list = 0 }
       in_list && /^  - / { cases++ }
       END { print (cases > 0 ? cases : 1) }' "${suite}"
}

# benchmark/tests/<NN>_<name>.yaml whose leading number is the suite ID, as
# benchmark/test_loader.py reads it.
suite_file() {
  local file number
  for file in "${CHECKOUT_DIR}"/benchmark/tests/*.yaml; do
    number="$(basename "${file}")"
    number="${number%%_*}"
    [[ "${number}" =~ ^[0-9]+$ ]] && (( 10#${number} == 10#$1 )) && { echo "${file}"; return 0; }
  done
  return 1
}

require_lane_results() {
  local report="$1"
  local case_dir
  case_dir="$(basename "$(dirname "${report}")")"

  local lanes
  IFS=, read -ra lanes <<< "${LANES}"
  jq -e --argjson expected "${#lanes[@]}" '.csv_dirs | length == $expected' "${report}" >/dev/null \
    || fail "${case_dir}/report.json lists $(jq '.csv_dirs | length' "${report}") lanes with data, expected ${#lanes[@]}"

  local lane_dir metrics rows
  while read -r lane_dir; do
    [[ "${lane_dir}" =~ ^[A-Za-z0-9._-]+$ && "${lane_dir}" != .* ]] \
      || fail "${case_dir}/report.json names '${lane_dir}' as a lane directory"
    metrics="$(dirname "${report}")/${lane_dir}/metrics.csv"
    [[ -f "${metrics}" ]] || fail "${case_dir}/${lane_dir}/metrics.csv is missing"
    rows="$(wc -l < "${metrics}")"
    [[ "${rows}" -gt 1 ]] || fail "${case_dir}/${lane_dir}/metrics.csv has no data rows"
    log "${case_dir}/${lane_dir}: $((rows - 1)) frames in metrics.csv"
    require_lane_offloads "$(dirname "${report}")/${lane_dir}"
  done < <(jq -r '.csv_dirs[]' "${report}")
}

# --- network offloads -------------------------------------------------------------
#
# With network_offloads = "off" the orchestrator turns TSO, GSO, GRO and the
# rest off on every interface of each lane, before its first phase, and writes
# ethtool -k before, after and at the end of the lane to the lane's
# offloads.json (benchmark/offloads.py). It fails the lane itself
# when a feature stays on; the cell also requires the record of every lane and
# that it says off, so a lane can never pass without one.

readonly NETWORK_OFFLOADS_MODES='off'
# The ethtool -k names benchmark/offloads.py requires off; the provenance
# keeps only these of each reading.
readonly OFFLOAD_FEATURES_JSON='["tcp-segmentation-offload","tx-tcp-segmentation","tx-tcp6-segmentation","tx-tcp-ecn-segmentation","tx-tcp-mangleid-segmentation","tx-udp-segmentation","generic-segmentation-offload","generic-receive-offload","large-receive-offload","rx-gro-list","rx-udp-gro-forwarding"]'

network_offloads_requested() {
  [[ -n "${NETWORK_OFFLOADS}" ]]
}

# Before the first suite: the value is one the harness knows, and the harness
# at harness_commit implements it and hands it to the orchestrator.
require_network_offloads_support() {
  network_offloads_requested || return 0
  has_word "${NETWORK_OFFLOADS_MODES}" "${NETWORK_OFFLOADS}" \
    || fail "network offloads '${NETWORK_OFFLOADS}' is none of ${NETWORK_OFFLOADS_MODES}"
  [[ -f "${CHECKOUT_DIR}/benchmark/offloads.py" ]] \
    || fail "network_offloads = ${NETWORK_OFFLOADS}, but the harness at ${HARNESS_COMMIT} has no benchmark/offloads.py"
  grep -qE '^ *- NETWORK_OFFLOADS$' "${CHECKOUT_DIR}/docker-compose.yml" \
    || fail "network_offloads = ${NETWORK_OFFLOADS}, but docker-compose.yml at ${HARNESS_COMMIT} does not pass NETWORK_OFFLOADS to the benchmark service"
  export NETWORK_OFFLOADS
  log "network offloads: ${NETWORK_OFFLOADS} on every interface of each lane"
}

# With moq_binlog = true the MoQ receiver writes picoquic's binary log of every
# connection into the lane's binlog/ directory (MOQ_BINLOG_DIR), uploaded with
# the rest of each lane's results.
require_moq_binlog_support() {
  [[ "${MOQ_BINLOG_REQUESTED}" == "true" ]] || return 0
  grep -qE '^ *- MOQ_BINLOG_DIR$' "${CHECKOUT_DIR}/docker-compose.yml" \
    || fail "moq_binlog = true, but docker-compose.yml at ${HARNESS_COMMIT} does not pass MOQ_BINLOG_DIR to the benchmark service"
  export MOQ_BINLOG_DIR=/output/binlog
  log "moq binlog: every MoQ connection, in each lane's binlog/"
}

# With moq_quic_stats = true moq-receiver and the MoQ publishers print one
# MOQ_PQ_STATS line at stop (MOQ_PQ_THREADED_STATS), in each lane's run.log.
require_moq_quic_stats_support() {
  [[ "${MOQ_QUIC_STATS_REQUESTED}" == "true" ]] || return 0
  grep -qE '^ *- MOQ_PQ_THREADED_STATS$' "${CHECKOUT_DIR}/docker-compose.yml" \
    || fail "moq_quic_stats = true, but docker-compose.yml at ${HARNESS_COMMIT} does not pass MOQ_PQ_THREADED_STATS to the benchmark service"
  export MOQ_PQ_THREADED_STATS=1
  log "moq quic stats: one MOQ_PQ_STATS line per MoQ service, in each lane's run.log"
}

# With ffmpeg_readrate_catchup set, every FFmpeg publisher catches up at that
# rate after a stall (FFMPEG_READRATE_CATCHUP, its -readrate_catchup).
require_ffmpeg_readrate_catchup_support() {
  [[ -n "${FFMPEG_READRATE_CATCHUP_REQUESTED:-}" ]] || return 0
  grep -qE '^ *- FFMPEG_READRATE_CATCHUP$' "${CHECKOUT_DIR}/docker-compose.yml" \
    || fail "ffmpeg_readrate_catchup = ${FFMPEG_READRATE_CATCHUP_REQUESTED}, but docker-compose.yml at ${HARNESS_COMMIT} does not pass FFMPEG_READRATE_CATCHUP to the benchmark service"
  export FFMPEG_READRATE_CATCHUP="${FFMPEG_READRATE_CATCHUP_REQUESTED}"
  log "ffmpeg readrate catchup: every FFmpeg publisher catches up at ${FFMPEG_READRATE_CATCHUP}x after a stall"
}

# With media_dump = true the orchestrator saves the received media of every
# test case (MEDIA_DUMP=all), uploaded with the rest
# of each lane's results.
require_media_dump_support() {
  [[ "${MEDIA_DUMP_REQUESTED}" == "true" ]] || return 0
  grep -qE '^ *- MEDIA_DUMP$' "${CHECKOUT_DIR}/docker-compose.yml" \
    || fail "media_dump = true, but docker-compose.yml at ${HARNESS_COMMIT} does not pass MEDIA_DUMP to the benchmark service"
  export MEDIA_DUMP=all
  log "media dump: every test case"
}

# require_lane_offloads LANE_DIR -- the lane's offloads.json exists and every
# watched feature of every interface reads off after the change and at the end.
# An interface whose container exited before the end of the lane (a publisher
# that gives up under the condition) has at_end "container exited (<code>)"
# instead of a reading: it still needs its after reading off.
require_lane_offloads() {
  network_offloads_requested || return 0
  local lane_dir="$1" record lane
  record="${lane_dir}/offloads.json"
  lane="${lane_dir#"${CHECKOUT_DIR}/benchmark/results/"}"
  [[ -f "${record}" ]] || fail "${lane}/offloads.json is missing with network_offloads = ${NETWORK_OFFLOADS}"
  jq -e --argjson watched "${OFFLOAD_FEATURES_JSON}" '
    (.interfaces | length > 0) and
    all(.interfaces[]; . as $i | all("after", "at_end"; . as $r
        | ($i[$r] // {}) as $f
        | if $r == "at_end" and ($f | type) == "string" then $f | startswith("container exited")
          else ($f | type) == "object" and ($f | length > 0) and all($watched[]; ($f[.] // "off") | startswith("off")) end))' \
    "${record}" >/dev/null \
    || fail "${lane}/offloads.json does not show every watched offload off after the change and at the end"
  log "${lane}: offloads off on $(jq '.interfaces | length' "${record}") interfaces$(jq -r '
    [.interfaces[] | select((.at_end | type) == "string") | "\(.netns)/\(.name)"]
    | if length > 0 then ", not read at the end in \(join(", ")) (container exited)" else "" end' "${record}")"
}

# The provenance's run.network_offloads: what the round asked for and, for
# each lane, the watched features of each interface before, after and at the
# end; the full ethtool -k readings stay in each lane's offloads.json.
network_offloads_json() {
  local results="${CHECKOUT_DIR}/benchmark/results"
  local records=()
  if network_offloads_requested && [[ -d "${results}" ]]; then
    mapfile -t records < <(find "${results}" -mindepth 3 -maxdepth 3 -name offloads.json | sort)
  fi
  local record
  for record in "${records[@]}"; do
    jq -c --arg lane "$(dirname "${record#"${results}/"}")" --argjson watched "${OFFLOAD_FEATURES_JSON}" '
      def watched_only: if type == "string" then . else
        . as $f | reduce $watched[] as $w ({}; if $f[$w] == null then . else .[$w] = $f[$w] end) end;
      {lane: $lane, applied_ns: .applied_ns, verified_at_end_ns: .verified_at_end_ns,
       interfaces: [.interfaces[] | {netns, name, ifindex, peer_ifindex,
                    before: (.before | watched_only), after: (.after | watched_only), at_end: ((.at_end // {}) | watched_only)}]}' "${record}"
  done | jq -s --arg requested "${NETWORK_OFFLOADS}" \
    '{requested: (if $requested == "" then null else $requested end), lanes: .,
      record_file: "results/<test case>/<lane>/offloads.json"}'
}

# --- interceptor monitor ---------------------------------------------------------
#
# Every lane runs behind its own network-interceptor container: the
# orchestrator takes the compose project down before each lane and the next
# profile starts the interceptor again. The monitor watches the cgroup scopes
# for it, as the CPU sampler does, and gives each one it finds to the lane
# whose run.log was written last (the orchestrator opens it before it starts
# the lane's containers). From then on it reads the interceptor's
# /proc/<pid>/net/dev every NET_SAMPLE_SECONDS, with builtins only, and, when
# asked, runs tcpdump in the interceptor's network namespace on its
# publisher-side interface. The rates come offline from consecutive rows.

net_monitor_requested() {
  [[ "${MEASURE_INTERFACE_RATE}" == "true" || "${CAPTURE_PCAP}" == "true" ]]
}

start_net_monitor() {
  net_monitor_requested || { log "interceptor monitor off"; return 0; }
  net_monitor_loop &
  net_monitor_pid=$!
  log "interceptor monitor started (pid ${net_monitor_pid}): counters ${MEASURE_INTERFACE_RATE} every ${NET_SAMPLE_SECONDS} s, pcap ${CAPTURE_PCAP} (snaplen ${PCAP_SNAPLEN})"
}

stop_net_monitor() {
  [[ -n "${net_monitor_pid}" ]] || return 0
  kill "${net_monitor_pid}" 2>/dev/null || true
  wait "${net_monitor_pid}" 2>/dev/null || true
  net_monitor_pid=""
  log "interceptor monitor stopped: $(lane_files "${INTERFACE_RATE_FILE}") ${INTERFACE_RATE_FILE}, $(lane_files "${PCAP_FILE}") ${PCAP_FILE}"
}

# Lane directories that hold FILE.
lane_files() {
  find "${CHECKOUT_DIR}/benchmark/results" -mindepth 3 -maxdepth 3 -name "$1" 2>/dev/null | wc -l
}

net_monitor_loop() {
  trap - EXIT
  # TERM waits for the command in progress, so no row is cut in half.
  trap 'stop_pcap; exit 0' TERM
  set +e
  local watched="" lane_dir=""
  declare -A net_container_names=() interface_roles=()
  pcap_pid=""
  while true; do
    find_interceptor
    if [[ "${interceptor}" != "${watched}" ]]; then
      stop_pcap
      watched="${interceptor}"
      lane_dir=""
      [[ -z "${watched}" ]] || attach_to_lane "${watched#* }"
    fi
    [[ -n "${lane_dir}" && "${MEASURE_INTERFACE_RATE}" == "true" ]] && sample_interfaces "${watched#* }"
    sleep "${NET_SAMPLE_SECONDS}"
  done
}

# Sets interceptor to "<container id> <pid>" of the running interceptor, or
# to nothing. It sets a variable instead of printing, so that the name cache
# survives from one sample to the next.
find_interceptor() {
  local scope id pid
  interceptor=""
  for scope in "${CGROUP_ROOT}"/system.slice/docker-*.scope; do
    [[ -r "${scope}/cgroup.procs" ]] || continue
    id="${scope##*/docker-}"
    id="${id%.scope}"
    [[ -n "${net_container_names[${id}]:-}" ]] || net_container_names[${id}]="$(container_name "${id}")"
    [[ "${net_container_names[${id}]}" == "${INTERCEPTOR_CONTAINER}" ]] || continue
    read -r pid < "${scope}/cgroup.procs" || continue
    [[ -n "${pid}" ]] && { interceptor="${id} ${pid}"; return; }
  done
}

# attach_to_lane PID -- sets lane_dir, the roles of the interceptor's
# interfaces, and starts the capture.
attach_to_lane() {
  local pid="$1" iface state address
  lane_dir="$(latest_lane_dir)"
  if [[ -z "${lane_dir}" ]]; then
    log "WARNING: ${INTERCEPTOR_CONTAINER} (pid ${pid}) runs before any lane's run.log: not measured"
    return
  fi
  interface_roles=()
  while read -r iface state address; do
    iface="${iface%@*}"
    case "${address}" in
      10.0.1.*) interface_roles[${iface}]="publisher-net" ;;
      10.0.2.*) interface_roles[${iface}]="server-net" ;;
    esac
  done < <(nsenter -t "${pid}" -n ip -4 -brief addr show)
  log "${INTERCEPTOR_CONTAINER} (pid ${pid}) serves lane ${lane_dir#"${CHECKOUT_DIR}/benchmark/results/"}"
  if [[ "${MEASURE_INTERFACE_RATE}" == "true" && ! -e "${lane_dir}/${INTERFACE_RATE_FILE}" ]]; then
    echo "ts_us,interface,role,rx_bytes,rx_packets,tx_bytes,tx_packets" > "${lane_dir}/${INTERFACE_RATE_FILE}"
  fi
  [[ "${CAPTURE_PCAP}" == "true" ]] && start_pcap "${pid}"
}

# The lane directory whose run.log was written last, or nothing before the
# first lane.
latest_lane_dir() {
  find "${CHECKOUT_DIR}/benchmark/results" -mindepth 3 -maxdepth 3 -name run.log -printf '%T@ %h\n' 2>/dev/null \
    | sort -n | tail -n 1 | cut -d' ' -f2-
}

# Ubuntu's AppArmor profile lets tcpdump write *.pcap files only, and -Z root
# keeps it from dropping to a user that cannot write the results directory.
# Its messages (and the packet count it prints on exit) go to the cell log.
start_pcap() {
  local pid="$1" iface publisher_iface=""
  for iface in "${!interface_roles[@]}"; do
    [[ "${interface_roles[${iface}]}" == "publisher-net" ]] && publisher_iface="${iface}"
  done
  if [[ -z "${publisher_iface}" ]]; then
    log "WARNING: ${INTERCEPTOR_CONTAINER} (pid ${pid}) has no interface on 10.0.1.0/24: no capture"
    return
  fi
  nsenter -t "${pid}" -n tcpdump -i "${publisher_iface}" -s "${PCAP_SNAPLEN}" -U -Z root -n -q \
    -w "${lane_dir}/${PCAP_FILE}" &
  pcap_pid=$!
}

stop_pcap() {
  [[ -n "${pcap_pid:-}" ]] || return 0
  kill "${pcap_pid}" 2>/dev/null
  wait "${pcap_pid}" 2>/dev/null
  pcap_pid=""
}

# One row per interface but lo, from the interceptor's network namespace.
# /proc/net/dev may glue a long counter to the colon, so the line is split there.
sample_interfaces() {
  local ts line iface counters rx_bytes rx_packets tx_bytes tx_packets skip
  ts="${EPOCHREALTIME/./}"
  {
    read -r line && read -r line
    while read -r line; do
      iface="${line%%:*}"
      iface="${iface// /}"
      [[ "${iface}" == "lo" ]] && continue
      counters="${line#*:}"
      read -r rx_bytes rx_packets skip skip skip skip skip skip tx_bytes tx_packets skip <<< "${counters}"
      echo "${ts},${iface},${interface_roles[${iface}]:-other},${rx_bytes},${rx_packets},${tx_bytes},${tx_packets}"
    done
  } < "${PROC_ROOT}/$1/net/dev" >> "${lane_dir}/${INTERFACE_RATE_FILE}"
}

# --- queue backlog monitor ---------------------------------------------------------
#
# With measure_queue_backlog, a second loop follows the interceptor the same
# way and appends, every QUEUE_SAMPLE_SECONDS, one JSON line per sample of
# `tc -s -j qdisc show` on its server-side interface, the one that holds the
# rate cap (bandwidth.sh): {"ts_us": ..., "interface": "eth1", "qdiscs": [...]},
# whose htb and netem entries carry backlog (bytes and packets) and drops. The
# counter loop keeps its own 1 s pace; this one costs an nsenter and a tc per
# sample.

start_queue_monitor() {
  [[ "${MEASURE_QUEUE_BACKLOG}" == "true" ]] || return 0
  queue_monitor_loop &
  queue_monitor_pid=$!
  log "queue backlog monitor started (pid ${queue_monitor_pid}): every ${QUEUE_SAMPLE_SECONDS} s"
}

stop_queue_monitor() {
  [[ -n "${queue_monitor_pid}" ]] || return 0
  kill "${queue_monitor_pid}" 2>/dev/null || true
  wait "${queue_monitor_pid}" 2>/dev/null || true
  queue_monitor_pid=""
  log "queue backlog monitor stopped: $(lane_files "${QUEUE_FILE}") ${QUEUE_FILE}"
}

queue_monitor_loop() {
  trap - EXIT
  trap 'exit 0' TERM
  set +e
  local watched="" lane_dir="" server_iface=""
  declare -A net_container_names=()
  while true; do
    find_interceptor
    if [[ "${interceptor}" != "${watched}" ]]; then
      watched="${interceptor}"
      lane_dir="" server_iface=""
      if [[ -n "${watched}" ]]; then
        lane_dir="$(latest_lane_dir)"
        server_iface="$(server_net_interface "${watched#* }")"
      fi
    fi
    [[ -n "${lane_dir}" && -n "${server_iface}" ]] && sample_queue "${watched#* }" "${server_iface}"
    sleep "${QUEUE_SAMPLE_SECONDS}"
  done
}

# The interceptor's interface on 10.0.2.0/24, where bandwidth.sh shapes.
server_net_interface() {
  nsenter -t "$1" -n ip -4 -brief addr show | awk '$3 ~ /^10\.0\.2\./ { sub(/@.*/, "", $1); print $1; exit }'
}

sample_queue() {
  local pid="$1" iface="$2" ts qdiscs
  ts="${EPOCHREALTIME/./}"
  qdiscs="$(nsenter -t "${pid}" -n tc -s -j qdisc show dev "${iface}" 2>/dev/null)" || return 0
  [[ -n "${qdiscs}" ]] || return 0
  printf '{"ts_us": %s, "interface": "%s", "qdiscs": %s}\n' "${ts}" "${iface}" "${qdiscs}" >> "${lane_dir}/${QUEUE_FILE}"
}

# The provenance's run.interceptor_monitor.
net_monitor_json() {
  jq -n --argjson counters "${MEASURE_INTERFACE_RATE}" --argjson pcap "${CAPTURE_PCAP}" \
    --argjson interval "${NET_SAMPLE_SECONDS}" --argjson snaplen "${PCAP_SNAPLEN}" \
    --argjson queue "${MEASURE_QUEUE_BACKLOG}" --argjson queue_interval "${QUEUE_SAMPLE_SECONDS}" \
    --slurpfile counter_files <(lane_files "${INTERFACE_RATE_FILE}") --slurpfile pcap_files <(lane_files "${PCAP_FILE}") \
    --slurpfile queue_files <(lane_files "${QUEUE_FILE}") \
    '{interface_counters: {enabled: $counters, interval_seconds: $interval, lane_files: $counter_files[0]},
      pcap: {enabled: $pcap, interface: "publisher-net", snaplen: $snaplen, lane_files: $pcap_files[0]},
      queue_backlog: {enabled: $queue, interface: "server-net", interval_seconds: $queue_interval,
                      lane_files: $queue_files[0]}}'
}

# --- container death watcher -----------------------------------------------------
#
# A container that dies takes its output with it once the orchestrator takes
# the lane down, and the VM deletes itself after the run. From the benchmark
# stage to the upload, the watcher follows docker's die events and, for every
# container that exits non-zero, saves docker logs --timestamps (stdout and
# stderr) right away. The logs go to one cell-level directory, not to a lane's,
# because a container can die before its lane's run.log exists or between
# lanes; each file name carries the UTC time, the lane whose run.log was
# written last (as the interceptor monitor reads it), the container and its
# exit code. A failure here is logged and never fails the run.

start_death_watcher() {
  death_watcher_loop &
  death_watcher_pid=$!
  log "container death watcher started (pid ${death_watcher_pid})"
}

stop_death_watcher() {
  [[ -n "${death_watcher_pid}" ]] || return 0
  kill "${death_watcher_pid}" 2>/dev/null || true
  wait "${death_watcher_pid}" 2>/dev/null || true
  death_watcher_pid=""
  log "container death watcher stopped: $(container_deaths) non-zero exits recorded"
}

death_watcher_loop() {
  trap - EXIT
  set +e
  local events events_pid name exit_code
  exec {events}< <(docker events --filter type=container --filter event=die \
    --format '{{.Actor.Attributes.name}} {{.Actor.Attributes.exitCode}}')
  events_pid=$!
  # TERM waits for the docker logs in progress, so no log is cut short.
  trap 'kill "${events_pid}" 2>/dev/null; exit 0' TERM
  while read -r -u "${events}" name exit_code; do
    [[ "${exit_code}" == "0" ]] || save_death_log "${name}" "${exit_code}"
  done
  log "WARNING: docker events ended; container deaths after this are not recorded"
}

save_death_log() {
  local name="$1" exit_code="$2" at lane file saved=true
  at="$(date -u +%Y%m%dT%H%M%SZ)"
  lane="$(latest_lane_dir)"
  lane="${lane#"${CHECKOUT_DIR}/benchmark/results/"}"
  lane="${lane:-before-any-lane}"
  mkdir -p "${DEATHS_DIR}"
  [[ -f "${DEATHS_INDEX}" ]] || echo "at,lane,container,exit_code,log_saved,log_file" > "${DEATHS_INDEX}"
  file="${at}_${lane//\//.}_${name//[^A-Za-z0-9._-]/_}_exit${exit_code//[^0-9-]/_}.log"
  docker logs --timestamps "${name}" > "${DEATHS_DIR}/${file}" 2>&1 || saved=false
  echo "${at},${lane},${name},${exit_code},${saved},${file}" >> "${DEATHS_INDEX}"
  log "container ${name} exited ${exit_code} during ${lane}: log saved ${saved}, container-deaths/${file}"
}

# Deaths in the index; 0 without any.
container_deaths() {
  if [[ -f "${DEATHS_INDEX}" ]]; then echo $(($(wc -l < "${DEATHS_INDEX}") - 1)); else echo 0; fi
}

# Every JSON value that can grow with the lanes or the test cases goes to jq
# through a file (--slurpfile), never as an argument: the kernel caps a single
# argument at 128 KiB (MAX_ARG_STRLEN), and run.network_offloads of 12 lanes
# went past it in an offloads round, so jq never started.
write_provenance() {
  local profiles images_json
  mapfile -t profiles < <(profile_args)
  images_json="$(compose "${profiles[@]}" config --images | sort -u | while read -r image; do
    jq -n --arg name "${image}" --arg id "$(docker image inspect -f '{{.Id}}' "${image}" 2>/dev/null || echo missing)" \
      '{($name): $id}'
  done | jq -s 'add // {}')"

  jq -n \
    --arg run_prefix "${RUN_PREFIX}" \
    --arg harness_commit "${HARNESS_COMMIT}" \
    --arg harness_layout "${HARNESS_LAYOUT}" \
    --slurpfile submodules <(submodules_json) \
    --slurpfile interceptor_monitor <(net_monitor_json) \
    --slurpfile image_pins <(image_pins_json) \
    --argjson container_deaths "$(container_deaths)" \
    --slurpfile cc_observed <(congestion_control_observed_json) \
    --arg source_uri "${SOURCE_URI}" \
    --arg media_build_uri "${MEDIA_BUILD_URI}" \
    --arg buildinfo_sha256 "$(sha256_of "${STATE_DIR}/media-build/${BUILDINFO_NAME}")" \
    --arg ffmpeg_tarball_sha256 "$(sha256_of "${STATE_DIR}"/media-build/${FFMPEG_TARBALL_GLOB})" \
    --slurpfile obs_packages_sha256 <(obs_packages_json) \
    --arg buildinfo "${BUILDINFO_STATE:-unknown}" \
    --argjson libmoq_verified "${LIBMOQ_VERIFIED:-false}" \
    --arg libmoq_check "${LIBMOQ_CHECK:-not checked}" \
    --arg libmoq_dockerfile_default "${LIBMOQ_DOCKERFILE_DEFAULT:-}" \
    --arg libmoq_receiver "${LIBMOQ_RECEIVER:-}" \
    --arg libmoq_repo "${LIBMOQ_REPO:-}" \
    --arg libmoq_built "$(buildinfo_commit "${STATE_DIR}/media-build/${BUILDINFO_NAME}" libmoq 2>/dev/null || true)" \
    --arg buildinfo_waiver "${BUILDINFO_WAIVER:-}" \
    --arg libmoq_cc "${LIBMOQ_CC:-}" \
    --arg cc_consistency "${CC_CONSISTENCY:-not compared}" \
    --arg round_id "${ROUND_ID}" \
    --arg replica "${REPLICA}" \
    --arg attempt "${ATTEMPT}" \
    --arg tests "${TESTS}" \
    --arg lanes "${LANES}" \
    --slurpfile cpu_pinning <(cpu_pinning_json) \
    --slurpfile kernel_congestion_control <(kernel_cc_json) \
    --slurpfile network_offloads <(network_offloads_json) \
    --argjson media_dump "$( [[ "${MEDIA_DUMP_REQUESTED:-false}" == "true" ]] && echo true || echo false )" \
    --argjson moq_binlog "$( [[ "${MOQ_BINLOG_REQUESTED:-false}" == "true" ]] && echo true || echo false )" \
    --argjson moq_quic_stats "$( [[ "${MOQ_QUIC_STATS_REQUESTED:-false}" == "true" ]] && echo true || echo false )" \
    --arg ffmpeg_readrate_catchup "${FFMPEG_READRATE_CATCHUP_REQUESTED:-}" \
    --arg seed_base "${SEED_BASE:-}" \
    --arg suite_seeds "${SUITE_SEEDS:-}" \
    --arg instance_id "$(metadata instance/id)" \
    --arg machine_type "$(metadata instance/machine-type | sed 's|.*/||')" \
    --arg zone "${INSTANCE_ZONE}" \
    --arg image "$(metadata instance/image | sed 's|.*/||')" \
    --arg provisioning_model "$(attribute mhv27-provisioning-model)" \
    --arg on_host_maintenance "$(attribute mhv27-on-host-maintenance)" \
    --arg max_run_seconds "$(attribute mhv27-max-run-seconds)" \
    --arg threads_per_core "$(attribute mhv27-threads-per-core)" \
    --arg cpu_platform "$(metadata instance/cpu-platform 2>/dev/null || echo unknown)" \
    --slurpfile lscpu <(lscpu -J 2>/dev/null || echo '{}') \
    --arg thread_siblings "$(thread_siblings)" \
    --arg cpu_sample_seconds "${CPU_SAMPLE_SECONDS}" \
    --slurpfile cpu_host_rows <(cpu_rows host) \
    --slurpfile cpu_container_rows <(cpu_rows containers) \
    --arg kernel "$(uname -r)" \
    --arg docker "$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo unknown)" \
    --arg compose "$(docker compose version --short 2>/dev/null || echo unknown)" \
    --arg tc "$(tc -V 2>/dev/null || echo unknown)" \
    --arg chrony "$(chronyc tracking 2>/dev/null || echo unavailable)" \
    --slurpfile images <(printf '%s\n' "${images_json}") \
    --slurpfile timestamps <(timestamps_json) \
    '$submodules[0] as $submodules | $interceptor_monitor[0] as $interceptor_monitor |
     $image_pins[0] as $image_pins | $cc_observed[0] as $cc_observed |
     $obs_packages_sha256[0] as $obs_packages_sha256 | $cpu_pinning[0] as $cpu_pinning |
     $kernel_congestion_control[0] as $kernel_congestion_control | $network_offloads[0] as $network_offloads |
     $lscpu[0] as $lscpu | $cpu_host_rows[0] as $cpu_host_rows | $cpu_container_rows[0] as $cpu_container_rows |
     $images[0] as $images | $timestamps[0] as $timestamps |
    {
      run_prefix: $run_prefix,
      code: {harness_commit: $harness_commit, harness_layout: $harness_layout, submodules: $submodules,
             source_uri: $source_uri, images: $images, image_pins: $image_pins},
      builds: (if $harness_layout == "r1-v1.2.0" then "not-applicable" else
               {media_build_id: ($media_build_uri | split("/") | last), media_build_uri: $media_build_uri,
                buildinfo: $buildinfo, buildinfo_sha256: $buildinfo_sha256,
                libmoq_congestion_control: (if $libmoq_cc == "" then null else $libmoq_cc end),
                congestion_control_consistency: $cc_consistency,
                libmoq_verified: $libmoq_verified, libmoq_check: $libmoq_check,
                libmoq_dockerfile_default: (if $libmoq_dockerfile_default == "" then null else $libmoq_dockerfile_default end),
                libmoq_built: (if $libmoq_built == "" then null else $libmoq_built end),
                libmoq_receiver: (if $libmoq_receiver == "" then null else $libmoq_receiver end),
                libmoq_repo: (if $libmoq_repo == "" then null else $libmoq_repo end),
                buildinfo_waiver: (if ($libmoq_check | startswith("waived")) then $buildinfo_waiver else null end),
                ffmpeg_tarball_sha256: $ffmpeg_tarball_sha256, obs_packages_sha256: $obs_packages_sha256} end),
      round: {round_id: $round_id, replica: $replica, attempt: ($attempt | tonumber)},
      run: {tests: ($tests | split(",")), lanes: ($lanes | split(",")), cpu_pinning: $cpu_pinning,
            kernel_congestion_control: $kernel_congestion_control,
            network_offloads: $network_offloads, media_dump: $media_dump, moq_binlog: $moq_binlog,
            moq_quic_stats: $moq_quic_stats,
            ffmpeg_readrate_catchup: (if $ffmpeg_readrate_catchup == "" then null else ($ffmpeg_readrate_catchup | tonumber) end),
            seed_base: (if $seed_base == "" then null else ($seed_base | tonumber) end),
            interceptor_monitor: $interceptor_monitor, container_deaths: $container_deaths,
            congestion_control_observed: $cc_observed,
            test_timeline: [($tests | split(","))[] as $t
                            | {test: $t, start: $timestamps["test-\($t)-start"], end: $timestamps["test-\($t)-end"],
                               seed: ($suite_seeds | split(",") | map(select(length > 0) | split("=") | {(.[0]): (.[1] | tonumber)})
                                      | add // {} | .[$t])}]},
      cloud: {provider: "gcp", instance_id: $instance_id, machine_type: $machine_type, zone: $zone,
              image: $image, provisioning_model: $provisioning_model,
              on_host_maintenance: $on_host_maintenance, max_run_seconds: $max_run_seconds,
              threads_per_core_requested: $threads_per_core, cpu_platform: $cpu_platform},
      host: {kernel: $kernel, docker: $docker, compose: $compose, tc: $tc, chrony_tracking: $chrony,
             cpu: {lscpu: $lscpu, thread_siblings: $thread_siblings}},
      cpu_samples: {interval_seconds: $cpu_sample_seconds, host_rows: $cpu_host_rows,
                    container_rows: $cpu_container_rows},
      timestamps: $timestamps
    }' > "${STATE_DIR}/provenance.json"
}

sha256_of() {
  if [[ -f "$1" ]]; then sha256sum "$1" | cut -d' ' -f1; else echo missing; fi
}

# {"<package>.deb": "<sha256>", ...} for the OBS packages fetched; {} when no
# OBS profile was built.
obs_packages_json() {
  local package
  for package in "${STATE_DIR}"/media-build/obs-*.deb; do
    [[ -e "${package}" ]] || continue
    jq -n --arg name "$(basename "${package}")" --arg sha256 "$(sha256_of "${package}")" '{($name): $sha256}'
  done | jq -s 'add // {}'
}

timestamps_json() {
  local file
  for file in "${STATE_DIR}"/*.at; do
    [[ -e "${file}" ]] || continue
    jq -n --arg key "$(basename "${file}" .at)" --arg value "$(cat "${file}")" '{($key): $value}'
  done | jq -s 'add // {}'
}

upload_results() {
  enter_stage upload
  stop_cpu_sampler
  stop_net_monitor
  stop_queue_monitor
  stop_death_watcher
  if [[ -d "${CPU_DIR}" ]]; then
    gcloud storage cp -r "${CPU_DIR}" "${RUN_PREFIX}/"
  fi
  if [[ -d "${DEATHS_DIR}" ]]; then
    gcloud storage cp -r "${DEATHS_DIR}" "${RUN_PREFIX}/"
  fi
  if [[ -d "${CHECKOUT_DIR}/benchmark/results" ]]; then
    gcloud storage cp -r "${CHECKOUT_DIR}/benchmark/results" "${RUN_PREFIX}/"
  fi
  observe_congestion_control || log "WARNING: could not read the congestion control the MoQ lanes logged; the provenance records none"
  write_provenance
  gcloud storage cp "${STATE_DIR}/provenance.json" "${RUN_PREFIX}/provenance.json"
}

# --- congestion control observed ---------------------------------------------
#
# libmoq prints "MOQ_CC congestion_control=<algo>" on stderr at every connect
# (qualabs/moq5#9; MOQ_CC_LOG=0 turns it off). The MoQ publishers (FFmpeg -f
# moq, obs-moq) and the MoQ receiver link it, and the orchestrator's compose
# logs put their lines, prefixed "<container> | ", in each lane's run.log. So
# what a lane ran on is read from the process output itself, not only from
# what BUILDINFO.md declares. It is read at upload time, after a failure too,
# from every results/<case>/<lane>/run.log of a lane whose directory starts
# with "moq"; the other lanes run no libmoq. Each lane's status compares its
# publishers' values with builds.libmoq_congestion_control: matched, mismatch
# (a WARNING, never a failure), "not logged" (no publisher line: a libmoq
# before #9, or MOQ_CC_LOG=0) or "not compared" (BUILDINFO.md declares none).
# The receiver's values are recorded apart: its libmoq is built by the
# harness with moq5's CMake default (bbr), not by the media build, so it may
# differ from the publishers' by design.

observe_congestion_control() {
  local results="${CHECKOUT_DIR}/benchmark/results" run_log lane_dir
  local -a lanes=()
  if [[ -d "${results}" ]]; then
    while read -r run_log; do
      lane_dir="$(dirname "${run_log}")"
      [[ "$(basename "${lane_dir}")" == moq* ]] || continue
      lanes+=("$(cc_log_lines "${run_log}" | cc_lane_json "$(basename "$(dirname "${lane_dir}")")" "$(basename "${lane_dir}")")")
    done < <(find "${results}" -mindepth 3 -maxdepth 3 -name run.log | sort)
  fi
  printf '%s\n' "${lanes[@]}" | jq -s --arg declared "${LIBMOQ_CC:-}" '
    map(select(. != null)) as $lanes
    | {source: "MOQ_CC lines in the run.log of every MoQ lane",
       libmoq_declared: (if $declared == "" then null else $declared end),
       moq_lanes: ($lanes | length),
       counts: ($lanes | group_by(.status) | map({(.[0].status): length}) | add // {}),
       publisher_values: ($lanes | map(.publisher_values[]) | unique),
       receiver_values: ($lanes | map(.receiver_values[]) | unique),
       lanes: $lanes}' > "${CC_OBSERVED_FILE}.tmp" || return 1
  mv "${CC_OBSERVED_FILE}.tmp" "${CC_OBSERVED_FILE}"

  local case_dir lane values
  while IFS=$'\t' read -r case_dir lane values; do
    log "WARNING: ${case_dir}/${lane}: the publisher logged libmoq congestion control ${values}, the media build declares ${LIBMOQ_CC}; going on"
  done < <(jq -r '.lanes[] | select(.status == "mismatch") | [.case, .lane, (.publisher_values | join(","))] | @tsv' "${CC_OBSERVED_FILE}")
  log "congestion control observed in $(jq -r '"\(.moq_lanes) MoQ lanes: " + (.counts | to_entries | map("\(.key) \(.value)") | join(", ") | if . == "" then "none" else . end) + "; publishers " + (.publisher_values | join(",") | if . == "" then "none" else . end) + ", receiver " + (.receiver_values | join(",") | if . == "" then "none" else . end)' "${CC_OBSERVED_FILE}")"
}

# cc_log_lines RUN_LOG -- "<container><tab><value>" per libmoq congestion
# control line; the container is "unknown" when the line has no compose
# prefix.
cc_log_lines() {
  awk -v marker="${CC_LOG_MARKER}" '
    { at = index($0, marker) }
    at == 0 { next }
    {
      value = substr($0, at + length(marker))
      sub(/[^A-Za-z0-9_.-].*$/, "", value)
      container = "unknown"
      if (match($0, /^[^|[:space:]]+[[:space:]]*\|/)) {
        container = substr($0, 1, RLENGTH)
        sub(/[[:space:]]*\|$/, "", container)
      }
      print container "\t" value
    }' "$1"
}

# cc_lane_json CASE LANE < LINES -- one lane's record, from cc_log_lines. A
# container named *-publisher is a publisher, one with "receiver" in its name
# the receiver; any other is recorded but compared with nothing.
cc_lane_json() {
  jq -Rn --arg case "$1" --arg lane "$2" --arg declared "${LIBMOQ_CC:-}" '
    [inputs | split("\t") | {container: .[0], value: .[1]}]
    | group_by(.container)
    | map({container: .[0].container,
           role: (.[0].container | if endswith("-publisher") then "publisher"
                                   elif test("receiver") then "receiver" else "other" end),
           values: (map(.value) | unique), lines: length}) as $containers
    | ($containers | map(select(.role == "publisher") | .values[]) | unique) as $publisher
    | {case: $case, lane: $lane,
       status: (if ($publisher | length) == 0 then "not logged"
                elif $declared == "" then "not compared"
                elif $publisher == [$declared] then "matched" else "mismatch" end),
       publisher_values: $publisher,
       receiver_values: ($containers | map(select(.role == "receiver") | .values[]) | unique),
       containers: $containers}'
}

# What observe_congestion_control wrote, or null when it could not.
congestion_control_observed_json() {
  jq -ce . "${CC_OBSERVED_FILE}" 2>/dev/null || echo null
}

# --- media-build mode -------------------------------------------------------
#
# Runs qualabs/moq-media-builds without GitHub credentials: its own tree comes
# as a git archive and the private repos it clones (qualabs/moq-x264 and
# qualabs/moq-mpeg) as git bundles, all from gs://<bucket>/sources/. A bundle
# keeps the history and the commit ID, which build-all.sh needs to check out
# and to write BUILDINFO.md; a git archive has neither. Inside the container,
# url.<bundle>.insteadOf points the github.com URLs of those two repos at the
# bundles, so build-all.sh runs unchanged. qualabs/moq5 (libmoq), picoquic and
# OBS are public and still come from GitHub. The output, its SHA256SUMS, the
# log and status.json go to gs://<bucket>/media-builds/<media_build_id>/.

wants_component() {
  [[ " ${MEDIA_BUILD_COMPONENTS} " == *" $1 "* ]]
}

fetch_media_build_sources() {
  enter_stage sources
  rm -rf "${MEDIA_BUILD_DIR}"
  mkdir -p "${MEDIA_BUILD_DIR}/builder" "${MEDIA_BUILD_DIR}/bundles" "${MEDIA_BUILD_DIR}/out"
  local tarball="${MEDIA_BUILD_DIR}/moq-media-builds-${BUILDER_COMMIT}.tar.gz"
  gcloud storage cp "${SOURCES_PREFIX}/moq-media-builds-${BUILDER_COMMIT}.tar.gz" "${tarball}"
  require_archive_commit "${tarball}" "${BUILDER_COMMIT}"
  tar -xzf "${tarball}" -C "${MEDIA_BUILD_DIR}/builder"
  fetch_bundle moq-x264 "${X264_COMMIT}"
  fetch_bundle moq-mpeg "${FFMPEG_COMMIT}"
}

# fetch_bundle REPO COMMIT — the bundle must carry exactly one head, COMMIT.
fetch_bundle() {
  local repo="$1" commit="$2"
  local bundle="${MEDIA_BUILD_DIR}/bundles/${repo}.bundle"
  gcloud storage cp "${SOURCES_PREFIX}/${repo}-${commit}.bundle" "${bundle}"
  local heads
  heads="$(git bundle list-heads "${bundle}" | cut -d' ' -f1 | sort -u | paste -sd ' ' -)"
  [[ "${heads}" == "${commit}" ]] || fail "${repo} bundle has heads '${heads}', expected only ${commit}"
  log "${repo} bundle carries ${commit}"
}

run_media_build() {
  enter_stage build
  docker build --platform linux/amd64 -t "${MEDIA_BUILDER_IMAGE}" "${MEDIA_BUILD_DIR}/builder"
  docker run --rm --platform linux/amd64 \
    -e COMPONENTS="${MEDIA_BUILD_COMPONENTS}" \
    -e X264_REF="${X264_COMMIT}" -e FFMPEG_REF="${FFMPEG_COMMIT}" -e MOQ5_REF="${LIBMOQ_COMMIT}" \
    ${MEDIA_BUILD_CC:+-e MOQ_CONGESTION_CONTROL="${MEDIA_BUILD_CC}"} \
    -e GIT_CONFIG_COUNT=2 \
    -e GIT_CONFIG_KEY_0=url./bundles/moq-x264.bundle.insteadOf \
    -e GIT_CONFIG_VALUE_0=https://github.com/qualabs/moq-x264.git \
    -e GIT_CONFIG_KEY_1=url./bundles/moq-mpeg.bundle.insteadOf \
    -e GIT_CONFIG_VALUE_1=https://github.com/qualabs/moq-mpeg.git \
    -v "${MEDIA_BUILD_DIR}/bundles:/bundles:ro" \
    -v "${MEDIA_BUILD_DIR}/out:/out" \
    "${MEDIA_BUILDER_IMAGE}"
}

# What the benchmark cells rely on: the commits in BUILDINFO.md are the ones
# asked for, and the output has exactly one ffmpeg tarball (and the OBS
# packages, when built).
verify_media_build() {
  enter_stage verify
  local out="${MEDIA_BUILD_DIR}/out"
  local buildinfo="${out}/${BUILDINFO_NAME}"
  [[ -f "${buildinfo}" ]] || fail "the build wrote no ${BUILDINFO_NAME}"
  require_buildinfo_row "${buildinfo}" x264 "${X264_COMMIT}"
  require_buildinfo_row "${buildinfo}" libmoq "${LIBMOQ_COMMIT}"
  if [[ -n "${MEDIA_BUILD_CC:-}" ]]; then
    local declared
    declared="$(buildinfo_congestion_control "${buildinfo}")"
    [[ "${declared}" == "${MEDIA_BUILD_CC}" ]] \
      || fail "BUILDINFO.md declares libmoq congestion control '${declared:-none}', the round asked for ${MEDIA_BUILD_CC}"
    log "BUILDINFO.md: QUIC congestion control ${declared}"
  fi
  if wants_component ffmpeg; then
    require_buildinfo_row "${buildinfo}" FFmpeg "${FFMPEG_COMMIT}"
    local tarballs
    tarballs="$(find "${out}" -maxdepth 1 -name "${FFMPEG_TARBALL_GLOB}" | wc -l)"
    [[ "${tarballs}" -eq 1 ]] || fail "expected exactly one ffmpeg tarball in the output, found ${tarballs}"
  fi
  if wants_component obs; then
    local packages package
    read -ra packages <<< "${OBS_PACKAGE_GLOBS}"
    for package in "${packages[@]}"; do
      compgen -G "${out}/${package}" >/dev/null || fail "the build wrote no ${package}"
    done
  fi
  (cd "${out}" && sha256sum -- * > SHA256SUMS)
}

require_buildinfo_row() {
  local built_with
  built_with="$(buildinfo_commit "$1" "$2")"
  [[ "${built_with}" == "$3" ]] || fail "BUILDINFO.md has $2 '${built_with}', expected $3"
  log "BUILDINFO.md: $2 ${built_with}"
}

upload_media_build() {
  enter_stage upload
  gcloud storage cp "${MEDIA_BUILD_DIR}"/out/* "${RUN_PREFIX}/"
}

# Runs on every exit: the log and status.json always reach the bucket, then the
# VM goes away. status.json is written last because its presence marks the run
# as finished for a restarted VM.
finish() {
  local exit_code=$?
  trap - EXIT
  local outcome="failed" final_stage="${current_stage}"
  [[ "${exit_code}" -eq 0 ]] && outcome="succeeded"
  log "run ${outcome} at stage ${final_stage} (exit ${exit_code})"

  # A failed media build uploads nothing but its log and status: a partial
  # output must not look like a build a cell can use.
  if [[ "${outcome}" == "failed" && "${MODE:-benchmark}" == "benchmark" ]]; then
    upload_results || log "could not upload results after the failure"
  fi
  gcloud storage cp "${LOG_FILE}" "${RUN_PREFIX}/cell.log" || log "could not upload the log"
  jq -n --arg outcome "${outcome}" --arg stage "${final_stage}" --argjson exit_code "${exit_code}" \
    --arg test "${current_test}" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{outcome: $outcome, stage: $stage, exit_code: $exit_code, at: $at}
     + (if $test == "" then {} else {test: $test} end)' > "${STATE_DIR}/status.json"
  gcloud storage cp "${STATE_DIR}/status.json" "${RUN_PREFIX}/status.json" || log "could not upload status.json"

  if [[ "${outcome}" == "failed" && "${KEEP_VM_ON_FAILURE:-false}" == "true" ]]; then
    log "keep-vm-on-failure is set; leaving the VM for debugging (max_run_duration still applies)"
    return
  fi
  delete_self
}

# The self-delete permission is granted on the instance right after it is
# created, so a very early failure may have to wait for it. The REST call
# returns as soon as the deletion starts; gcloud would also poll the zone
# operation, which the instance-level grant does not cover.
delete_self() {
  local url="${COMPUTE_API_URL}/projects/${PROJECT_ID}/zones/${INSTANCE_ZONE}/instances/${INSTANCE_NAME}"
  local attempt
  for ((attempt = 1; attempt <= SELF_DELETE_ATTEMPTS; attempt++)); do
    log "deleting ${INSTANCE_NAME} (attempt ${attempt})"
    if curl -fsS -X DELETE -H "Authorization: Bearer $(access_token)" "${url}" >/dev/null; then
      return
    fi
    sleep "${SELF_DELETE_RETRY_SECONDS}"
  done
  log "self-delete failed; max_run_duration will delete the VM"
}

access_token() {
  metadata instance/service-accounts/default/token | jq -r .access_token
}

# Canonical's GCE images ship the Google Cloud CLI as a snap.
ensure_gcloud() {
  export PATH="${PATH}:/snap/bin"
  command -v gcloud >/dev/null || snap install google-cloud-cli --classic
}

main() {
  mkdir -p "${CELL_ROOT}" "${STATE_DIR}"
  exec > >(tee -a "${LOG_FILE}") 2>&1
  load_config
  ensure_gcloud

  if run_already_finished; then
    log "${RUN_PREFIX}/status.json exists: this run already finished"
    delete_self
    return
  fi

  trap finish EXIT
  stamp boot
  install_packages
  if [[ "${MODE}" == "media-build" ]]; then
    fetch_media_build_sources
    run_media_build
    verify_media_build
    upload_media_build
  else
    ensure_qdiscs
    configure_kernel_cc
    fetch_source
    configure_cpu_pinning
    if r1_layout; then
      log "harness layout ${HARNESS_LAYOUT}: no media build to fetch"
    else
      fetch_media_build
    fi
    build_images
    require_container_kernel_cc
    run_benchmark
    upload_results
  fi
  current_stage="done"
}

main "$@"
