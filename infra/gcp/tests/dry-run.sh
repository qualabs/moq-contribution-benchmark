#!/bin/bash
# Runs cell-startup.sh outside GCE, with every command that would touch the VM,
# Docker or GCP replaced by a stub that records its arguments. The bucket is a
# local directory. Each scenario checks the status.json the script uploads.
# The build-* scenarios run the media-build mode against fixture repositories
# made here, standing in for moq-media-builds, moq-x264 and moq-mpeg. The r1-*
# scenarios run R1's harness, the tag v1.2.0 of HARNESS_REPO, with a stand-in
# for its moq submodule. rate-counters runs the interceptor monitor (counters,
# no capture) in the current layout. The kernel-cc-* scenarios set the
# kernel's TCP congestion control against a fake /proc/sys/net/ipv4. The
# seed* scenarios pass a --seed per suite, with a harness whose runner takes
# it (or, in seed-unsupported, does not). The libmoq-pin-* scenarios run a
# harness whose receiver defaults libmoq to a branch, as main's since #81;
# libmoq-arg-missing, one whose receiver declares no ARG LIBMOQ_COMMIT;
# libmoq-default-differs, BUILDINFO.md with a libmoq sha other than the
# receiver's default; libmoq-buildinfo-not-sha*, one with a branch. In
# kernel-cc-libmoq-*, libmoq-cc-declared and cc-observed-* but
# cc-observed-undeclared, BUILDINFO.md declares libmoq's congestion control,
# as builds since 2026-10-30 do; elsewhere it does not. In cc-observed-* the
# lanes' run.log carry the "MOQ_CC congestion_control=" lines libmoq prints
# since qualabs/moq5#9 (none in cc-observed-not-logged), on suites 1 and 5
# with a MoQ and an SRT lane.
#
#   tests/dry-run.sh            run every scenario
#   tests/dry-run.sh succeeds   run one and print the commands it issued
#
# Needs bash, git, jq, tar and gzip. HARNESS_REPO defaults to the checkout this
# file lives in; HARNESS_COMMIT, to its HEAD.

set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly STARTUP_SCRIPT="${SCRIPT_DIR}/../cell-startup.sh"
readonly HARNESS_REPO="${HARNESS_REPO:-$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)}"
readonly HARNESS_COMMIT="${HARNESS_COMMIT:-$(git -C "${HARNESS_REPO}" rev-parse HEAD)}"
readonly BUCKET="test-bucket"
readonly ROUND_ID="dry-run"
readonly CELL_NAME="mhv27-${ROUND_ID}-r01-a1"
# Where a cell of replica r01, attempt 1, writes: runs/<round_id>/<replica>/a<attempt>/.
readonly RUN_PATH="runs/${ROUND_ID}/r01/a1"
readonly MEDIA_BUILD_ID="20261020-000000"
readonly LIBMOQ_COMMIT="c06511344b7dd4e3108d7cb11c34fa257809fc0a"
# A libmoq sha other than the receiver's default, for libmoq-default-differs.
readonly OTHER_LIBMOQ_COMMIT="1111111111111111111111111111111111111111"
# A compose build of the cell, with or without --build-arg options.
readonly COMPOSE_BUILD_PATTERN='^docker compose -f [^ ]+/docker-compose\.yml( --profile [^ ]+)* build( |$)'
# The seeds main.tf derives for replica r01 with seed_base 20261102, suites 1
# and 5 (tests/cell.tftest.hcl checks the same values).
readonly SEED_R01_S1=696829109
readonly SEED_R01_S5=549976944
readonly FAKE_CONTAINER_ID="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
# Suite 1 with every lane of benchmark/protocols.py, in the order of
# benchmark/tests/01_stable_network.yaml, and the profiles that build them.
readonly ALL_LANES="moq-obs,moq-ffmpeg,srt-obs-0,srt-obs-120,srt-ffmpeg-0,srt-ffmpeg-120,rtmp-obs,rtmp-ffmpeg,webrtc-obs,webrtc-ffmpeg"
readonly ALL_PROFILES="moq-obs,moq-ffmpeg,srt-obs,srt-ffmpeg,rtmp-obs,rtmp-ffmpeg,webrtc-obs,webrtc-ffmpeg,benchmark"
# The lanes of rate-counters: the current layout with the interceptor monitor
# counting and not capturing, one FFmpeg lane per protocol but RTMP.
readonly RATE_LANES="moq-ffmpeg,srt-ffmpeg-0,webrtc-ffmpeg"
readonly RATE_PROFILES="moq-ffmpeg,srt-ffmpeg,webrtc-ffmpeg,benchmark"
readonly OBS_PACKAGES=(obs-studio-32.2.1-fake_amd64.deb obs-moq-1.0.0-fake_amd64.deb)
# R1's harness and four of its lanes, with the profiles that build them and
# the output_dir each writes (benchmark/protocols.py at v1.2.0): two of them
# are not the lane key. The submodule commit is the gitlink of the tag.
R1_COMMIT="$(git -C "${HARNESS_REPO}" rev-parse --verify -q 'v1.2.0^{commit}')" || R1_COMMIT=""
readonly R1_COMMIT
readonly R1_SUBMODULE_COMMIT="af7356091cddca945423da261a8a81ea4431835c"
readonly R1_LANES="rtmp,srt-0,webrtc,moq-direct-inf"
readonly R1_PROFILES="rtmp,srt,webrtc-gstreamer,moq-direct,benchmark"
readonly R1_OUTPUT_DIRS="rtmp,srt-0,webrtc-gstreamer-reconnect,moq-direct-inf-desc"
readonly R1_SOURCE_NAME="moq-benchmark-${R1_COMMIT}-with-submodules.tar.gz"
# The pin of layout r1-v1.2.0, as cell-startup.sh's R1_IMAGE_PINS has it.
readonly R1_COTURN_TAG="coturn/coturn:latest"
readonly R1_COTURN_PIN="coturn/coturn@sha256:0feee4fc1f45c7c053c8fee3e1ab941b1a1b9a0429bc01e18126735410770bfd"

WORK_DIR=""
# Fixture repository -> commit to build, and the commit before it, filled in
# by make_fixtures.
declare -A FIXTURE_COMMIT=() FIXTURE_PARENT=()

main() {
  local scenarios=("$@")
  [[ ${#scenarios[@]} -gt 0 ]] || scenarios=(succeeds libmoq-default-differs wrong-commit lane-without-data already-finished
    media-build-failed build-succeeds build-wrong-builder-commit build-wrong-bundle-commit build-fails
    build-buildinfo-mismatch build-congestion-control build-congestion-control-mismatch buildinfo-missing-waived buildinfo-missing-not-waived all-lanes obs-packages-missing
    several-tests test-case-missing cpus-pinned cpus-not-on-host rate-counters queue-backlog r1-succeeds r1-no-monitor r1-without-submodules r1-pin-unavailable
    kernel-cc-bbr kernel-cc-bbr-from-extra kernel-cc-cubic kernel-cc-module-missing kernel-cc-not-applied kernel-cc-container-mismatch
    seeded seed-unsupported seed-malformed seed-missing-suite
    libmoq-pin-branch libmoq-pin-branch-waived libmoq-arg-missing libmoq-buildinfo-not-sha libmoq-buildinfo-not-sha-waived
    libmoq-cc-declared kernel-cc-libmoq-matched kernel-cc-libmoq-mismatch
    cc-observed-matched cc-observed-mismatch cc-observed-not-logged cc-observed-receiver-bbr cc-observed-undeclared
    offloads-off offloads-many media-dump media-dump-unsupported moq-binlog moq-binlog-unsupported moq-quic-stats moq-quic-stats-unsupported ffmpeg-readrate-catchup ffmpeg-readrate-catchup-unsupported offloads-container-exited offloads-unsupported offloads-record-missing offloads-still-on)

  if [[ -z "${R1_COMMIT}" ]]; then
    # The r1-* scenarios run R1's harness, the tag v1.2.0, which a checkout
    # without that release lacks: they are skipped, not failed.
    local kept=() s
    for s in "${scenarios[@]}"; do
      if is_r1_scenario "${s}"; then echo "SKIP ${s}: ${HARNESS_REPO} has no tag v1.2.0"; else kept+=("${s}"); fi
    done
    scenarios=("${kept[@]}")
    [[ ${#scenarios[@]} -gt 0 ]] || return 0
  fi
  # The scenarios write several hundred MB, more than a tmpfs such as
  # XDG_RUNTIME_DIR (often 1 GB) holds: TMPDIR, else /var/tmp, on disk.
  WORK_DIR="$(mktemp -d "${TMPDIR:-/var/tmp}/cell-dry-run.XXXXXX")"
  trap 'rm -rf "${WORK_DIR}"' EXIT
  make_fixtures

  local failures=0 scenario
  for scenario in "${scenarios[@]}"; do
    if run_scenario "${scenario}"; then
      echo "PASS ${scenario}"
    else
      echo "FAIL ${scenario}"
      failures=$((failures + 1))
    fi
  done
  [[ ${#scenarios[@]} -eq 1 ]] && print_commands "${scenarios[0]}"
  [[ ${failures} -eq 0 ]]
}

run_scenario() {
  local scenario="$1"
  local root="${WORK_DIR}/${scenario}"
  mkdir -p "${root}"
  prepare_bucket "${root}" "${scenario}"
  prepare_metadata "${root}" "${scenario}"
  install_stubs "${root}"
  prepare_cpu_sources "${root}" "${scenario}"
  prepare_proc_sys "${root}"

  env -i HOME="${root}" PATH="${root}/bin:/usr/bin:/bin" \
    CELL_ROOT="${root}/cell" APT_ETC="${root}/etc-apt" \
    METADATA_URL="http://metadata.test/computeMetadata/v1" \
    COMPUTE_API_URL="https://compute.test/compute/v1" \
    PROC_STAT="${root}/proc-stat" CGROUP_ROOT="${root}/cgroup" CPU_ONLINE="${root}/cpu-online" \
    PROC_ROOT="${root}/proc" PROC_SYS="${root}/proc-sys" NET_SAMPLE_SECONDS=0.2 QUEUE_SAMPLE_SECONDS=0.05 \
    STUB_ROOT="${root}" SCENARIO="${scenario}" \
    bash "${STARTUP_SCRIPT}" > "${root}/stdout.log" 2>&1 || true

  check_outcome "${root}" "${scenario}"
}

# Two commits per fixture repository; the scenarios build the second one.
make_fixtures() {
  local repo dir
  for repo in moq-media-builds moq-x264 moq-mpeg; do
    dir="${WORK_DIR}/fixtures/${repo}"
    git init -q "${dir}"
    echo "${repo} v1" > "${dir}/README"
    git -C "${dir}" add README
    fixture_git "${dir}" commit -q -m v1
    echo "${repo} v2" > "${dir}/README"
    fixture_git "${dir}" commit -q -am v2
    FIXTURE_COMMIT[${repo}]="$(git -C "${dir}" rev-parse HEAD)"
    FIXTURE_PARENT[${repo}]="$(git -C "${dir}" rev-parse HEAD~1)"
  done
}

fixture_git() {
  local dir="$1"
  shift
  git -C "${dir}" -c user.name=dry-run -c user.email=dry-run@example.invalid "$@"
}

is_build_scenario() {
  [[ "$1" == build-* ]]
}

is_r1_scenario() {
  [[ "$1" == r1-* ]]
}

check_outcome() {
  local root="$1" scenario="$2"
  local status="${root}/bucket/${RUN_PATH}/status.json"
  local build="${root}/bucket/media-builds/${MEDIA_BUILD_ID}"
  is_build_scenario "${scenario}" && status="${build}/status.json"
  case "${scenario}" in
    succeeds)
      expect_status "${status}" succeeded done \
        && expect_uploaded "${root}" provenance.json \
        && expect_uploaded "${root}" results/test1_Oct22_0800/moq-ffmpeg/metrics.csv \
        && expect_cpu_samples "${root}" \
        && expect_receiver_build "${root}" "$(harness_libmoq_pin)" "https://github.com/qualabs/moq5" \
        && expect_receiver_libmoq "${root}" "$(harness_libmoq_pin)" "$(harness_libmoq_pin)" \
        && [[ -f "${root}/cell/moq-benchmark/publishers/ffmpeg/dist/ffmpeg-00000000-x264-00000000-linux-x86_64.tar.gz" ]] \
        && expect_no_obs_packages "${root}" \
        && expect_unpinned "${root}" \
        && expect_pull_after_build "${root}" \
        && expect_no_image_pins "${root}" \
        && expect_no_container_deaths "${root}" \
        && expect_kernel_cc_untouched "${root}" \
        && expect_unseeded "${root}" \
        && expect_libmoq_cc "${root}" null "not compared: the media build declares no libmoq congestion control" \
        && expect_cc_observed "${root}" '.libmoq_declared == null and .moq_lanes == 1 and .counts == {"not logged": 1}'
      ;;
    libmoq-cc-declared)
      expect_status "${status}" succeeded done \
        && expect_libmoq_cc "${root}" '"cubic"' "not compared: the round sets no kernel congestion control"
      ;;
    kernel-cc-libmoq-matched)
      expect_status "${status}" succeeded done \
        && expect_kernel_cc "${root}" bbr "reno cubic bbr" "reno cubic bbr" \
        && expect_libmoq_cc "${root}" '"bbr"' matched \
        && ! grep -q 'WARNING: the media build declares libmoq congestion control' "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    kernel-cc-libmoq-mismatch)
      expect_status "${status}" succeeded done \
        && expect_kernel_cc "${root}" bbr "reno cubic bbr" "reno cubic bbr" \
        && expect_libmoq_cc "${root}" '"cubic"' mismatch \
        && grep -q 'WARNING: the media build declares libmoq congestion control cubic, the round sets the kernel.s to bbr; going on, they are independent' "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    cc-observed-matched)
      expect_status "${status}" succeeded done \
        && expect_cc_observed "${root}" '.libmoq_declared == "cubic" and .moq_lanes == 3 and .counts == {matched: 3}
             and .publisher_values == ["cubic"] and .receiver_values == []
             and (.lanes | map([.case, .lane, .status])) == [["test1_Oct22_0800", "moq-ffmpeg", "matched"],
                   ["test5-1_Oct22_0800", "moq-ffmpeg", "matched"], ["test5-2_Oct22_0800", "moq-ffmpeg", "matched"]]
             and .lanes[0].containers == [{container: "moq-ffmpeg-publisher", role: "publisher", values: ["cubic"], lines: 2}]' \
        && grep -qF 'congestion control observed in 3 MoQ lanes: matched 3; publishers cubic, receiver none' "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -q 'WARNING: .*the publisher logged libmoq congestion control' "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    cc-observed-mismatch)
      expect_status "${status}" succeeded done \
        && expect_cc_observed "${root}" '.moq_lanes == 3 and .counts == {matched: 2, mismatch: 1}
             and .publisher_values == ["bbr", "cubic"]
             and (.lanes | map(.status)) == ["matched", "matched", "mismatch"] and .lanes[2].publisher_values == ["bbr"]' \
        && grep -qF 'WARNING: test5-2_Oct22_0800/moq-ffmpeg: the publisher logged libmoq congestion control bbr, the media build declares cubic; going on' "${root}/bucket/${RUN_PATH}/cell.log" \
        && [[ "$(grep -c 'WARNING: .*the publisher logged libmoq congestion control' "${root}/bucket/${RUN_PATH}/cell.log")" -eq 1 ]]
      ;;
    cc-observed-not-logged)
      expect_status "${status}" succeeded done \
        && expect_cc_observed "${root}" '.libmoq_declared == "cubic" and .moq_lanes == 3 and .counts == {"not logged": 3}
             and .publisher_values == [] and (.lanes | all(.containers == []))' \
        && ! grep -q 'WARNING: .*the publisher logged libmoq congestion control' "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    cc-observed-receiver-bbr)
      expect_status "${status}" succeeded done \
        && expect_cc_observed "${root}" '.counts == {matched: 3} and .publisher_values == ["cubic"] and .receiver_values == ["bbr"]
             and (.lanes | all(.publisher_values == ["cubic"] and .receiver_values == ["bbr"]))
             and .lanes[0].containers == [{container: "moq-ffmpeg-publisher", role: "publisher", values: ["cubic"], lines: 2},
                                          {container: "moq-receiver", role: "receiver", values: ["bbr"], lines: 1}]' \
        && grep -qF 'congestion control observed in 3 MoQ lanes: matched 3; publishers cubic, receiver bbr' "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -q 'WARNING: .*the publisher logged libmoq congestion control' "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    cc-observed-undeclared)
      expect_status "${status}" succeeded done \
        && expect_cc_observed "${root}" '.libmoq_declared == null and .counts == {"not compared": 3} and .publisher_values == ["cubic"]' \
        && ! grep -q 'WARNING: .*the publisher logged libmoq congestion control' "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    seeded)
      expect_status "${status}" succeeded done \
        && expect_seeded "${root}"
      ;;
    seed-unsupported)
      expect_status "${status}" failed source \
        && grep -q "the round sets seed_base, but benchmark/runner.py at ${HARNESS_COMMIT} takes no --seed" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -qE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log"
      ;;
    offloads-off)
      expect_status "${status}" succeeded done \
        && expect_offloads_off "${root}"
      ;;
    offloads-container-exited)
      # The publisher gave up before the end: its interface reads
      # "container exited (251)" at the end and the run still succeeds.
      expect_status "${status}" succeeded done \
        && grep -q "offloads off on 2 interfaces, not read at the end in moq-ffmpeg-publisher/eth0 (container exited)" "${root}/bucket/${RUN_PATH}/cell.log" \
        && jq -e '.run.network_offloads.lanes[0].interfaces[0].at_end == "container exited (251)"
                  and .run.network_offloads.lanes[0].interfaces[1].at_end["generic-segmentation-offload"] == "off"' \
             "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null
      ;;
    offloads-many)
      # 400 interfaces x 11 watched features x 3 readings: run.network_offloads
      # is far past the 128 KiB the kernel takes as a single argument.
      expect_status "${status}" succeeded done \
        && [[ "$(jq -c .run.network_offloads "${root}/bucket/${RUN_PATH}/provenance.json" | wc -c)" -gt 131072 ]] \
        && jq -e '.run.network_offloads.lanes[0].interfaces | length == 400' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null
      ;;
    media-dump)
      expect_status "${status}" succeeded done \
        && [[ "$(cat "${root}/media-dump-at-benchmark" 2>/dev/null)" == "all" ]] \
        && grep -q "media dump: every test case" "${root}/bucket/${RUN_PATH}/cell.log" \
        && jq -e '.run.media_dump == true' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null
      ;;
    moq-binlog)
      expect_status "${status}" succeeded done \
        && [[ "$(cat "${root}/moq-binlog-at-benchmark" 2>/dev/null)" == "/output/binlog" ]] \
        && grep -q "moq binlog: every MoQ connection" "${root}/bucket/${RUN_PATH}/cell.log" \
        && jq -e '.run.moq_binlog == true and .run.media_dump == false' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null
      ;;
    moq-quic-stats)
      expect_status "${status}" succeeded done \
        && [[ "$(cat "${root}/moq-quic-stats-at-benchmark" 2>/dev/null)" == "1" ]] \
        && grep -q "moq quic stats: one MOQ_PQ_STATS line per MoQ service" "${root}/bucket/${RUN_PATH}/cell.log" \
        && jq -e '.run.moq_quic_stats == true and .run.moq_binlog == false' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null
      ;;
    moq-quic-stats-unsupported)
      expect_status "${status}" failed benchmark \
        && grep -q "moq_quic_stats = true, but docker-compose.yml at ${HARNESS_COMMIT} does not pass MOQ_PQ_THREADED_STATS to the benchmark service" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -q -- ' run --rm benchmark --test' "${root}/commands.log"
      ;;
    ffmpeg-readrate-catchup)
      expect_status "${status}" succeeded done \
        && [[ "$(cat "${root}/ffmpeg-readrate-catchup-at-benchmark" 2>/dev/null)" == "10" ]] \
        && grep -q "ffmpeg readrate catchup: every FFmpeg publisher catches up at 10x after a stall" "${root}/bucket/${RUN_PATH}/cell.log" \
        && jq -e '.run.ffmpeg_readrate_catchup == 10 and .run.moq_quic_stats == false' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null
      ;;
    ffmpeg-readrate-catchup-unsupported)
      expect_status "${status}" failed benchmark \
        && grep -q "ffmpeg_readrate_catchup = 10, but docker-compose.yml at ${HARNESS_COMMIT} does not pass FFMPEG_READRATE_CATCHUP to the benchmark service" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -q -- ' run --rm benchmark --test' "${root}/commands.log"
      ;;
    moq-binlog-unsupported)
      expect_status "${status}" failed benchmark \
        && grep -q "moq_binlog = true, but docker-compose.yml at ${HARNESS_COMMIT} does not pass MOQ_BINLOG_DIR to the benchmark service" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -q -- ' run --rm benchmark --test' "${root}/commands.log"
      ;;
    media-dump-unsupported)
      expect_status "${status}" failed benchmark \
        && grep -q "media_dump = true, but docker-compose.yml at ${HARNESS_COMMIT} does not pass MEDIA_DUMP to the benchmark service" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -q -- ' run --rm benchmark --test' "${root}/commands.log"
      ;;
    offloads-unsupported)
      expect_status "${status}" failed benchmark \
        && grep -q "network_offloads = off, but the harness at ${HARNESS_COMMIT} has no benchmark/offloads.py" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -q -- ' run --rm benchmark --test' "${root}/commands.log"
      ;;
    offloads-record-missing)
      expect_status "${status}" failed benchmark \
        && grep -q "test1_Oct22_0800/moq-ffmpeg/offloads.json is missing with network_offloads = off" "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    offloads-still-on)
      expect_status "${status}" failed benchmark \
        && grep -q "test1_Oct22_0800/moq-ffmpeg/offloads.json does not show every watched offload off" "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    seed-malformed)
      expect_status "${status}" failed source \
        && grep -q "malformed suite seeds '1=69x,5=1'" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -qE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log"
      ;;
    seed-missing-suite)
      expect_status "${status}" failed source \
        && grep -q "suite seeds '1=${SEED_R01_S1}' have none for test 5" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -qE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log"
      ;;
    kernel-cc-bbr)
      expect_status "${status}" succeeded done \
        && expect_kernel_cc "${root}" bbr "reno cubic bbr" "reno cubic bbr" \
        && grep -qx 'modprobe tcp_bbr' "${root}/commands.log" \
        && grep -qx 'sysctl -w net.ipv4.tcp_allowed_congestion_control=reno cubic bbr' "${root}/commands.log" \
        && ! grep -q 'linux-modules-extra' "${root}/commands.log"
      ;;
    kernel-cc-bbr-from-extra)
      expect_status "${status}" succeeded done \
        && expect_kernel_cc "${root}" bbr "reno cubic bbr" "reno cubic bbr" \
        && [[ "$(grep -n -e '^modprobe tcp_bbr$' -e 'install -yq linux-modules-extra-' "${root}/commands.log" | cut -d: -f2- | paste -sd '|' -)" \
          == "modprobe tcp_bbr|apt-get install -yq linux-modules-extra-$(uname -r)|modprobe tcp_bbr" ]]
      ;;
    kernel-cc-cubic)
      expect_status "${status}" succeeded done \
        && expect_kernel_cc "${root}" cubic "reno cubic" "reno cubic" \
        && ! grep -q '^modprobe tcp_' "${root}/commands.log" \
        && ! grep -q 'tcp_allowed_congestion_control=' "${root}/commands.log"
      ;;
    kernel-cc-module-missing)
      expect_status "${status}" failed congestion-control \
        && ! grep -q '^sysctl -w' "${root}/commands.log" \
        && ! grep -qE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log"
      ;;
    kernel-cc-not-applied)
      expect_status "${status}" failed congestion-control \
        && grep -q "net.ipv4.tcp_congestion_control reads 'cubic' after setting it to bbr" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -qE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log"
      ;;
    kernel-cc-container-mismatch)
      expect_status "${status}" failed congestion-probe \
        && grep -q "a container's network namespace has tcp_congestion_control 'cubic', not bbr" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -q -- ' run --rm benchmark ' "${root}/commands.log" \
        && jq -e '.run.kernel_congestion_control | .requested == "bbr" and .host == "bbr" and .container == "cubic"' \
          "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null
      ;;
    cpus-pinned)
      expect_status "${status}" succeeded done && expect_pinned "${root}" ;;
    queue-backlog)
      expect_status "${status}" succeeded done \
        && expect_interface_counters "${root}" $(rate_lane_dirs) \
        && expect_queue_samples "${root}" $(rate_lane_dirs)
      ;;
    rate-counters)
      expect_status "${status}" succeeded done \
        && expect_interface_counters "${root}" $(rate_lane_dirs) \
        && expect_no_queue_samples "${root}" \
        && expect_no_pcaps "${root}" \
        && expect_pinned "${root}" \
        && expect_no_image_pins "${root}"
      ;;
    cpus-not-on-host)
      expect_status "${status}" failed pinning \
        && grep -q 'PUBLISHER_CPUSET=1-5 names CPU 4, but this host.s online CPUs are 0-3' "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -qE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log" \
        && ! grep -q -- ' run --rm benchmark ' "${root}/commands.log"
      ;;
    all-lanes)
      expect_status "${status}" succeeded done \
        && expect_all_lanes "${root}" \
        && expect_obs_packages "${root}"
      ;;
    obs-packages-missing)
      expect_status "${status}" failed media-build \
        && grep -q 'has no obs-studio-\*\.deb' "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    several-tests)
      expect_status "${status}" succeeded done && expect_several_tests "${root}" ;;
    test-case-missing)
      expect_status "${status}" failed benchmark \
        && jq -e '.test == "5"' "${status}" >/dev/null \
        && ! grep -q -- '--test 7 ' "${root}/commands.log"
      ;;
    libmoq-default-differs)
      expect_status "${status}" succeeded done \
        && expect_receiver_build "${root}" "${OTHER_LIBMOQ_COMMIT}" "https://github.com/qualabs/moq5" \
        && expect_receiver_libmoq "${root}" "$(harness_libmoq_pin)" "${OTHER_LIBMOQ_COMMIT}"
      ;;
    libmoq-pin-branch | libmoq-pin-branch-waived)
      expect_status "${status}" succeeded done \
        && expect_receiver_build "${root}" "$(harness_libmoq_pin)" "https://github.com/qualabs/moq5" \
        && expect_receiver_libmoq "${root}" benchmark-system "$(harness_libmoq_pin)" \
        && grep -qF "libmoq: the receiver is built with $(harness_libmoq_pin) from https://github.com/qualabs/moq5, BUILDINFO.md's (subscribers/moq/Dockerfile defaults to 'benchmark-system')" "${root}/bucket/${RUN_PATH}/cell.log"
      ;;
    libmoq-arg-missing)
      expect_status "${status}" failed media-build \
        && grep -qF "subscribers/moq/Dockerfile declares no ARG LIBMOQ_COMMIT, so the receiver would ignore --build-arg LIBMOQ_COMMIT" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -qE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log"
      ;;
    libmoq-buildinfo-not-sha)
      expect_status "${status}" failed media-build \
        && grep -qF "BUILDINFO.md's libmoq row has 'benchmark-system', not a 40-hex commit sha, so which libmoq the receiver must build is unknown" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -qE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log"
      ;;
    libmoq-buildinfo-not-sha-waived)
      expect_status "${status}" succeeded done \
        && expect_receiver_build_without_args "${root}" \
        && jq -e --arg pin "$(harness_libmoq_pin)" '.builds.buildinfo == "present" and .builds.libmoq_verified == false
                  and .builds.libmoq_check == "waived: BUILDINFO.md'"'"'s libmoq commit is not a sha"
                  and .builds.libmoq_dockerfile_default == $pin and .builds.libmoq_built == "benchmark-system"
                  and .builds.libmoq_receiver == null and .builds.libmoq_repo == "https://github.com/qualabs/moq5"
                  and .builds.buildinfo_waiver == "test waiver, smoke only"' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null
      ;;
    buildinfo-missing-waived)
      expect_status "${status}" succeeded done \
        && expect_receiver_build_without_args "${root}" \
        && jq -e '.builds.buildinfo == "missing" and .builds.libmoq_verified == false
                  and .builds.libmoq_check == "waived: no BUILDINFO.md" and .builds.libmoq_receiver == null
                  and .builds.buildinfo_waiver == "test waiver, smoke only"
                  and .run.cpu_pinning == "unpinned"' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
        && [[ ! -e "${root}/bucket/media-builds/${MEDIA_BUILD_ID}/BUILDINFO.md" ]]
      ;;
    buildinfo-missing-not-waived) expect_status "${status}" failed media-build ;;
    wrong-commit)      expect_status "${status}" failed source ;;
    lane-without-data) expect_status "${status}" failed benchmark ;;
    already-finished)  ! grep -q 'docker compose' "${root}/commands.log" ;;
    media-build-failed) expect_status "${status}" failed media-build ;;
    build-succeeds)
      expect_status "${status}" succeeded done \
        && expect_build_uploaded "${build}" \
        && expect_build_invocation "${root}" \
        && ! grep -q '^docker compose -f' "${root}/commands.log"
      ;;
    build-wrong-builder-commit | build-wrong-bundle-commit)
      expect_status "${status}" failed sources && expect_no_build_output "${build}" ;;
    build-fails)              expect_status "${status}" failed build && expect_no_build_output "${build}" ;;
    build-buildinfo-mismatch) expect_status "${status}" failed verify && expect_no_build_output "${build}" ;;
    build-congestion-control)
      expect_status "${status}" succeeded done \
        && expect_build_uploaded "${build}" \
        && grep -q '^docker run --rm --platform linux/amd64 .* -e MOQ_CONGESTION_CONTROL=bbr1 ' "${root}/commands.log" \
        && grep -qF "BUILDINFO.md: QUIC congestion control bbr1" "${root}/bucket/media-builds/${MEDIA_BUILD_ID}/cell.log"
      ;;
    build-congestion-control-mismatch)
      expect_status "${status}" failed verify \
        && grep -qF "BUILDINFO.md declares libmoq congestion control 'bbr', the round asked for bbr1" "${root}/bucket/media-builds/${MEDIA_BUILD_ID}/cell.log" \
        && expect_no_build_output "${build}" ;;
    r1-succeeds)
      expect_status "${status}" succeeded done \
        && expect_r1_run "${root}" \
        && expect_interface_counters "${root}" $(r1_lane_dirs) \
        && expect_pcaps "${root}" \
        && expect_pull_after_build "${root}" \
        && expect_r1_image_pins "${root}" \
        && expect_container_deaths "${root}"
      ;;
    r1-no-monitor)
      expect_status "${status}" succeeded done \
        && expect_r1_run "${root}" \
        && ! grep -q '^nsenter ' "${root}/commands.log" \
        && ! grep -q 'install -yq tcpdump' "${root}/commands.log" \
        && [[ -z "$(find "${root}/bucket/${RUN_PATH}/results" -name 'interceptor-*')" ]] \
        && jq -e '.run.interceptor_monitor == {interface_counters: {enabled: false, interval_seconds: 0.2, lane_files: 0},
                  pcap: {enabled: false, interface: "publisher-net", snaplen: 128, lane_files: 0},
                  queue_backlog: {enabled: false, interface: "server-net", interval_seconds: 0.05, lane_files: 0}}' \
          "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null
      ;;
    r1-without-submodules)
      expect_status "${status}" failed source \
        && grep -q "harness layout r1-v1.2.0 needs moq/Cargo.toml, which ${R1_SOURCE_NAME} lacks" "${root}/bucket/${RUN_PATH}/cell.log" \
        && ! grep -qE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log"
      ;;
    r1-pin-unavailable)
      expect_status "${status}" failed pull \
        && grep -q "^docker pull ${R1_COTURN_PIN}$" "${root}/commands.log" \
        && ! grep -q '^docker tag ' "${root}/commands.log" \
        && ! grep -q -- ' run --rm benchmark ' "${root}/commands.log"
      ;;
    *) echo "unknown scenario ${scenario}" >&2; return 1 ;;
  esac && grep -q '^curl -fsS -X DELETE .*/projects/test-project/zones/us-central1-b/instances/'"${CELL_NAME}"'$' "${root}/commands.log"
}

# Each suite runs with its own seed from the metadata, and the provenance
# records seed_base and each suite's seed in the test timeline.
expect_seeded() {
  local root="$1" invocations
  invocations="$(grep -o -- ' run --rm benchmark --test .*$' "${root}/commands.log" | paste -sd '|' -)"
  [[ "${invocations}" == " run --rm benchmark --test 1 --protocols moq-ffmpeg --seed ${SEED_R01_S1}| run --rm benchmark --test 5 --protocols moq-ffmpeg --seed ${SEED_R01_S5}" ]] \
    || { echo "  orchestrator invocations: ${invocations}" >&2; return 1; }
  jq -e --argjson s1 "${SEED_R01_S1}" --argjson s5 "${SEED_R01_S5}" \
    '.run.seed_base == 20261102 and (.run.test_timeline | map({test, seed}) == [{test: "1", seed: $s1}, {test: "5", seed: $s5}])' \
    "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance seeds: $(jq -c '{seed_base: .run.seed_base, timeline: .run.test_timeline}' "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# With network_offloads = off the orchestrator got NETWORK_OFFLOADS=off, the
# cell checked every lane's record and the provenance carries its watched
# features, before and after.
expect_offloads_off() {
  local root="$1" provenance="$1/bucket/${RUN_PATH}/provenance.json"
  [[ "$(cat "${root}/network-offloads-at-benchmark" 2>/dev/null)" == "off" ]] \
    || { echo "  the orchestrator did not get NETWORK_OFFLOADS=off" >&2; return 1; }
  grep -q "test1_Oct22_0800/moq-ffmpeg: offloads off on 1 interfaces" "${root}/bucket/${RUN_PATH}/cell.log" \
    || { echo "  the cell did not check the lane's offloads.json" >&2; return 1; }
  jq -e '.run.network_offloads.requested == "off"
         and (.run.network_offloads.lanes | map(.lane) == ["test1_Oct22_0800/moq-ffmpeg"])
         and .run.network_offloads.lanes[0].interfaces[0].before["generic-segmentation-offload"] == "on"
         and .run.network_offloads.lanes[0].interfaces[0].after["generic-segmentation-offload"] == "off"
         and (.run.network_offloads.lanes[0].interfaces[0].after | has("rx-checksumming") | not)' \
    "${provenance}" >/dev/null \
    || { echo "  provenance network_offloads: $(jq -c .run.network_offloads "${provenance}")" >&2; return 1; }
  expect_uploaded "${root}" results/test1_Oct22_0800/moq-ffmpeg/offloads.json
}

# Without seed_base no --seed is passed and the provenance says so.
expect_unseeded() {
  local root="$1"
  ! grep -q -- '--seed' "${root}/commands.log" || { echo "  a --seed was passed" >&2; return 1; }
  jq -e '.run.seed_base == null and all(.run.test_timeline[]; .seed == null)' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance seeds: $(jq -c '{seed_base: .run.seed_base, timeline: .run.test_timeline}' "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# expect_kernel_cc ROOT CC AVAILABLE ALLOWED -- the kernel's congestion control
# was set before anything of the harness was fetched or built, a container's
# namespace was probed after the pull and before the first lane, and the
# provenance carries what was asked and what the kernel read back.
expect_kernel_cc() {
  local root="$1" cc="$2" available="$3" allowed="$4" set fetch probe pull run
  set="$(grep -n -- "^sysctl -w net.ipv4.tcp_congestion_control=${cc}$" "${root}/commands.log" | cut -d: -f1)"
  fetch="$(grep -n -- 'storage cp gs://test-bucket/sources/' "${root}/commands.log" | head -n 1 | cut -d: -f1)"
  pull="$(grep -n -- ' pull --ignore-buildable$' "${root}/commands.log" | cut -d: -f1)"
  probe="$(grep -n -- ' --profile benchmark run --rm -T --no-deps --entrypoint cat benchmark /proc/sys/net/ipv4/tcp_congestion_control$' "${root}/commands.log" | cut -d: -f1)"
  run="$(grep -n -- ' run --rm benchmark ' "${root}/commands.log" | head -n 1 | cut -d: -f1)"
  [[ -n "${set}" && -n "${fetch}" && -n "${pull}" && -n "${probe}" && -n "${run}" && "${set}" -lt "${fetch}" && "${pull}" -lt "${probe}" && "${probe}" -lt "${run}" ]] \
    || { echo "  sysctl at line ${set:-none}, source fetch at ${fetch:-none}, pull at ${pull:-none}, probe at ${probe:-none}, first run at ${run:-none}" >&2; return 1; }
  jq -e --arg cc "${cc}" --arg available "${available}" --arg allowed "${allowed}" \
    '.run.kernel_congestion_control == {requested: $cc, host: $cc, container: $cc, available: $available, allowed: $allowed,
                                        applies_to: "TCP lanes only (RTMP)"}' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance kernel_congestion_control: $(jq -c .run.kernel_congestion_control "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# expect_cc_observed ROOT FILTER -- run.congestion_control_observed of the
# provenance passes the jq FILTER. Only the MoQ lanes are in it: the SRT
# lane's run.log of cc-observed-* carries a line too, which must be skipped.
expect_cc_observed() {
  jq -e ".run.congestion_control_observed | $2" "$1/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance congestion_control_observed: $(jq -c .run.congestion_control_observed "$1/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# expect_receiver_build ROOT COMMIT REPO -- the cell ran one compose build,
# with the build-args that make the receiver fetch libmoq COMMIT from REPO, and
# no other compose command that builds.
expect_receiver_build() {
  local root="$1" builds
  builds="$(grep -E -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log")" || { echo "  no compose build" >&2; return 1; }
  [[ "$(wc -l <<< "${builds}")" -eq 1 && "${builds}" == *" build --build-arg LIBMOQ_COMMIT=$2 --build-arg LIBMOQ_REPO=$3" ]] \
    || { echo "  compose build: ${builds}" >&2; return 1; }
  expect_no_other_build "${root}"
}

# expect_receiver_build_without_args ROOT -- one compose build, without any
# --build-arg: the receiver builds its Dockerfile's default libmoq.
expect_receiver_build_without_args() {
  local root="$1" builds
  builds="$(grep -E -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log")" || { echo "  no compose build" >&2; return 1; }
  [[ "$(wc -l <<< "${builds}")" -eq 1 && "${builds}" == *" build" ]] || { echo "  compose build: ${builds}" >&2; return 1; }
  expect_no_other_build "${root}"
}

expect_no_other_build() {
  ! grep -E -- '^docker (compose .* )?(up|run) .*--build( |$)' "$1/commands.log" \
    || { echo "  a compose command rebuilds" >&2; return 1; }
}

# expect_receiver_libmoq ROOT DEFAULT COMMIT -- the provenance records the
# receiver's Dockerfile default and COMMIT as BUILDINFO.md's libmoq, the
# build-arg passed and verified.
expect_receiver_libmoq() {
  jq -e --arg default "$2" --arg commit "$3" '.builds.buildinfo == "present" and .builds.libmoq_verified == true
      and .builds.libmoq_check == "receiver built with the media build'"'"'s libmoq"
      and .builds.libmoq_dockerfile_default == $default and .builds.libmoq_built == $commit
      and .builds.libmoq_receiver == $commit and .builds.libmoq_repo == "https://github.com/qualabs/moq5"
      and .builds.buildinfo_waiver == null and (.builds | has("libmoq_pinned") | not)' "$1/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance builds: $(jq -c '.builds | with_entries(select(.key | startswith("libmoq") or . == "buildinfo_waiver"))' "$1/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# expect_libmoq_cc ROOT CC_JSON CONSISTENCY -- the provenance names the media
# build and records the libmoq congestion control its BUILDINFO.md declares
# (null without the line) and how it compares with the kernel's.
expect_libmoq_cc() {
  local root="$1" cc="$2" consistency="$3"
  jq -e --arg id "${MEDIA_BUILD_ID}" --argjson cc "${cc}" --arg consistency "${consistency}" \
    '.builds.media_build_id == $id and .builds.libmoq_congestion_control == $cc
     and .builds.congestion_control_consistency == $consistency' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance builds: $(jq -c '.builds | {media_build_id, libmoq_congestion_control, congestion_control_consistency}' "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# Without kernel_congestion_control the kernel is left alone, nothing is
# probed, and the provenance records the kernel's own default.
expect_kernel_cc_untouched() {
  local root="$1"
  ! grep -qE '^(sysctl|modprobe tcp_)' "${root}/commands.log" || { echo "  the kernel's congestion control was touched" >&2; return 1; }
  ! grep -q -- '--entrypoint cat benchmark' "${root}/commands.log" || { echo "  a container was probed" >&2; return 1; }
  jq -e '.run.kernel_congestion_control == {requested: null, host: "cubic", container: null, available: "reno cubic",
                                            allowed: "reno cubic", applies_to: "TCP lanes only (RTMP)"}' \
    "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance kernel_congestion_control: $(jq -c .run.kernel_congestion_control "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# An R1 run builds R1's profiles, fetches no media build, reads each lane's
# results from the directory report.json names for it, and records the layout
# and the submodule in the provenance.
expect_r1_run() {
  local root="$1" provenance="$1/bucket/${RUN_PATH}/provenance.json" profile dir
  ! grep -q 'media-builds' "${root}/commands.log" || { echo "  an R1 cell touched the media builds" >&2; return 1; }
  [[ ! -e "${root}/cell/moq-benchmark/publishers/ffmpeg" ]] || { echo "  an R1 cell made publishers/ffmpeg/" >&2; return 1; }
  local build_line
  build_line="$(grep -E -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log")" || { echo "  no compose build" >&2; return 1; }
  [[ "${build_line}" == *" build" ]] || { echo "  an R1 compose build got build-args: ${build_line}" >&2; return 1; }
  for profile in ${R1_PROFILES//,/ }; do
    [[ " ${build_line} " == *" --profile ${profile} "* ]] || { echo "  compose build lacks --profile ${profile}" >&2; return 1; }
  done
  for dir in ${R1_OUTPUT_DIRS//,/ }; do
    expect_uploaded "${root}" "results/test1_Oct22_0800/${dir}/metrics.csv" || return 1
    grep -q "test1_Oct22_0800/${dir}: 1 frames in metrics.csv" "${root}/bucket/${RUN_PATH}/cell.log" \
      || { echo "  the cell did not check ${dir}/metrics.csv" >&2; return 1; }
  done
  jq -e --arg commit "${R1_COMMIT}" --arg submodule "${R1_SUBMODULE_COMMIT}" \
    '.code.harness_commit == $commit and .code.harness_layout == "r1-v1.2.0"
     and .code.submodules == [{path: "moq", commit: $submodule, url: "https://github.com/qualabs/moq"}]
     and .builds == "not-applicable" and .run.cpu_pinning == "unpinned"' "${provenance}" >/dev/null \
    || { echo "  provenance: $(jq -c '{code: (.code | del(.images)), builds, pinning: .run.cpu_pinning}' "${provenance}")" >&2; return 1; }
}

# The registry images are pulled once, after the build and before the first
# lane, for the profiles built.
expect_pull_after_build() {
  local root="$1" build pull run
  build="$(grep -nE -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log" | cut -d: -f1)"
  pull="$(grep -n -- ' pull --ignore-buildable$' "${root}/commands.log" | cut -d: -f1)"
  run="$(grep -n -- ' run --rm benchmark ' "${root}/commands.log" | head -n 1 | cut -d: -f1)"
  [[ -n "${build}" && -n "${pull}" && -n "${run}" && "${build}" -lt "${pull}" && "${pull}" -lt "${run}" ]] \
    || { echo "  compose build at line ${build:-none}, pull at ${pull:-none}, first run at ${run:-none}" >&2; return 1; }
  [[ "$(grep -E -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log" | sed -E 's/ build( .*)?$//')" == "$(grep -- ' pull --ignore-buildable$' "${root}/commands.log" | sed 's/ pull --ignore-buildable$//')" ]] \
    || { echo "  compose pull does not take the profiles of the build" >&2; return 1; }
}

# Outside layout r1-v1.2.0 nothing is retagged.
expect_no_image_pins() {
  local root="$1"
  ! grep -q -E '^docker (pull|tag) ' "${root}/commands.log" || { echo "  a current-layout cell pulled or tagged an image" >&2; return 1; }
  jq -e '.code.image_pins == {}' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance image_pins: $(jq -c .code.image_pins "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# In layout r1-v1.2.0 coturn's tag points at the pinned digest from after the
# compose pull, which would move it back, to before the first lane, and the
# provenance says so.
expect_r1_image_pins() {
  local root="$1" pull pin tag run
  pull="$(grep -n -- ' pull --ignore-buildable$' "${root}/commands.log" | cut -d: -f1)"
  pin="$(grep -n "^docker pull ${R1_COTURN_PIN}$" "${root}/commands.log" | cut -d: -f1)"
  tag="$(grep -n "^docker tag ${R1_COTURN_PIN} ${R1_COTURN_TAG}$" "${root}/commands.log" | cut -d: -f1)"
  run="$(grep -n -- ' run --rm benchmark ' "${root}/commands.log" | head -n 1 | cut -d: -f1)"
  [[ -n "${pull}" && -n "${pin}" && -n "${tag}" && -n "${run}" && "${pull}" -lt "${pin}" && "${pin}" -lt "${tag}" && "${tag}" -lt "${run}" ]] \
    || { echo "  compose pull at line ${pull:-none}, digest pull at ${pin:-none}, tag at ${tag:-none}, first run at ${run:-none}" >&2; return 1; }
  jq -e --arg tag "${R1_COTURN_TAG}" --arg pin "${R1_COTURN_PIN}" '.code.image_pins == {($tag): $pin}' \
    "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance image_pins: $(jq -c .code.image_pins "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# r1-succeeds kills two containers in its webrtc lane, besides one that exits
# 0: the coturn log reaches the bucket under that lane's name, with docker's
# timestamps; the container whose log docker cannot give is in the index with
# log_saved false, and the run still succeeds.
expect_container_deaths() {
  local root="$1" deaths="$1/bucket/${RUN_PATH}/container-deaths" lane="test1_Oct22_0800.webrtc-gstreamer-reconnect" log
  [[ "$(cut -d, -f2- "${deaths}/deaths.csv" 2>/dev/null | sed 's/,[^,]*$//' | paste -sd '|' -)" \
      == "lane,container,exit_code,log_saved|test1_Oct22_0800/webrtc-gstreamer-reconnect,webrtc-gstreamer-turn,255,true|test1_Oct22_0800/webrtc-gstreamer-reconnect,vanished-container,137,false" ]] \
    || { echo "  container-deaths/deaths.csv: $(cat "${deaths}/deaths.csv" 2>/dev/null || echo missing)" >&2; return 1; }
  log="$(find "${deaths}" -name "*_${lane}_webrtc-gstreamer-turn_exit255.log")"
  grep -q '^2026-10-27T12:00:00.000000000Z 0: : ERROR: cannot bind' "${log}" 2>/dev/null \
    && grep -q '^2026-10-27T12:00:00.100000000Z fake stderr line$' "${log}" \
    || { echo "  the coturn log is missing or lacks its lines: '${log}'" >&2; return 1; }
  grep -q '^docker logs --timestamps webrtc-gstreamer-turn$' "${root}/commands.log" \
    && ! grep -q '^docker logs --timestamps network-interceptor$' "${root}/commands.log" \
    || { echo "  docker logs was not asked for exactly the non-zero exits" >&2; return 1; }
  jq -e '.run.container_deaths == 2' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance container_deaths: $(jq -c .run.container_deaths "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

expect_no_container_deaths() {
  local root="$1"
  [[ ! -e "${root}/bucket/${RUN_PATH}/container-deaths" ]] || { echo "  container-deaths/ uploaded without a death" >&2; return 1; }
  grep -q '^docker events --filter type=container --filter event=die ' "${root}/commands.log" \
    || { echo "  the death watcher did not run" >&2; return 1; }
  jq -e '.run.container_deaths == 0' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance container_deaths: $(jq -c .run.container_deaths "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# expect_interface_counters ROOT LANE_DIR... -- every lane directory given,
# relative to results/, carries the interceptor's counters, sampled at least
# twice, with both interfaces named by their network and the publisher's bytes
# growing between the first and the last sample; and the provenance counts
# exactly those lane files.
expect_interface_counters() {
  local root="$1" dir csv first last
  shift
  for dir in "$@"; do
    csv="${root}/bucket/${RUN_PATH}/results/${dir}/interceptor-net.csv"
    [[ "$(head -n 1 "${csv}" 2>/dev/null)" == "ts_us,interface,role,rx_bytes,rx_packets,tx_bytes,tx_packets" ]] \
      || { echo "  ${dir}/interceptor-net.csv missing or without its header" >&2; return 1; }
    [[ "$(grep -c ',eth0,publisher-net,' "${csv}")" -ge 2 && "$(grep -c ',eth1,server-net,' "${csv}")" -ge 2 ]] \
      || { echo "  ${dir}/interceptor-net.csv has fewer than two samples per interface" >&2; return 1; }
    first="$(grep ',eth0,' "${csv}" | head -n 1 | cut -d, -f4)"
    last="$(grep ',eth0,' "${csv}" | tail -n 1 | cut -d, -f4)"
    [[ "${last}" -gt "${first}" ]] || { echo "  ${dir}: eth0 rx_bytes went from ${first} to ${last}" >&2; return 1; }
  done
  jq -e --argjson files "$#" '.run.interceptor_monitor.interface_counters == {enabled: true, interval_seconds: 0.2, lane_files: $files}' \
    "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance monitor: $(jq -c .run.interceptor_monitor "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# tcpdump ran once per lane, in the interceptor's namespace, on its
# publisher-side interface, into that lane's results directory.
expect_pcaps() {
  local root="$1" dir
  grep -q 'apt-get install -yq tcpdump' "${root}/commands.log" || { echo "  tcpdump not installed" >&2; return 1; }
  [[ "$(grep -c '^nsenter -t [0-9]* -n tcpdump -i eth0 -s 128 -U -Z root -n -q -w ' "${root}/commands.log")" -eq 4 ]] \
    || { echo "  tcpdump runs: $(grep -c 'tcpdump' "${root}/commands.log")" >&2; return 1; }
  for dir in ${R1_OUTPUT_DIRS//,/ }; do
    expect_uploaded "${root}" "results/test1_Oct22_0800/${dir}/interceptor-publisher-net.pcap" || return 1
  done
  jq -e '.run.interceptor_monitor.pcap == {enabled: true, interface: "publisher-net", snaplen: 128, lane_files: 4}' \
    "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance pcap: $(jq -c .run.interceptor_monitor.pcap "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# R1's lane directories under results/, for its one test case.
r1_lane_dirs() {
  local dir
  for dir in ${R1_OUTPUT_DIRS//,/ }; do echo "test1_Oct22_0800/${dir}"; done
}

# With measure_queue_backlog, every lane's interceptor-qdisc.jsonl holds
# samples of tc -s -j qdisc on the server-side interface (eth1), one JSON
# object per line, and the provenance counts the files.
expect_queue_samples() {
  local root="$1" dir jsonl
  shift
  for dir in "$@"; do
    jsonl="${root}/bucket/${RUN_PATH}/results/${dir}/interceptor-qdisc.jsonl"
    [[ "$(wc -l < "${jsonl}" 2>/dev/null)" -ge 2 ]] \
      || { echo "  ${dir}/interceptor-qdisc.jsonl missing or with fewer than two samples" >&2; return 1; }
    jq -e -s 'all(.[]; (.ts_us | type) == "number" and .interface == "eth1"
                      and (.qdiscs | map(.kind)) == ["htb", "netem"] and .qdiscs[1].backlog == 1514)' "${jsonl}" >/dev/null \
      || { echo "  ${dir}/interceptor-qdisc.jsonl: $(head -n 1 "${jsonl}")" >&2; return 1; }
  done
  grep -q '^nsenter -t [0-9]* -n tc -s -j qdisc show dev eth1$' "${root}/commands.log" \
    || { echo "  tc -s -j qdisc never ran in the interceptor's namespace" >&2; return 1; }
  jq -e --argjson files "$#" '.run.interceptor_monitor.queue_backlog
      == {enabled: true, interface: "server-net", interval_seconds: 0.05, lane_files: $files}' \
    "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance queue_backlog: $(jq -c .run.interceptor_monitor.queue_backlog "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# Without measure_queue_backlog no tc runs and no lane has samples.
expect_no_queue_samples() {
  local root="$1"
  ! grep -q '^nsenter .* tc ' "${root}/commands.log" || { echo "  tc ran without measure_queue_backlog" >&2; return 1; }
  [[ -z "$(find "${root}/bucket/${RUN_PATH}/results" -name interceptor-qdisc.jsonl 2>/dev/null)" ]] \
    || { echo "  queue samples without measure_queue_backlog" >&2; return 1; }
  jq -e '.run.interceptor_monitor.queue_backlog.enabled == false' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance queue_backlog: $(jq -c .run.interceptor_monitor.queue_backlog "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# The lane directories of rate-counters under results/: every lane of
# RATE_LANES in every test case of suites 1 and 5.
rate_lane_dirs() {
  local case_dir lane
  for case_dir in test1_Oct22_0800 test5-1_Oct22_0800 test5-2_Oct22_0800; do
    for lane in ${RATE_LANES//,/ }; do echo "${case_dir}/${lane}"; done
  done
}

# A run with the counters but no capture installs no tcpdump, leaves no pcap
# anywhere and records the capture as off.
expect_no_pcaps() {
  local root="$1" pcaps
  ! grep -q 'install -yq tcpdump' "${root}/commands.log" || { echo "  tcpdump installed without capture_pcap" >&2; return 1; }
  ! grep -q '^nsenter .* tcpdump ' "${root}/commands.log" || { echo "  tcpdump ran without capture_pcap" >&2; return 1; }
  pcaps="$(find "${root}/bucket/${RUN_PATH}" "${root}/cell/moq-benchmark/benchmark/results" -name '*.pcap' 2>/dev/null)"
  [[ -z "${pcaps}" ]] || { echo "  pcap files: ${pcaps}" >&2; return 1; }
  jq -e '.run.interceptor_monitor.pcap == {enabled: false, interface: "publisher-net", snaplen: 128, lane_files: 0}' \
    "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance pcap: $(jq -c .run.interceptor_monitor.pcap "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# Each suite of SEVERAL_TESTS runs once, in order, on its lanes; suite 5 has
# two test cases, so it leaves two result directories; the provenance lists the
# tests and when each started and ended.
expect_several_tests() {
  local root="$1" invocations
  invocations="$(grep -o -- ' run --rm benchmark --test [0-9]* --protocols [^ ]*$' "${root}/commands.log" | paste -sd '|' -)"
  [[ "${invocations}" == " run --rm benchmark --test 1 --protocols moq-ffmpeg| run --rm benchmark --test 5 --protocols moq-ffmpeg| run --rm benchmark --test 7 --protocols moq-ffmpeg" ]] \
    || { echo "  orchestrator invocations: ${invocations}" >&2; return 1; }
  local case_dir
  for case_dir in test1_Oct22_0800 test5-1_Oct22_0800 test5-2_Oct22_0800 test7_Oct22_0800; do
    expect_uploaded "${root}" "results/${case_dir}/moq-ffmpeg/metrics.csv" || return 1
  done
  jq -e '.run.tests == ["1", "5", "7"] and (.run.test_timeline | map(.test) == ["1", "5", "7"])
         and all(.run.test_timeline[]; .start != null and .end != null)
         and .round == {round_id: "dry-run", replica: "r01", attempt: 1}' \
    "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance lacks the tests: $(jq -c '{round, run}' "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# The allocation of cpus-pinned, as the round file would give it.
readonly PINNED_ENV=$'PUBLISHER_CPUSET=1-5\nSUBSCRIBER_CPUSET=6\nHOUSEKEEPING_CPUSET=7'
readonly PINNED_X264_THREADS=5

# When the orchestrator starts, the checkout has the cpusets in .env, where
# compose reads them, and encoding.env differs from the archived one in the
# VIDEO_X264_THREADS line alone; the provenance has the allocation and the
# sha256 of the encoding.env the publishers read.
expect_pinned() {
  local root="$1" checkout="$1/cell/moq-benchmark"
  [[ "$(cat "${root}/env-at-benchmark" 2>/dev/null)" == "${PINNED_ENV}" ]] \
    || { echo "  .env at the orchestrator's start: $(cat "${root}/env-at-benchmark" 2>/dev/null || echo none)" >&2; return 1; }
  local changed
  changed="$(diff <(git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:publishers/encoding.env") "${root}/encoding-env-at-benchmark" | grep '^[<>]' | paste -sd '|' -)"
  [[ "${changed}" == "< VIDEO_X264_THREADS=|> VIDEO_X264_THREADS=${PINNED_X264_THREADS}" ]] \
    || { echo "  encoding.env at the orchestrator's start differs by: ${changed:-nothing}" >&2; return 1; }
  jq -e --arg sha256 "$(sha256sum "${checkout}/publishers/encoding.env" | cut -d' ' -f1)" --argjson threads "${PINNED_X264_THREADS}" \
    '.run.cpu_pinning == {publisher_cpuset: "1-5", subscriber_cpuset: "6", housekeeping_cpuset: "7",
                          video_x264_threads: $threads, encoding_env_sha256: $sha256, host_online_cpus: "0-7"}' \
    "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance cpu_pinning: $(jq -c .run.cpu_pinning "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# A round without pinning writes no .env, leaves encoding.env as archived and
# says unpinned in the provenance.
expect_unpinned() {
  local root="$1"
  [[ ! -e "${root}/env-at-benchmark" ]] || { echo "  an unpinned run has a .env" >&2; return 1; }
  cmp -s <(git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:publishers/encoding.env") "${root}/encoding-env-at-benchmark" \
    || { echo "  an unpinned run changed encoding.env" >&2; return 1; }
  jq -e '.run.cpu_pinning == "unpinned"' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance cpu_pinning: $(jq -c .run.cpu_pinning "${root}/bucket/${RUN_PATH}/provenance.json")" >&2; return 1; }
}

# A run without OBS profiles neither needs nor fetches the OBS packages.
expect_no_obs_packages() {
  local root="$1"
  ! compgen -G "${root}/cell/moq-benchmark/publishers/obs/dist/*.deb" >/dev/null \
    || { echo "  OBS packages fetched for a run without OBS profiles" >&2; return 1; }
  jq -e '.builds.obs_packages_sha256 == {}' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance lists OBS packages for a run without OBS profiles" >&2; return 1; }
}

# Each OBS package lands where publishers/obs/Dockerfile copies it from, and
# the provenance carries the sha256 of the very file the bucket holds.
expect_obs_packages() {
  local root="$1" package expected
  for package in "${OBS_PACKAGES[@]}"; do
    cmp -s "${root}/bucket/media-builds/${MEDIA_BUILD_ID}/${package}" "${root}/cell/moq-benchmark/publishers/obs/dist/${package}" \
      || { echo "  publishers/obs/dist/${package} is not the bucket's" >&2; return 1; }
    expected="$(sha256sum "${root}/bucket/media-builds/${MEDIA_BUILD_ID}/${package}" | cut -d' ' -f1)"
    jq -e --arg name "${package}" --arg sha256 "${expected}" '.builds.obs_packages_sha256[$name] == $sha256' \
      "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
      || { echo "  provenance lacks the sha256 of ${package}" >&2; return 1; }
  done
}

# Every profile is built, the orchestrator gets every lane, and every lane's
# metrics.csv reaches the bucket.
expect_all_lanes() {
  local root="$1" profile lane
  local build_line
  build_line="$(grep -E -- "${COMPOSE_BUILD_PATTERN}" "${root}/commands.log")" || { echo "  no compose build" >&2; return 1; }
  for profile in ${ALL_PROFILES//,/ }; do
    [[ " ${build_line} " == *" --profile ${profile} "* ]] || { echo "  compose build lacks --profile ${profile}" >&2; return 1; }
  done
  grep -q -- " run --rm benchmark --test 1 --protocols ${ALL_LANES}$" "${root}/commands.log" \
    || { echo "  the orchestrator did not get --protocols ${ALL_LANES}" >&2; return 1; }
  for lane in ${ALL_LANES//,/ }; do
    expect_uploaded "${root}" "results/test1_Oct22_0800/${lane}/metrics.csv" || return 1
  done
  jq -e '.run.lanes | length == 10' "${root}/bucket/${RUN_PATH}/provenance.json" >/dev/null \
    || { echo "  provenance does not list 10 lanes" >&2; return 1; }
}

expect_build_uploaded() {
  local build="$1" file
  for file in BUILDINFO.md SHA256SUMS cell.log \
    "ffmpeg-${FIXTURE_COMMIT[moq-mpeg]:0:8}-x264-${FIXTURE_COMMIT[moq-x264]:0:8}-linux-x86_64.tar.gz"; do
    [[ -f "${build}/${file}" ]] || { echo "  media-builds/${MEDIA_BUILD_ID}/${file} not uploaded" >&2; return 1; }
  done
  (cd "${build}" && sha256sum --quiet -c SHA256SUMS) || { echo "  SHA256SUMS does not match the upload" >&2; return 1; }
}

# The container must get the requested commits and the bundle redirects, so
# that build-all.sh never needs GitHub credentials.
expect_build_invocation() {
  local line
  line="$(grep '^docker run --rm --platform linux/amd64 ' "$1/commands.log")" || { echo "  no docker run" >&2; return 1; }
  local expected
  for expected in "-e X264_REF=${FIXTURE_COMMIT[moq-x264]}" "-e FFMPEG_REF=${FIXTURE_COMMIT[moq-mpeg]}" \
    "-e MOQ5_REF=${LIBMOQ_COMMIT}" "-e COMPONENTS=ffmpeg" \
    "-e GIT_CONFIG_KEY_0=url./bundles/moq-x264.bundle.insteadOf -e GIT_CONFIG_VALUE_0=https://github.com/qualabs/moq-x264.git" \
    "-e GIT_CONFIG_KEY_1=url./bundles/moq-mpeg.bundle.insteadOf -e GIT_CONFIG_VALUE_1=https://github.com/qualabs/moq-mpeg.git"; do
    [[ " ${line} " == *" ${expected} "* ]] || { echo "  docker run lacks '${expected}'" >&2; return 1; }
  done
}

# A failed build leaves only its log and status in the bucket.
expect_no_build_output() {
  local leftovers
  leftovers="$(find "$1" -type f ! -name cell.log ! -name status.json | sed "s|$1/||")"
  [[ -z "${leftovers}" ]] || { echo "  a failed build uploaded: ${leftovers}" >&2; return 1; }
}

expect_status() {
  local file="$1" outcome="$2" stage="$3"
  [[ -f "${file}" ]] || { echo "  no status.json uploaded" >&2; return 1; }
  jq -e --arg o "${outcome}" --arg s "${stage}" '.outcome == $o and .stage == $s' "${file}" >/dev/null \
    || { echo "  status.json is $(jq -c . "${file}"), expected ${outcome} at ${stage}" >&2; return 1; }
}

# The sampler must have found the fake receiver's cgroup and named it, and the
# provenance must carry the topology and the sample counts.
expect_cpu_samples() {
  local run="$1/bucket/${RUN_PATH}"
  grep -q '^[0-9]*,cpu0,10,0,5,100,0,0,0,7$' "${run}/cpu/host.csv" 2>/dev/null \
    || { echo "  cpu/host.csv has no cpu0 row with the steal column" >&2; return 1; }
  grep -q '^[0-9]*,moq-receiver,123456$' "${run}/cpu/containers.csv" 2>/dev/null \
    || { echo "  cpu/containers.csv has no moq-receiver row" >&2; return 1; }
  jq -e '.cpu_samples.container_rows > 0 and .cpu_samples.host_rows > 0
         and .cloud.cpu_platform == "AMD Milan" and .cloud.threads_per_core_requested == "1"
         and (.host.cpu.lscpu.lscpu | length > 0)' "${run}/provenance.json" >/dev/null \
    || { echo "  provenance.json lacks the CPU fields: $(jq -c '{cpu_samples, cloud, cpu: .host.cpu}' "${run}/provenance.json")" >&2; return 1; }
}

# A /proc/stat with one aggregate and one per-CPU line, and the cgroup v2 file
# Docker's systemd driver creates for a container.
prepare_cpu_sources() {
  local root="$1" scenario="$2"
  if [[ "${scenario}" == "cpus-not-on-host" ]]; then echo "0-3" > "${root}/cpu-online"; else echo "0-7" > "${root}/cpu-online"; fi
  printf 'cpu  10 0 5 100 0 0 0 7 0 0\ncpu0 10 0 5 100 0 0 0 7 0 0\nintr 1 2 3\n' > "${root}/proc-stat"
  local scope="${root}/cgroup/system.slice/docker-${FAKE_CONTAINER_ID}.scope"
  mkdir -p "${scope}"
  printf 'usage_usec 123456\nuser_usec 100000\nsystem_usec 23456\n' > "${scope}/cpu.stat"
}

# net.ipv4 as ubuntu-2604 boots: cubic, with reno and cubic built in and
# tcp_bbr a module not loaded yet.
prepare_proc_sys() {
  local dir="$1/proc-sys/net/ipv4"
  mkdir -p "${dir}"
  echo cubic > "${dir}/tcp_congestion_control"
  echo "reno cubic" > "${dir}/tcp_available_congestion_control"
  echo "reno cubic" > "${dir}/tcp_allowed_congestion_control"
}

expect_uploaded() {
  [[ -f "$1/bucket/${RUN_PATH}/$2" ]] || { echo "  $2 not uploaded" >&2; return 1; }
}

prepare_bucket() {
  local root="$1" scenario="$2"
  local bucket="${root}/bucket"
  mkdir -p "${bucket}/sources" "${bucket}/media-builds/${MEDIA_BUILD_ID}" "${root}/etc-apt/sources.list.d"

  local archived="${HARNESS_COMMIT}"
  [[ "${scenario}" == "wrong-commit" ]] && archived="${HARNESS_COMMIT}~1"
  git -C "${HARNESS_REPO}" archive --format=tar.gz "${archived}" \
    > "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz"
  case "${scenario}" in
    seeded | seed-malformed | seed-missing-suite) with_runner "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" seed ;;
    seed-unsupported) with_runner "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" no-seed ;;
    offloads-off | offloads-many | offloads-container-exited | offloads-record-missing | offloads-still-on)
      with_offloads "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" ;;
    media-dump) with_media_dump "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" ;;
    moq-binlog) with_compose_variable "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" MOQ_BINLOG_DIR ;;
    moq-quic-stats) with_compose_variable "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" MOQ_PQ_THREADED_STATS ;;
    ffmpeg-readrate-catchup) with_compose_variable "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" FFMPEG_READRATE_CATCHUP ;;
    media-dump-unsupported) without_compose_variable "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" MEDIA_DUMP ;;
    moq-binlog-unsupported) without_compose_variable "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" MOQ_BINLOG_DIR ;;
    moq-quic-stats-unsupported) without_compose_variable "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" MOQ_PQ_THREADED_STATS ;;
    ffmpeg-readrate-catchup-unsupported) without_compose_variable "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" FFMPEG_READRATE_CATCHUP ;;
    offloads-unsupported) without_offloads "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" ;;
  esac

  case "${scenario}" in
    libmoq-pin-branch | libmoq-pin-branch-waived)
      with_receiver_dockerfile "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" "s/^ARG LIBMOQ_COMMIT=.*/ARG LIBMOQ_COMMIT=benchmark-system/" ;;
    libmoq-arg-missing)
      with_receiver_dockerfile "${root}" "${bucket}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" "/^ARG LIBMOQ_COMMIT/d" ;;
  esac

  # BUILDINFO.md names the repository as a URL, as a hand upload may, or as
  # owner/repo, as moq-media-builds writes it (libmoq-pin-branch*).
  local libmoq repository="https://github.com/qualabs/moq5"
  libmoq="$(harness_libmoq_pin)"
  [[ "${scenario}" == "libmoq-default-differs" ]] && libmoq="${OTHER_LIBMOQ_COMMIT}"
  [[ "${scenario}" == libmoq-buildinfo-not-sha* ]] && libmoq="benchmark-system"
  [[ "${scenario}" == libmoq-pin-branch* ]] && repository="qualabs/moq5"
  printf '| Component | Repository | Ref | Commit |\n|---|---|---|---|\n| libmoq | %s | main | %s |\n' \
    "${repository}" "${libmoq}" > "${bucket}/media-builds/${MEDIA_BUILD_ID}/BUILDINFO.md"
  case "${scenario}" in
    libmoq-cc-declared) printf '\n**Congestion control (libmoq service tier, build-time):** CUBIC.\n' ;;
    kernel-cc-libmoq-matched) printf '\nQUIC congestion control: bbr.\n' ;;
    kernel-cc-libmoq-mismatch) printf '\nCongestion control (libmoq service tier, build-time): cubic.\n' ;;
    cc-observed-undeclared) ;;
    cc-observed-*) printf '\nCongestion control (libmoq service tier, build-time): cubic.\n' ;;
  esac >> "${bucket}/media-builds/${MEDIA_BUILD_ID}/BUILDINFO.md"
  echo "fake tarball" > "${bucket}/media-builds/${MEDIA_BUILD_ID}/ffmpeg-00000000-x264-00000000-linux-x86_64.tar.gz"
  [[ "${scenario}" == buildinfo-missing-* ]] && rm "${bucket}/media-builds/${MEDIA_BUILD_ID}/BUILDINFO.md"
  if [[ "${scenario}" == "all-lanes" ]]; then
    local package
    for package in "${OBS_PACKAGES[@]}"; do
      echo "fake ${package}" > "${bucket}/media-builds/${MEDIA_BUILD_ID}/${package}"
    done
  fi

  if [[ "${scenario}" == "media-build-failed" ]]; then
    echo '{"outcome":"failed","stage":"build"}' > "${bucket}/media-builds/${MEDIA_BUILD_ID}/status.json"
  fi

  if is_build_scenario "${scenario}"; then
    rm -rf "${bucket}/media-builds/${MEDIA_BUILD_ID}"
    prepare_build_sources "${bucket}/sources" "${scenario}"
  fi

  if is_r1_scenario "${scenario}"; then
    rm -rf "${bucket}/media-builds"
    prepare_r1_source "${root}" "${bucket}/sources/${R1_SOURCE_NAME}" "${scenario}"
  fi

  if [[ "${scenario}" == "already-finished" ]]; then
    mkdir -p "${bucket}/${RUN_PATH}"
    echo '{"outcome":"succeeded","stage":"done"}' > "${bucket}/${RUN_PATH}/status.json"
  fi
}

# with_runner ROOT TARBALL seed|no-seed -- appends to the git archive a
# benchmark/runner.py that takes --seed, as main's since #80, or one that does
# not, whatever HEAD's runner does; extraction keeps the later copy, and the
# commit ID stays the archive's.
with_runner() {
  local root="$1" tarball="$2" fixture="$1/runner-fixture"
  mkdir -p "${fixture}/benchmark"
  git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:benchmark/runner.py" | grep -v -- '--seed' > "${fixture}/benchmark/runner.py"
  [[ "$3" == "seed" ]] && echo 'parser.add_argument("--seed", type=int, default=None)  # fixture: what #80 adds' >> "${fixture}/benchmark/runner.py"
  gzip -dc "${tarball}" > "${fixture}/source.tar"
  tar -r -f "${fixture}/source.tar" -C "${fixture}" benchmark/runner.py
  gzip -n -c "${fixture}/source.tar" > "${tarball}"
}

# with_offloads ROOT TARBALL -- appends to the git archive a stand-in for
# benchmark/offloads.py (#88) and the compose file of HARNESS_COMMIT with
# NETWORK_OFFLOADS among the benchmark service's variables.
# with_media_dump ROOT TARBALL -- appends to the git archive the compose file
# of HARNESS_COMMIT with MEDIA_DUMP in the benchmark service, as #90 adds.
with_media_dump() {
  local root="$1" tarball="$2" fixture="$1/media-dump-fixture"
  mkdir -p "${fixture}"
  { git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:docker-compose.yml"; echo "      - MEDIA_DUMP"; } \
    > "${fixture}/docker-compose.yml"
  gzip -dc "${tarball}" > "${fixture}/source.tar"
  tar -r -f "${fixture}/source.tar" -C "${fixture}" docker-compose.yml
  gzip -n -c "${fixture}/source.tar" > "${tarball}"
}

# with_compose_variable ROOT TARBALL NAME -- appends to the git archive the
# compose file of HARNESS_COMMIT with NAME among the benchmark service's
# variables.
with_compose_variable() {
  local root="$1" tarball="$2" name="$3" fixture="$1/compose-variable-fixture"
  mkdir -p "${fixture}"
  { git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:docker-compose.yml"; echo "      - ${name}"; } \
    > "${fixture}/docker-compose.yml"
  gzip -dc "${tarball}" > "${fixture}/source.tar"
  tar -r -f "${fixture}/source.tar" -C "${fixture}" docker-compose.yml
  gzip -n -c "${fixture}/source.tar" > "${tarball}"
}

# without_compose_variable ROOT TARBALL NAME -- the git archive of
# HARNESS_COMMIT (so it keeps its commit ID) with NAME taken out of the
# compose file, as a harness from before NAME has it: the
# *-unsupported scenarios must not depend on what HARNESS_COMMIT implements.
without_compose_variable() {
  local root="$1" tarball="$2" name="$3" fixture="$1/compose-variable-fixture"
  mkdir -p "${fixture}"
  git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:docker-compose.yml" | grep -vE "^ *- ${name}\$" \
    > "${fixture}/docker-compose.yml"
  git -C "${HARNESS_REPO}" archive --format=tar -o "${fixture}/source.tar" "${HARNESS_COMMIT}" -- . ':!docker-compose.yml'
  tar -r -f "${fixture}/source.tar" -C "${fixture}" docker-compose.yml
  gzip -n -c "${fixture}/source.tar" > "${tarball}"
}

# without_offloads ROOT TARBALL -- the git archive of HARNESS_COMMIT without
# benchmark/offloads.py, as a harness from before it.
without_offloads() {
  local root="$1" tarball="$2" fixture="$1/offloads-fixture"
  mkdir -p "${fixture}"
  git -C "${HARNESS_REPO}" archive --format=tar -o "${fixture}/source.tar" "${HARNESS_COMMIT}" -- . ':!benchmark/offloads.py'
  gzip -n -c "${fixture}/source.tar" > "${tarball}"
}

with_offloads() {
  local root="$1" tarball="$2" fixture="$1/offloads-fixture"
  mkdir -p "${fixture}/benchmark"
  echo '"""fixture: what #88 adds."""' > "${fixture}/benchmark/offloads.py"
  { git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:docker-compose.yml"; echo "      - NETWORK_OFFLOADS"; } \
    > "${fixture}/docker-compose.yml"
  gzip -dc "${tarball}" > "${fixture}/source.tar"
  tar -r -f "${fixture}/source.tar" -C "${fixture}" benchmark/offloads.py docker-compose.yml
  gzip -n -c "${fixture}/source.tar" > "${tarball}"
}

# The libmoq the receiver's Dockerfile defaults to at HARNESS_COMMIT.
harness_libmoq_pin() {
  git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:subscribers/moq/Dockerfile" | sed -n 's/^ARG LIBMOQ_COMMIT=//p'
}

# with_receiver_dockerfile ROOT TARBALL SED_SCRIPT -- appends to the git
# archive the subscribers/moq/Dockerfile of HARNESS_COMMIT edited by SED_SCRIPT.
with_receiver_dockerfile() {
  local root="$1" tarball="$2" fixture="$1/dockerfile-fixture"
  mkdir -p "${fixture}/subscribers/moq"
  git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:subscribers/moq/Dockerfile" \
    | sed "$3" > "${fixture}/subscribers/moq/Dockerfile"
  gzip -dc "${tarball}" > "${fixture}/source.tar"
  tar -r -f "${fixture}/source.tar" -C "${fixture}" subscribers/moq/Dockerfile
  gzip -n -c "${fixture}/source.tar" > "${tarball}"
}

# What upload-source makes of v1.2.0: its git archive, then the moq submodule
# under moq/ (a stand-in with the files the cell requires), then the manifest.
# r1-without-submodules gets the plain git archive under the same name.
prepare_r1_source() {
  local root="$1" tarball="$2" scenario="$3" fixture="$1/r1-source"
  if [[ "${scenario}" == "r1-without-submodules" ]]; then
    git -C "${HARNESS_REPO}" archive --format=tar.gz "${R1_COMMIT}" > "${tarball}"
    return
  fi
  mkdir -p "${fixture}/moq/rs/moq-gst"
  echo '[workspace]' > "${fixture}/moq/Cargo.toml"
  echo '# fake lock' > "${fixture}/moq/Cargo.lock"
  echo '[package]' > "${fixture}/moq/rs/moq-gst/Cargo.toml"
  printf 'moq\t%s\thttps://github.com/qualabs/moq\n' "${R1_SUBMODULE_COMMIT}" > "${fixture}/.mhv27-submodules.tsv"
  git -C "${HARNESS_REPO}" archive --format=tar -o "${fixture}/source.tar" "${R1_COMMIT}"
  tar -r -f "${fixture}/source.tar" -C "${fixture}" moq .mhv27-submodules.tsv
  gzip -n -c "${fixture}/source.tar" > "${tarball}"
}

# What step 5 of the runbook uploads: a git archive of moq-media-builds and a
# bundle per private repo with one branch at the commit to build.
prepare_build_sources() {
  local sources="$1" scenario="$2"
  local builder="${WORK_DIR}/fixtures/moq-media-builds" archived="${FIXTURE_COMMIT[moq-media-builds]}"
  [[ "${scenario}" == "build-wrong-builder-commit" ]] && archived="${FIXTURE_PARENT[moq-media-builds]}"
  git -C "${builder}" archive --format=tar.gz "${archived}" \
    > "${sources}/moq-media-builds-${FIXTURE_COMMIT[moq-media-builds]}.tar.gz"

  local repo pinned
  for repo in moq-x264 moq-mpeg; do
    pinned="${FIXTURE_COMMIT[${repo}]}"
    [[ "${scenario}" == "build-wrong-bundle-commit" && "${repo}" == "moq-mpeg" ]] && pinned="${FIXTURE_PARENT[${repo}]}"
    git -C "${WORK_DIR}/fixtures/${repo}" branch -f mhv27-pin "${pinned}"
    git -C "${WORK_DIR}/fixtures/${repo}" bundle create -q "${sources}/${repo}-${FIXTURE_COMMIT[${repo}]}.bundle" mhv27-pin
  done
}

prepare_metadata() {
  local dir="$1/metadata" scenario="$2"
  mkdir -p "${dir}/instance/attributes" "${dir}/project"
  local -A values=(
    [instance/attributes/mhv27-run-prefix]="gs://${BUCKET}/${RUN_PATH}"
    [instance/attributes/mhv27-source-uri]="gs://${BUCKET}/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz"
    [instance/attributes/mhv27-harness-commit]="${HARNESS_COMMIT}"
    [instance/attributes/mhv27-media-build-uri]="gs://${BUCKET}/media-builds/${MEDIA_BUILD_ID}"
    [instance/attributes/mhv27-round-id]="${ROUND_ID}"
    [instance/attributes/mhv27-replica]="r01"
    [instance/attributes/mhv27-attempt]="1"
    [instance/attributes/mhv27-tests]="1"
    [instance/attributes/mhv27-lanes]="moq-ffmpeg"
    [instance/attributes/mhv27-compose-profiles]="moq-ffmpeg,benchmark"
    [instance/attributes/mhv27-docker-version]="5:29.9.2-1~ubuntu.26.04~resolute"
    [instance/attributes/mhv27-compose-version]="5.6.1-1~ubuntu.26.04~resolute"
    [instance/attributes/mhv27-keep-vm-on-failure]="false"
    [instance/attributes/mhv27-provisioning-model]="STANDARD"
    [instance/attributes/mhv27-on-host-maintenance]="TERMINATE"
    [instance/attributes/mhv27-max-run-seconds]="7200"
    [instance/attributes/mhv27-threads-per-core]="1"
    [instance/attributes/mhv27-cpu-sample-seconds]="1"
    [instance/cpu-platform]="AMD Milan"
    [instance/name]="${CELL_NAME}"
    [instance/zone]="projects/123/zones/us-central1-b"
    [instance/id]="1234567890"
    [instance/machine-type]="projects/123/machineTypes/c2d-standard-16"
    [instance/image]="projects/ubuntu-os-cloud/global/images/ubuntu-2604-resolute-amd64-v20261015"
    [project/project-id]="test-project"
    [instance/service-accounts/default/token]='{"access_token": "fake-token"}'
    [instance/attributes/mhv27-mode]="benchmark"
    [instance/attributes/mhv27-allow-missing-buildinfo]="false"
    [instance/attributes/mhv27-buildinfo-waiver]=""
    [instance/attributes/mhv27-publisher-cpuset]=""
    [instance/attributes/mhv27-subscriber-cpuset]=""
    [instance/attributes/mhv27-housekeeping-cpuset]=""
    [instance/attributes/mhv27-video-x264-threads]=""
  )
  if [[ "${scenario}" == "buildinfo-missing-waived" || "${scenario}" == "libmoq-pin-branch-waived" || "${scenario}" == "libmoq-buildinfo-not-sha-waived" ]]; then
    values[instance/attributes/mhv27-allow-missing-buildinfo]="true"
    values[instance/attributes/mhv27-buildinfo-waiver]="test waiver, smoke only"
  fi
  if [[ "${scenario}" == "all-lanes" || "${scenario}" == "obs-packages-missing" ]]; then
    values[instance/attributes/mhv27-lanes]="${ALL_LANES}"
    values[instance/attributes/mhv27-compose-profiles]="${ALL_PROFILES}"
  fi
  if [[ "${scenario}" == cpus-* || "${scenario}" == "rate-counters" || "${scenario}" == "queue-backlog" ]]; then
    values[instance/attributes/mhv27-publisher-cpuset]="1-5"
    values[instance/attributes/mhv27-subscriber-cpuset]="6"
    values[instance/attributes/mhv27-housekeeping-cpuset]="7"
    values[instance/attributes/mhv27-video-x264-threads]="${PINNED_X264_THREADS}"
  fi
  if [[ "${scenario}" == "several-tests" || "${scenario}" == "test-case-missing" ]]; then
    values[instance/attributes/mhv27-tests]="1,5,7"
  fi
  case "${scenario}" in
    seed*)
      values[instance/attributes/mhv27-tests]="1,5"
      values[instance/attributes/mhv27-seed-base]="20261102"
      values[instance/attributes/mhv27-suite-seeds]="1=${SEED_R01_S1},5=${SEED_R01_S5}" ;;
  esac
  if [[ "${scenario}" == cc-observed-* ]]; then
    values[instance/attributes/mhv27-tests]="1,5"
    values[instance/attributes/mhv27-lanes]="moq-ffmpeg,srt-ffmpeg-0"
    values[instance/attributes/mhv27-compose-profiles]="moq-ffmpeg,srt-ffmpeg,benchmark"
  fi
  [[ "${scenario}" == offloads-* ]] && values[instance/attributes/mhv27-network-offloads]="off"
  [[ "${scenario}" == media-dump* ]] && values[instance/attributes/mhv27-media-dump]="true"
  [[ "${scenario}" == moq-binlog* ]] && values[instance/attributes/mhv27-moq-binlog]="true"
  [[ "${scenario}" == moq-quic-stats* ]] && values[instance/attributes/mhv27-moq-quic-stats]="true"
  [[ "${scenario}" == ffmpeg-readrate-catchup* ]] && values[instance/attributes/mhv27-ffmpeg-readrate-catchup]="10"
  [[ "${scenario}" == "seed-malformed" ]] && values[instance/attributes/mhv27-suite-seeds]="1=69x,5=1"
  [[ "${scenario}" == "seed-missing-suite" ]] && values[instance/attributes/mhv27-suite-seeds]="1=${SEED_R01_S1}"
  case "${scenario}" in
    kernel-cc-cubic) values[instance/attributes/mhv27-kernel-cc]="cubic" ;;
    kernel-cc-*) values[instance/attributes/mhv27-kernel-cc]="bbr" ;;
  esac
  if [[ "${scenario}" == "rate-counters" || "${scenario}" == "queue-backlog" ]]; then
    values[instance/attributes/mhv27-tests]="1,5"
    values[instance/attributes/mhv27-lanes]="${RATE_LANES}"
    values[instance/attributes/mhv27-compose-profiles]="${RATE_PROFILES}"
    values[instance/attributes/mhv27-measure-interface-rate]="true"
    values[instance/attributes/mhv27-capture-pcap]="false"
  fi
  [[ "${scenario}" == "queue-backlog" ]] && values[instance/attributes/mhv27-measure-queue-backlog]="true"
  if is_r1_scenario "${scenario}"; then
    values[instance/attributes/mhv27-harness-commit]="${R1_COMMIT}"
    values[instance/attributes/mhv27-source-uri]="gs://${BUCKET}/sources/${R1_SOURCE_NAME}"
    values[instance/attributes/mhv27-media-build-uri]=""
    values[instance/attributes/mhv27-harness-layout]="r1-v1.2.0"
    values[instance/attributes/mhv27-lanes]="${R1_LANES}"
    values[instance/attributes/mhv27-compose-profiles]="${R1_PROFILES}"
    values[instance/attributes/mhv27-measure-interface-rate]="false"
    values[instance/attributes/mhv27-capture-pcap]="false"
    values[instance/attributes/mhv27-pcap-snaplen]="128"
  fi
  if [[ "${scenario}" == "r1-succeeds" ]]; then
    values[instance/attributes/mhv27-measure-interface-rate]="true"
    values[instance/attributes/mhv27-capture-pcap]="true"
  fi
  if is_build_scenario "${scenario}"; then
    values[instance/attributes/mhv27-mode]="media-build"
    values[instance/attributes/mhv27-run-prefix]="gs://${BUCKET}/media-builds/${MEDIA_BUILD_ID}"
    values[instance/attributes/mhv27-sources-prefix]="gs://${BUCKET}/sources"
    values[instance/attributes/mhv27-builder-commit]="${FIXTURE_COMMIT[moq-media-builds]}"
    values[instance/attributes/mhv27-x264-commit]="${FIXTURE_COMMIT[moq-x264]}"
    values[instance/attributes/mhv27-ffmpeg-commit]="${FIXTURE_COMMIT[moq-mpeg]}"
    values[instance/attributes/mhv27-libmoq-commit]="${LIBMOQ_COMMIT}"
    values[instance/attributes/mhv27-media-build-components]="ffmpeg"
    values[instance/attributes/mhv27-media-build-cc]=""
    [[ "${scenario}" == build-congestion-control* ]] && values[instance/attributes/mhv27-media-build-cc]="bbr1"
  fi
  local key
  for key in "${!values[@]}"; do
    mkdir -p "$(dirname "${dir}/${key}")"
    printf '%s' "${values[${key}]}" > "${dir}/${key}"
  done
}

install_stubs() {
  local bin="$1/bin"
  mkdir -p "${bin}"
  local name
  for name in apt-get apt-mark systemctl tc snap chronyc install chmod; do
    write_stub "${bin}/${name}" 'record "$@"'
  done
  write_stub "${bin}/modprobe" "$(modprobe_stub)"
  write_stub "${bin}/sysctl" "$(sysctl_stub)"
  write_stub "${bin}/curl" "$(curl_stub)"
  write_stub "${bin}/gcloud" "$(gcloud_stub)"
  write_stub "${bin}/docker" "$(docker_stub)"
  write_stub "${bin}/nsenter" "$(nsenter_stub)"
  write_stub "${bin}/lscpu" "echo '{\"lscpu\": [{\"field\": \"Thread(s) per core:\", \"data\": \"1\"}]}'"
}

write_stub() {
  printf '#!/bin/bash\nset -euo pipefail\nrecord() { echo "$(basename "$0") $*" >> "${STUB_ROOT}/commands.log"; }\n%s\n' "$2" > "$1"
  chmod +x "$1"
}

curl_stub() {
  cat <<'STUB'
url="${*: -1}"
if [[ "${url}" == http://metadata.test/computeMetadata/v1/* ]]; then
  cat "${STUB_ROOT}/metadata/${url#http://metadata.test/computeMetadata/v1/}"
  exit
fi
# The Compute API refuses a call without the instance's token.
if [[ "${url}" == https://compute.test/* && " $* " != *" Authorization: Bearer fake-token "* ]]; then
  exit 22
fi
record "$@"
STUB
}

# gs://test-bucket/<path> maps to ${STUB_ROOT}/bucket/<path>.
gcloud_stub() {
  cat <<'STUB'
record "$@"
local_path() { echo "${STUB_ROOT}/bucket/${1#gs://test-bucket/}"; }
case "$1 $2" in
  "storage ls") [[ -e "$(local_path "$3")" ]] ;;
  "storage cat") cat "$(local_path "$3")" 2>/dev/null ;;
  "storage cp")
    shift 2
    recursive=""
    [[ "$1" == "-r" ]] && { recursive="-r"; shift; }
    args=("$@"); destination="${args[-1]}"; unset 'args[-1]'
    for source in "${args[@]}"; do
      [[ "${source}" == gs://* ]] && source="$(local_path "${source}")"
      target="${destination}"
      if [[ "${target}" == gs://* ]]; then
        target="$(local_path "${target}")"
        # A trailing slash names a prefix: the source keeps its name under it.
        if [[ "${target}" == */ ]]; then mkdir -p "${target}"; else mkdir -p "$(dirname "${target}")"; fi
      fi
      # shellcheck disable=SC2086 # the source may be a wildcard, as in gcloud
      cp ${recursive} ${source} "${target}"
    done
    ;;
esac
STUB
}

# modprobe tcp_bbr makes bbr available, as loading the module does; in
# kernel-cc-bbr-from-extra only once linux-modules-extra is installed, and in
# kernel-cc-module-missing never. Any other module loads.
modprobe_stub() {
  cat <<'STUB'
record "$@"
[[ "$1" == tcp_bbr ]] || exit 0
case "${SCENARIO}" in
  kernel-cc-module-missing) echo "modprobe: FATAL: Module tcp_bbr not found" >&2; exit 1 ;;
  kernel-cc-bbr-from-extra) grep -q 'install -yq linux-modules-extra-' "${STUB_ROOT}/commands.log" || exit 1 ;;
esac
available="${STUB_ROOT}/proc-sys/net/ipv4/tcp_available_congestion_control"
grep -qw bbr "${available}" || echo "$(cat "${available}") bbr" > "${available}"
STUB
}

# sysctl -w net.ipv4.<name>=<value> writes the fake /proc/sys, but for
# kernel-cc-not-applied, whose kernel keeps cubic as the default.
sysctl_stub() {
  cat <<'STUB'
record "$@"
[[ "$1" == "-w" ]] || exit 2
key="${2%%=*}" value="${2#*=}"
[[ "${SCENARIO}" == "kernel-cc-not-applied" && "${key}" == net.ipv4.tcp_congestion_control ]] && exit 0
echo "${value}" > "${STUB_ROOT}/proc-sys/${key//.//}"
echo "${key} = ${value}"
STUB
}

# nsenter -t <pid> -n runs ip, tc or tcpdump in the interceptor's namespace: ip
# prints its two interfaces as entrypoint.sh finds them; tc prints the htb and
# netem bandwidth.sh puts on eth1; tcpdump writes a pcap header and captures
# until it is stopped.
nsenter_stub() {
  cat <<'STUB'
record "$@"
case " $* " in
  *" ip -4 -brief addr show "*) printf 'eth0@if10        UP             10.0.1.10/24 \neth1@if11        UP             10.0.2.20/24 \n' ;;
  *" tc -s -j qdisc show dev eth1 "*)
    echo '[{"kind":"htb","handle":"1:","root":true,"bytes":0,"packets":0,"drops":0,"backlog":0,"qlen":0},{"kind":"netem","handle":"10:","parent":"1:10","bytes":0,"packets":0,"drops":3,"backlog":1514,"qlen":1}]' ;;
  *" tcpdump "*)
    printf 'fake pcap\n' > "${*: -1}"
    trap 'exit 0' TERM
    while true; do sleep 0.05; done ;;
esac
STUB
}

# "compose ... run" writes what the orchestrator would: a report.json and, unless
# the scenario says otherwise, a metrics.csv with one data row.
docker_stub() {
  cat <<'STUB'
record "$@"
# run_interceptor -- the interceptor of the run's next lane, for one second.
# Lanes are numbered across orchestrator invocations, so that each gets a
# container ID and a pid of its own, as on the VM.
run_interceptor() {
  local id pid scope net bytes number
  number="$(cat "${STUB_ROOT}/interceptor-count" 2>/dev/null || echo 0)"
  number=$((number + 1))
  echo "${number}" > "${STUB_ROOT}/interceptor-count"
  id="$(printf 'f%063d' "${number}")"
  pid=$((4200 + number))
  scope="${STUB_ROOT}/cgroup/system.slice/docker-${id}.scope"
  net="${STUB_ROOT}/proc/${pid}/net"
  mkdir -p "${scope}" "${net}"
  for bytes in 1000 501000 1001000 1501000 2001000; do
    printf 'Inter-|   Receive                            |  Transmit\n face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n    lo:       0       0    0    0    0     0          0         0        0       0    0    0    0     0       0          0\n  eth0:%s    %d    0    0    0     0          0         0     4000      40    0    0    0     0       0          0\n  eth1:    3000      30    0    0    0     0          0         0 %s    %d    0    0    0     0       0          0\n' \
      "${bytes}" "$((bytes / 1000))" "${bytes}" "$((bytes / 1000))" > "${net}/dev"
    echo "${pid}" > "${scope}/cgroup.procs"
    sleep 0.2
  done
  rm -rf "${scope}"
}
# write_cc_lines LANE CASE_DIR -- a lane's run.log in cc-observed-*, with the
# libmoq lines as compose logs --no-color --timestamps prefixes them: the
# publisher connects twice (cubic, bbr in case 5.2 of cc-observed-mismatch),
# the receiver logs bbr in cc-observed-receiver-bbr, nothing in
# cc-observed-not-logged. The SRT lane runs no libmoq: its line is a decoy
# that must be skipped.
write_cc_lines() {
  local lane="$1" case_dir="$2" cc=cubic
  [[ "${SCENARIO}" == "cc-observed-mismatch" && "${case_dir}" == test5-2_* ]] && cc=bbr
  echo "moq-receiver          | 2026-10-22T08:00:00.100000000Z listening on 4443"
  if [[ "${lane}" == srt-* ]]; then
    echo "${lane%-*}-publisher  | 2026-10-22T08:00:01.000000000Z MOQ_CC congestion_control=newreno"
    return
  fi
  [[ "${SCENARIO}" == "cc-observed-not-logged" ]] && return
  printf '%s  | 2026-10-22T08:00:0%d.000000000Z MOQ_CC congestion_control=%s\n' \
    "${lane}-publisher" 1 "${cc}" "${lane}-publisher" 5 "${cc}"
  [[ "${SCENARIO}" != "cc-observed-receiver-bbr" ]] \
    || echo "moq-receiver          | 2026-10-22T08:00:01.200000000Z MOQ_CC congestion_control=bbr"
}
# kill_container NAME CODE -- a die event, as docker events prints it.
kill_container() {
  echo "$1 $2" >> "${STUB_ROOT}/docker-events"
}
# wait_for_deaths N -- until the watcher has indexed N deaths, or 10 s: on the
# VM the orchestrator's lane lasts longer than the watcher takes.
wait_for_deaths() {
  local index="${STUB_ROOT}/cell/state/container-deaths/deaths.csv" tries
  for tries in $(seq 100); do
    [[ "$(($(wc -l < "${index}" 2>/dev/null || echo 1) - 1))" -ge "$1" ]] && return
    sleep 0.1
  done
}
case " $* " in
  # Follows what kill_container appends, until the watcher stops it.
  " events "*)
    touch "${STUB_ROOT}/docker-events"
    exec tail -n +1 -F "${STUB_ROOT}/docker-events" 2>/dev/null ;;
  " logs --timestamps webrtc-gstreamer-turn ")
    echo "2026-10-27T12:00:00.000000000Z 0: : ERROR: cannot bind"
    echo "2026-10-27T12:00:00.100000000Z fake stderr line" >&2
    ;;
  " logs "*) echo "Error response from daemon: No such container: ${*: -1}" >&2; exit 1 ;;
  " pull coturn/coturn@"*) [[ "${SCENARIO}" != "r1-pin-unavailable" ]] || exit 1 ;;
  # tag SOURCE TARGET; inspect of TARGET's RepoDigests gives SOURCE back.
  " tag "*) mkdir -p "${STUB_ROOT}/tags"; echo "$2" > "${STUB_ROOT}/tags/${3//\//_}" ;;
  " image inspect -f {{join .RepoDigests"*) target="${*: -1}"; cat "${STUB_ROOT}/tags/${target//\//_}" 2>/dev/null || true ;;
  # A new container's namespace starts with the host's congestion control, but
  # in kernel-cc-container-mismatch.
  *" --entrypoint cat benchmark /proc/sys/net/ipv4/tcp_congestion_control "*)
    if [[ "${SCENARIO}" == "kernel-cc-container-mismatch" ]]; then echo cubic; else cat "${STUB_ROOT}/proc-sys/net/ipv4/tcp_congestion_control"; fi ;;
  *" config --images "*) printf '%s\n' moq-benchmark-moq-receiver moq-benchmark-benchmark ;;
  *" image inspect "*) echo "sha256:0000" ;;
  # The interceptors the r1-* and rate-counters runs start have IDs beginning with f.
  " inspect -f {{.Name}} f"*) echo "/network-interceptor" ;;
  " inspect -f {{.Name}} "*) echo "/moq-receiver" ;;
  # moq-media-builds' container: writes the output build-all.sh would, from the
  # refs it was given (libmoq drifts in build-buildinfo-mismatch).
  " run --rm --platform linux/amd64 "*)
    [[ "${SCENARIO}" == "build-fails" ]] && { echo "fake build failure" >&2; exit 1; }
    declare -A env=()
    out="" previous=""
    for arg in "$@"; do
      [[ "${previous}" == "-e" ]] && env[${arg%%=*}]="${arg#*=}"
      [[ "${previous}" == "-v" && "${arg}" == *:/out ]] && out="${arg%:/out}"
      previous="${arg}"
    done
    libmoq="${env[MOQ5_REF]}"
    [[ "${SCENARIO}" == "build-buildinfo-mismatch" ]] && libmoq="a88ae8c7b458088d7bd2e29be91dd7d05ed5c53a"
    {
      echo "| Component | Repository | Ref | Commit |"
      echo "|---|---|---|---|"
      echo "| x264 | qualabs/moq-x264 | ${env[X264_REF]} | ${env[X264_REF]} |"
      echo "| libmoq | qualabs/moq5 | ${env[MOQ5_REF]} | ${libmoq} |"
      echo "| FFmpeg | qualabs/moq-mpeg | ${env[FFMPEG_REF]} | ${env[FFMPEG_REF]} |"
      echo
      # build-all.sh's line; the mismatch scenario's builder ignores the option.
      cc="${env[MOQ_CONGESTION_CONTROL]:-bbr}"
      [[ "${SCENARIO}" == "build-congestion-control-mismatch" ]] && cc="bbr"
      echo "QUIC congestion control: ${cc}."
    } > "${out}/BUILDINFO.md"
    echo "fake" > "${out}/x264-${env[X264_REF]:0:8}-linux-x86_64.tar.gz"
    echo "fake" > "${out}/ffmpeg-${env[FFMPEG_REF]:0:8}-x264-${env[X264_REF]:0:8}-linux-x86_64.tar.gz"
    ;;
  # One directory per test case, named as orchestrator.make_run_dir names it
  # (suite 5 of benchmark/tests/ has two cases, 5.1 and 5.2), and in it one
  # directory per lane of --protocols, named like its output_dir: the lane key
  # in the current harness, R1_OUTPUT_DIRS in R1's. In the r1-* and
  # rate-counters runs each lane gets its own interceptor, as compose would
  # start it: a cgroup scope with a process whose /proc/<pid>/net/dev counts up
  # while the lane runs.
  *" run --rm benchmark "*)
    # What compose and the publishers would read when the orchestrator starts.
    [[ -e "${PWD}/.env" ]] && cp "${PWD}/.env" "${STUB_ROOT}/env-at-benchmark"
    [[ -z "${NETWORK_OFFLOADS:-}" ]] || echo "${NETWORK_OFFLOADS}" > "${STUB_ROOT}/network-offloads-at-benchmark"
    [[ -z "${MEDIA_DUMP:-}" ]] || echo "${MEDIA_DUMP}" > "${STUB_ROOT}/media-dump-at-benchmark"
    [[ -z "${MOQ_BINLOG_DIR:-}" ]] || echo "${MOQ_BINLOG_DIR}" > "${STUB_ROOT}/moq-binlog-at-benchmark"
    [[ -z "${MOQ_PQ_THREADED_STATS:-}" ]] || echo "${MOQ_PQ_THREADED_STATS}" > "${STUB_ROOT}/moq-quic-stats-at-benchmark"
    [[ -z "${FFMPEG_READRATE_CATCHUP:-}" ]] || echo "${FFMPEG_READRATE_CATCHUP}" > "${STUB_ROOT}/ffmpeg-readrate-catchup-at-benchmark"
    [[ ! -e "${PWD}/publishers/encoding.env" ]] || cp "${PWD}/publishers/encoding.env" "${STUB_ROOT}/encoding-env-at-benchmark"
    declare -A output_dirs=()
    if [[ "${SCENARIO}" == r1-* ]]; then
      IFS=, read -ra keys <<< "rtmp,srt-0,webrtc,moq-direct-inf"
      IFS=, read -ra dirs <<< "rtmp,srt-0,webrtc-gstreamer-reconnect,moq-direct-inf-desc"
      for i in "${!keys[@]}"; do output_dirs[${keys[$i]}]="${dirs[$i]}"; done
    fi
    args="$*"
    test_id="${args##* --test }"
    test_id="${test_id%% *}"
    lanes="${args##* --protocols }"
    lanes="${lanes%% *}"
    case_dirs=("test${test_id}_Oct22_0800")
    [[ "${test_id}" == "5" ]] && case_dirs=("test5-1_Oct22_0800" "test5-2_Oct22_0800")
    [[ "${test_id}" == "5" && "${SCENARIO}" == "test-case-missing" ]] && case_dirs=("test5-1_Oct22_0800")
    for case_dir in "${case_dirs[@]}"; do
      run_dir="${PWD}/benchmark/results/${case_dir}"
      mkdir -p "${run_dir}"
      csv_dirs="{}"
      for lane in ${lanes//,/ }; do
        lane_dir="${output_dirs[${lane}]:-${lane}}"
        mkdir -p "${run_dir}/${lane_dir}"
        touch "${run_dir}/${lane_dir}/run.log"
        [[ "${SCENARIO}" == cc-observed-* ]] && write_cc_lines "${lane}" "${case_dir}" > "${run_dir}/${lane_dir}/run.log"
        if [[ "${SCENARIO}" == "r1-succeeds" && "${lane}" == "webrtc" ]]; then
          kill_container network-interceptor 0
          kill_container webrtc-gstreamer-turn 255
          kill_container vanished-container 137
          wait_for_deaths 2
        fi
        [[ "${SCENARIO}" == r1-* || "${SCENARIO}" == "rate-counters" || "${SCENARIO}" == "queue-backlog" ]] && run_interceptor
        echo "t1_ns,t0_ns,latency_ns,frame_seq,frame_type" > "${run_dir}/${lane_dir}/metrics.csv"
        [[ "${SCENARIO}" == "lane-without-data" ]] || echo "2,1,1,0,I" >> "${run_dir}/${lane_dir}/metrics.csv"
        case "${SCENARIO}" in
          offloads-off | offloads-still-on)
            after="off"
            [[ "${SCENARIO}" == "offloads-still-on" ]] && after="on"
            jq -n --arg after "${after}" '{requested: "off", applied_ns: 1, verified_at_end_ns: 2, interfaces: [
              {netns: "moq-ffmpeg-publisher", name: "eth0", ifindex: 2, peer_ifindex: 13,
               before: {"rx-checksumming": "on", "generic-segmentation-offload": "on"},
               after: {"rx-checksumming": "on", "generic-segmentation-offload": $after},
               at_end: {"rx-checksumming": "on", "generic-segmentation-offload": $after}}]}' \
              > "${run_dir}/${lane_dir}/offloads.json" ;;
          offloads-container-exited)
            jq -n '{requested: "off", applied_ns: 1, verified_at_end_ns: 2, interfaces: [
              {netns: "moq-ffmpeg-publisher", name: "eth0", ifindex: 2, peer_ifindex: 13,
               before: {"generic-segmentation-offload": "on"}, after: {"generic-segmentation-offload": "off"},
               at_end: "container exited (251)"},
              {netns: "network-interceptor", name: "eth0", ifindex: 2, peer_ifindex: 11,
               before: {"generic-segmentation-offload": "on"}, after: {"generic-segmentation-offload": "off"},
               at_end: {"generic-segmentation-offload": "off"}}]}' \
              > "${run_dir}/${lane_dir}/offloads.json" ;;
          offloads-many)
            jq -n '["tcp-segmentation-offload", "tx-tcp-segmentation", "tx-tcp6-segmentation",
                    "tx-tcp-ecn-segmentation", "tx-tcp-mangleid-segmentation", "tx-udp-segmentation",
                    "generic-segmentation-offload", "generic-receive-offload", "large-receive-offload",
                    "rx-gro-list", "rx-udp-gro-forwarding"] as $watched
              | ($watched | map({(.): "on"}) | add) as $on | ($watched | map({(.): "off"}) | add) as $off
              | {requested: "off", applied_ns: 1, verified_at_end_ns: 2,
                 interfaces: [range(400) | {netns: "moq-ffmpeg-publisher", name: "eth\(.)", ifindex: (. + 2),
                                            peer_ifindex: (. + 1000), before: $on, after: $off, at_end: $off}]}' \
              > "${run_dir}/${lane_dir}/offloads.json" ;;
        esac
        csv_dirs="$(jq -c --arg name "Name of ${lane}" --arg dir "${lane_dir}" '. + {($name): $dir}' <<< "${csv_dirs}")"
      done
      jq -n --argjson csv_dirs "${csv_dirs}" '{csv_dirs: $csv_dirs}' > "${run_dir}/report.json"
    done
    ;;
esac
STUB
}

print_commands() {
  local root="${WORK_DIR}/$1"
  echo "--- commands issued (${root##*/}) ---"
  sed "s|${root}|<root>|g" "${root}/commands.log"
  echo "--- provenance.json ---"
  sed "s|${root}|<root>|g" "${root}/bucket/${RUN_PATH}/provenance.json" 2>/dev/null || echo "(none)"
  echo "--- status.json ---"
  cat "${root}/bucket/${RUN_PATH}/status.json" 2>/dev/null || echo "(none)"
}

main "$@"
