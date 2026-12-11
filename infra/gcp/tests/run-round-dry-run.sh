#!/bin/bash
# Runs run-round.sh against a stubbed terraform and gcloud: plan, apply and
# destroy act on a fake project kept in files, the bucket is a local
# directory (seeded with the source tarball and the media build a round
# needs, unless the scenario takes something away), and each fake cell writes
# the status.json, results and provenance a real one would. terraform console is the real one, on a copy of the module,
# so the round file goes through the real variable validations.
#
#   tests/run-round-dry-run.sh            run every scenario
#   tests/run-round-dry-run.sh happy-path run one and print its log
#
# Needs bash, git, jq, terraform (with the google provider reachable for
# `terraform init`, or in TF_PLUGIN_CACHE_DIR) and coreutils. The work
# directory goes under TMPDIR: an init without a plugin cache downloads the
# provider into it.

set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly MODULE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly HARNESS_REPO="${HARNESS_REPO:-$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)}"
readonly HARNESS_COMMIT="${HARNESS_COMMIT:-$(git -C "${HARNESS_REPO}" rev-parse HEAD)}"
readonly ROUND_ID="r2-dry"
readonly LANES='["moq-ffmpeg", "srt-obs-120"]'
readonly FFMPEG_ONLY_LANES='["moq-ffmpeg", "srt-ffmpeg-120"]'
readonly MEDIA_BUILD_ID="20261022-000000"
readonly BUILDINFO_WAIVER="dry-run: allowed by the test, 2026-10-23, smoke test only"
# A commit that no repository has.
readonly UNKNOWN_COMMIT="0123456789abcdef0123456789abcdef01234567"
# By hand from benchmark/tests/ at the harness commit: suite 1 has 45 s of
# phases and one case; suite 5 has 90 s and two cases. With two lanes, of 30 s
# (FFmpeg) and 50 s (OBS) overhead: (600 + 45 x 2 + 80 + 90 x 2 + 2 x 80) x 1.5.
readonly EXPECTED_MAX_RUN_SECONDS=1665
# Rows of the metrics table for 3 replicas: (test 1: 1 phase, 5.1 and 5.2: 3
# phases each) x 2 lanes x 3 replicas.
readonly EXPECTED_METRIC_ROWS=42
# R1's ten lanes in R1's order and the compose profile each runs at v1.2.0. With
# suite 1 (45 s, one case) the estimate is (1500 + 45 x 10 + 10 x 30) x 1.5 = 3375 s.
readonly R1_LANES='["rtmp", "srt-0", "srt-125", "webrtc", "moq-direct-125", "moq-direct", "moq-direct-inf", "moq-direct-125-asc", "moq-direct-asc", "moq-direct-inf-asc"]'
readonly R1_LANE_PROFILES='{ rtmp = "rtmp", srt-0 = "srt", srt-125 = "srt", webrtc = "webrtc-gstreamer", moq-direct-125 = "moq-direct", moq-direct = "moq-direct", moq-direct-inf = "moq-direct", moq-direct-125-asc = "moq-direct", moq-direct-asc = "moq-direct", moq-direct-inf-asc = "moq-direct" }'
# A round of the fake cells takes seconds: one that loops ends as a failure.
readonly SCENARIO_TIMEOUT_SECONDS=120
# The 404 of an earlier round (2026-10-27), for a VM that is no cell of this round.
readonly BRIDGE_R1_NOT_FOUND="Error deleting instance: googleapi: Error 404: The resource 'projects/my-gcp-project/zones/us-west1-a/instances/mhv27-bridge-r1-r03-a1' was not found, notFound"

WORK_DIR=""
REAL_TERRAFORM=""
# The R1 fixture: a harness with v1.2.0's protocols.py and suites and a moq
# submodule, filled in by make_r1_harness.
R1_HARNESS="" R1_HARNESS_COMMIT="" R1_SUBMODULE_COMMIT="" R1_SUBMODULE_URL=""

main() {
  local scenarios=("$@")
  [[ ${#scenarios[@]} -gt 0 ]] || scenarios=(happy-path stockout-first-zone stockout-all-zones install-fails-once
    benchmark-fails vm-gone vm-kept-on-failure self-deletes-before-apply self-deletes-before-refresh recreate-vm-alive describe-denied
    destroy-race destroy-race-twice destroy-404-vm-alive destroy-fails apply-race apply-error-finished-replica quota-clamps too-long without-yes inventory-leftover inventory-without-control inventory-other-round
    apply-404-bare apply-404-bare-many apply-404-foreign apply-503-bare destroy-404-bare
    rejects-suite-4 suite-missing-at-commit impersonation networks-full
    source-missing ffmpeg-missing ffmpeg-two obs-debs-missing obs-debs-not-needed buildinfo-missing-without-waiver
    buildinfo-missing-with-waiver media-build-status-failed bucket-unreadable
    upload-source upload-source-unknown-commit upload-source-exists upload-source-exists-mismatch
    cpus-pinned cpus-beyond-machine cpus-beyond-smt-off cpus-partial rate-check-hook
    r1-check r1-profile-mismatch upload-source-r1 upload-source-r1-without-submodules
    lanes-new-in-harness stale-index-lock lane-not-in-harness lane-profile-mismatch kernel-cc-check seeds-check seeds-unsupported
    libmoq-pin-branch libmoq-pin-branch-waived libmoq-arg-missing libmoq-buildinfo-differs libmoq-buildinfo-not-sha
    libmoq-buildinfo-not-sha-waived summary-cc-mixed summary-cc-undeclared)

  REAL_TERRAFORM="$(command -v terraform)"
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/run-round-dry-run.XXXXXX")"
  trap 'rm -rf "${WORK_DIR}"' EXIT
  prepare_module
  if git -C "${HARNESS_REPO}" rev-parse --verify -q 'v1.2.0^{commit}' >/dev/null; then
    make_r1_harness
  else
    # The r1 scenarios read R1's harness, the tag v1.2.0, which a checkout
    # without that release lacks: they are skipped, not failed.
    local kept=() s
    for s in "${scenarios[@]}"; do
      if needs_r1_harness "${s}"; then echo "SKIP ${s}: ${HARNESS_REPO} has no tag v1.2.0"; else kept+=("${s}"); fi
    done
    scenarios=("${kept[@]}")
    [[ ${#scenarios[@]} -gt 0 ]] || return 0
  fi

  local failures=0 scenario
  for scenario in "${scenarios[@]}"; do
    if run_scenario "${scenario}"; then
      echo "PASS ${scenario}"
    else
      echo "FAIL ${scenario}"
      failures=$((failures + 1))
    fi
  done
  [[ ${#scenarios[@]} -eq 1 ]] && sed "s|${WORK_DIR}|<work>|g" "${WORK_DIR}/${scenarios[0]}/run.log"
  [[ ${failures} -eq 0 ]]
}

# A copy of the module with run-round.sh in it, initialised once, the
# operator's shared terraform.tfvars, and the source tarballs the bucket
# fixtures use: the harness commit's, and its parent's for a wrong object.
prepare_module() {
  git -C "${HARNESS_REPO}" archive --format=tar.gz -o "${WORK_DIR}/source.tar.gz" "${HARNESS_COMMIT}"
  git -C "${HARNESS_REPO}" archive --format=tar.gz -o "${WORK_DIR}/parent-source.tar.gz" "${HARNESS_COMMIT}~1"
  local module="${WORK_DIR}/module"
  mkdir -p "${module}/tests"
  cp "${MODULE_DIR}"/*.tf "${MODULE_DIR}/.terraform.lock.hcl" "${MODULE_DIR}/cell-startup.sh" "${MODULE_DIR}/run-round.sh" \
    "${MODULE_DIR}/rate-check" "${module}/"
  cp "${MODULE_DIR}/tests/fake-credentials.json" "${module}/tests/"
  (cd "${module}" && "${REAL_TERRAFORM}" init -backend=false -input=false > "${WORK_DIR}/init.log" 2>&1) \
    || { cat "${WORK_DIR}/init.log" >&2; exit 1; }
  cat > "${module}/terraform.tfvars" <<'EOF'
project_id          = "test-project"
expected_project_id = "test-project"
credentials_file    = "tests/fake-credentials.json"
bucket              = "test-bucket"
EOF
}

run_scenario() {
  local scenario="$1"
  local root="${WORK_DIR}/${scenario}"
  mkdir -p "${root}/bin" "${root}/rounds" "${root}/bucket" "${root}/cloud"/{instances,disks,networks,subnets,firewalls,routers,service-accounts,workspaces}
  install_stubs "${root}"
  touch "${root}/commands.log"
  write_round_file "${root}" "${scenario}"
  write_quotas "${root}" "${scenario}"
  [[ "${scenario}" == "inventory-without-control" ]] || touch "${root}/cloud/networks/default"
  # Another round whose id starts with this one's, still running: its network
  # and firewall show up in this round's name= listings.
  if [[ "${scenario}" == "inventory-other-round" ]]; then
    touch "${root}/cloud/networks/mhv27-bench-r2-dry-bbr" "${root}/cloud/firewalls/mhv27-allow-iap-ssh-r2-dry-bbr"
  fi

  local harness_repo="${HARNESS_REPO}"
  [[ "${scenario}" == "suite-missing-at-commit" ]] && harness_repo="$(make_harness_without_suite_7 "${root}")"
  case "${scenario}" in
    lanes-new-in-harness) harness_repo="$(make_harness_with_lanes "${root}" moq-obs-sdt125-desc=moq-obs moq-ffmpeg-sdt125-desc=moq-ffmpeg)" ;;
    stale-index-lock)
      # A lock git left 30 min ago in a fixture harness (never in HARNESS_REPO).
      harness_repo="$(make_harness_with_lanes "${root}")"
      touch -d '30 minutes ago' "${harness_repo}/.git/index.lock" ;;
    lane-profile-mismatch) harness_repo="$(make_harness_with_lanes "${root}" moq-obs-asc=moq-ffmpeg)" ;;
    seeds-check | summary-cc-mixed) harness_repo="$(SEED_RUNNER=true make_harness_with_lanes "${root}")" ;;
    seeds-unsupported) harness_repo="$(NO_SEED_RUNNER=true make_harness_with_lanes "${root}")" ;;
    libmoq-pin-branch*) harness_repo="$(LIBMOQ_PIN=benchmark-system make_harness_with_lanes "${root}")" ;;
    libmoq-arg-missing) harness_repo="$(LIBMOQ_ARG_MISSING=true make_harness_with_lanes "${root}")" ;;
  esac
  is_r1_scenario "${scenario}" && harness_repo="${R1_HARNESS}"
  seed_bucket "${root}" "${scenario}" "${harness_repo}"

  [[ "${scenario}" == "rate-check-hook" ]] \
    && echo '{"moq-ffmpeg": {"mbps": 4.0, "source_round": "r2-build-verify"}, "srt-obs-120": {"mbps": 0.4, "source_round": "r2-build-verify"}}' \
      > "${root}/rates.json"

  local round_file="${root}/rounds/${ROUND_ID}.tfvars"
  local args=(run "${round_file}" --yes)
  case "${scenario}" in
    without-yes) args=(run "${round_file}") ;;
    obs-debs-not-needed | buildinfo-missing-with-waiver | cpus-* | r1-check | r1-profile-mismatch) args=(check "${round_file}") ;;
    lanes-new-in-harness | stale-index-lock | lane-not-in-harness | lane-profile-mismatch | kernel-cc-check | seeds-*) args=(check "${round_file}") ;;
    libmoq-pin-branch* | libmoq-arg-missing | libmoq-buildinfo-differs | libmoq-buildinfo-not-sha-waived) args=(check "${round_file}") ;;
    upload-source*) args=(upload-source "${round_file}" --yes) ;;
  esac
  : > "${root}/run.log"
  # The steps before the scenario's command: check must stop as run does; an
  # upload without --yes must write nothing.
  case "${scenario}" in
    source-missing)
      local check_exit=0
      run_round_script "${root}" "${harness_repo}" check "${round_file}" || check_exit=$?
      echo "${check_exit}" > "${root}/check-exit-code" ;;
    upload-source)
      run_round_script "${root}" "${harness_repo}" upload-source "${round_file}" \
        || echo "upload without --yes exit $?" >> "${root}/run.log"
      find "${root}/bucket/sources" -type f > "${root}/sources-without-yes" ;;
  esac
  local exit_code=0
  run_round_script "${root}" "${harness_repo}" "${args[@]}" || exit_code=$?
  echo "${exit_code}" > "${root}/exit-code"

  if [[ "${scenario}" == "without-yes" ]]; then
    run_round_script "${root}" "${harness_repo}" destroy "${round_file}" || echo "destroy exit $?" >> "${root}/run.log"
  fi
  check_scenario "${root}" "${scenario}"
}

# run_round_script ROOT HARNESS_REPO ARGS... -- run-round.sh in a clean
# environment, against the scenario's stubs; its output goes to run.log.
run_round_script() {
  local root="$1" harness_repo="$2"
  shift 2
  local rate_references=()
  [[ -f "${root}/rates.json" ]] && rate_references=(RATE_REFERENCES="${root}/rates.json")
  env -i HOME="${root}" PATH="${root}/bin:/usr/bin:/bin" TMPDIR="${root}" "${rate_references[@]}" \
    CLOUDSDK_CONFIG="${root}/gcloud-config" TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-}" \
    REAL_TERRAFORM="${REAL_TERRAFORM}" STUB_ROOT="${root}" SCENARIO="$(basename "${root}")" ROUND_ID="${ROUND_ID}" \
    HARNESS_REPO="${harness_repo}" ROUND_STATE_ROOT="${root}/state" POLL_SECONDS=0 \
    timeout "${SCENARIO_TIMEOUT_SECONDS}" bash "${WORK_DIR}/module/run-round.sh" "$@" >> "${root}/run.log" 2>&1
}

check_scenario() {
  local root="$1" scenario="$2"
  case "${scenario}" in
    happy-path)
      expect_exit "${root}" 0 \
        && expect_batches "${root}" "r01:us-west1-a:1,r02:us-west1-a:1" "r03:us-west1-a:1" \
        && expect_max_cells_per_apply "${root}" 2 \
        && expect_max_run_seconds "${root}" \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && expect_destroyed_and_empty "${root}" \
        && expect_summary "${root}" \
        && expect_cc_line "${root}" cubic "cubic in 9/9 MoQ lanes" "unset (kernel default)" unset \
        && grep -qx 'Send-rate check: skipped, RATE_REFERENCES is not set.' "${root}/state/${ROUND_ID}/summary.md" \
        && [[ ! -e "${root}/state/${ROUND_ID}/rate-check.json" ]] \
        && expect_preflight_passed "${root}" \
        && expect_current_layout_by_default "${root}" \
        && grep -qF 'kernel TCP congestion control: left as the image has it (recorded in the provenance)' "${root}/run.log" \
        && grep -qF 'netem seeds: no --seed (seed_base unset); each suite takes its own' "${root}/run.log" \
        && grep -qF "libmoq: the cells build the receiver with BUILDINFO.md's libmoq commit (subscribers/moq/Dockerfile at ${HARNESS_COMMIT} defaults LIBMOQ_COMMIT to '$(git -C "${HARNESS_REPO}" show "${HARNESS_COMMIT}:subscribers/moq/Dockerfile" | sed -n 's/^ARG LIBMOQ_COMMIT=//p')')" "${root}/run.log" \
        && expect_forgotten "${root}" r01 r02 r03 \
        && expect_no_not_found_error "${root}" ;;
    rate-check-hook)
      expect_exit "${root}" 0 \
        && expect_summary "${root}" \
        && expect_rate_check "${root}" ;;
    stockout-first-zone)
      expect_exit "${root}" 0 \
        && expect_batches "${root}" "r01:us-west1-a:1,r02:us-west1-a:1" "r01:us-west1-b:1,r02:us-west1-b:1" \
          "r03:us-west1-a:1" "r03:us-west1-b:1" \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && expect_attempts "${root}" r01 '[{"attempt":1,"zone":"us-west1-b","outcome":"succeeded"}]' \
        && expect_destroyed_and_empty "${root}" ;;
    stockout-all-zones)
      expect_exit "${root}" 1 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"exhausted","r03":"succeeded"}' \
        && grep -q 'r02: no zone of us-west1-a,us-west1-b could host it; the round goes on without it' "${root}/run.log" \
        && expect_destroyed_and_empty "${root}" \
        && grep -q '^| r02 | 1 | us-west1-b | exhausted | no zone could host it; .* | - | - |$' "${root}/state/${ROUND_ID}/summary.md" ;;
    install-fails-once)
      expect_exit "${root}" 0 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && expect_attempts "${root}" r01 '[{"attempt":1,"zone":"us-west1-a","outcome":"infra-failure"},{"attempt":2,"zone":"us-west1-a","outcome":"succeeded"}]' \
        && jq -e '.outcome == "failed" and .stage == "install"' "${root}/bucket/runs/${ROUND_ID}/r01/a1/status.json" >/dev/null \
        && jq -e '.outcome == "succeeded"' "${root}/bucket/runs/${ROUND_ID}/r01/a2/status.json" >/dev/null \
        && grep -q 'r01:us-west1-a:2' "${root}/cloud/applies.log" ;;
    benchmark-fails)
      expect_exit "${root}" 1 \
        && expect_states "${root}" '{"r01":"failed","r02":"succeeded","r03":"succeeded"}' \
        && expect_attempts "${root}" r01 '[{"attempt":1,"zone":"us-west1-a","outcome":"failed"}]' \
        && ! grep -q 'r01:[^,]*:2' "${root}/cloud/applies.log" \
        && expect_destroyed_and_empty "${root}" ;;
    vm-gone)
      expect_exit "${root}" 0 \
        && expect_attempts "${root}" r01 '[{"attempt":1,"zone":"us-west1-a","outcome":"infra-failure"},{"attempt":2,"zone":"us-west1-a","outcome":"succeeded"}]' \
        && grep -q 'r01: VM gone without status.json; retrying as attempt 2' "${root}/run.log" ;;
    vm-kept-on-failure)
      expect_exit "${root}" 1 \
        && expect_states "${root}" '{"r01":"failed","r02":"succeeded","r03":"failed"}' \
        && expect_forgotten "${root}" r02 \
        && expect_not_forgotten "${root}" r01 r03 \
        && expect_destroyed_alive "${root}" "apply mhv27-${ROUND_ID}-r01-a1" "destroy mhv27-${ROUND_ID}-r03-a1" \
        && expect_destroyed_and_empty "${root}" \
        && expect_no_not_found_error "${root}" ;;
    self-deletes-before-apply)
      expect_exit "${root}" 0 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && expect_forgotten "${root}" r01 r02 r03 \
        && expect_created_once "${root}" \
        && expect_destroyed_and_empty "${root}" \
        && expect_no_not_found_error "${root}" ;;
    self-deletes-before-refresh)
      expect_created_once "${root}" \
        && expect_exit "${root}" 0 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && grep -qF "r02: the plan creates VM mhv27-${ROUND_ID}-r02-a1 in us-west1-a again, which deleted itself after the check; leaving r02 out of the cells map and planning again" "${root}/run.log" \
        && expect_batches "${root}" "r01:us-west1-a:1,r02:us-west1-a:1" "r03:us-west1-a:1" \
        && expect_attempts "${root}" r02 '[{"attempt":1,"zone":"us-west1-a","outcome":"succeeded"}]' \
        && expect_destroyed_and_empty "${root}" ;;
    recreate-vm-alive)
      expect_exit "${root}" 1 \
        && grep -qF "the plan creates VM mhv27-${ROUND_ID}-r02-a1 in us-west1-a again, which is not in the Terraform state but Compute Engine still describes; nothing was applied" "${root}/run.log" \
        && expect_terraform_runs "${root}" apply 1 \
        && expect_created_once "${root}" \
        && expect_not_forgotten "${root}" r02 ;;
    destroy-race)
      expect_exit "${root}" 0 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && expect_gone_on_delete "${root}" destroy.log r03 \
        && grep -qF "destroy: VM mhv27-${ROUND_ID}-r03-a1 in us-west1-a deleted itself while terraform deleted it; forgetting the self-deleted cells and destroying once more" "${root}/run.log" \
        && expect_forgotten "${root}" r01 r02 \
        && grep -qF "r03: VM mhv27-${ROUND_ID}-r03-a1 in us-west1-a deleted itself; removed google_compute_instance.cell[\"r03\"] from the Terraform state" "${root}/run.log" \
        && expect_terraform_runs "${root}" destroy 2 \
        && expect_destroyed_and_empty "${root}" ;;
    destroy-race-twice)
      expect_exit "${root}" 1 \
        && expect_gone_on_delete "${root}" destroy.log r01 \
        && expect_gone_on_delete "${root}" destroy-retry.log r02 \
        && grep -qF "terraform destroy failed again after forgetting the self-deleted cells; see ${root}/state/${ROUND_ID}/destroy-retry.log" "${root}/run.log" \
        && expect_terraform_runs "${root}" destroy 2 \
        && [[ -e "${root}/cloud/workspaces/${ROUND_ID}" ]] \
        && ! grep -q 'inventory:' "${root}/run.log" ;;
    destroy-404-vm-alive)
      expect_exit "${root}" 1 \
        && expect_gone_on_delete "${root}" destroy.log r03 \
        && grep -qF "terraform could not delete VM mhv27-${ROUND_ID}-r03-a1 in us-west1-a (404, not found), but Compute Engine still describes it; the Terraform state is left as it is" "${root}/run.log" \
        && expect_not_forgotten "${root}" r03 \
        && expect_terraform_runs "${root}" destroy 1 ;;
    destroy-fails)
      expect_exit "${root}" 1 \
        && grep -qF "  google_compute_network.bench	Error waiting for Deleting Network: The network resource 'projects/test-project/global/networks/mhv27-bench-${ROUND_ID}' is already being used by" "${root}/run.log" \
        && grep -qF "terraform destroy failed; see ${root}/state/${ROUND_ID}/destroy.log" "${root}/run.log" \
        && ! grep -q 'destroying once more' "${root}/run.log" \
        && expect_terraform_runs "${root}" destroy 1 ;;
    apply-race)
      expect_exit "${root}" 0 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && expect_attempts "${root}" r01 '[{"attempt":1,"zone":"us-west1-a","outcome":"succeeded"}]' \
        && expect_gone_on_delete "${root}" 'apply-*.jsonl' r01 \
        && grep -qF "apply: VM mhv27-${ROUND_ID}-r01-a1 in us-west1-a deleted itself while terraform deleted it; forgetting the self-deleted cells and applying once more" "${root}/run.log" \
        && expect_batches "${root}" "r01:us-west1-a:1,r02:us-west1-a:1" "r03:us-west1-a:1" "r03:us-west1-a:1" \
        && expect_forgotten "${root}" r01 r02 r03 \
        && expect_created_once "${root}" \
        && expect_destroyed_and_empty "${root}" ;;
    apply-error-finished-replica)
      expect_exit "${root}" 1 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"running"}' \
        && expect_attempts "${root}" r01 '[{"attempt":1,"zone":"us-west1-a","outcome":"succeeded"}]' \
        && grep -qF 'apply: an error on google_compute_instance.cell["r01"], of replica r01, which this apply does not run (succeeded): Error deleting instance: googleapi: Error 503' "${root}/run.log" \
        && grep -qF 'terraform apply failed on a replica it does not run (above), whose state is left as it is' "${root}/run.log" ;;
    apply-404-bare)
      expect_exit "${root}" 0 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && expect_bare_gone_on_delete "${root}" 'apply-*.jsonl' r01 \
        && grep -qF "apply: VM mhv27-${ROUND_ID}-r01-a1 in us-west1-a deleted itself while terraform deleted it; forgetting the self-deleted cells and applying once more" "${root}/run.log" \
        && expect_forgotten_instance "${root}" r01 \
        && expect_forgotten "${root}" r02 r03 \
        && expect_batches "${root}" "r01:us-west1-a:1,r02:us-west1-a:1" "r03:us-west1-a:1" "r03:us-west1-a:1" \
        && expect_created_once "${root}" \
        && ! grep -q 'shared resource' "${root}/run.log" \
        && expect_destroyed_and_empty "${root}" ;;
    apply-404-bare-many)
      expect_exit "${root}" 0 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && expect_bare_gone_on_delete "${root}" 'apply-*.jsonl' r01 \
        && expect_bare_gone_on_delete "${root}" 'apply-*.jsonl' r02 \
        && grep -qF "apply: VM mhv27-${ROUND_ID}-r01-a1 in us-west1-a, VM mhv27-${ROUND_ID}-r02-a1 in us-west1-a deleted itself while terraform deleted it; forgetting the self-deleted cells and applying once more" "${root}/run.log" \
        && expect_forgotten_instance "${root}" r01 r02 \
        && expect_batches "${root}" "r01:us-west1-a:1,r02:us-west1-a:1" "r03:us-west1-a:1" "r03:us-west1-a:1" \
        && expect_created_once "${root}" \
        && expect_destroyed_and_empty "${root}" ;;
    apply-404-foreign)
      expect_exit "${root}" 1 \
        && grep -qF "terraform apply failed on a shared resource (-): ${BRIDGE_R1_NOT_FOUND}; see ${root}/state/${ROUND_ID}/apply-" "${root}/run.log" \
        && ! grep -q 'applying once more' "${root}/run.log" \
        && expect_terraform_runs "${root}" apply 2 \
        && expect_not_forgotten "${root}" r01 ;;
    apply-503-bare)
      expect_exit "${root}" 1 \
        && grep -qF "terraform apply failed on a shared resource (-): Error deleting instance: googleapi: Error 503: The service is currently unavailable., backendError; see ${root}/state/${ROUND_ID}/apply-" "${root}/run.log" \
        && ! grep -q 'applying once more' "${root}/run.log" \
        && expect_terraform_runs "${root}" apply 2 \
        && expect_not_forgotten "${root}" r01 ;;
    destroy-404-bare)
      expect_exit "${root}" 0 \
        && expect_states "${root}" '{"r01":"succeeded","r02":"succeeded","r03":"succeeded"}' \
        && expect_bare_gone_on_delete "${root}" destroy.log r03 \
        && grep -qF "destroy: VM mhv27-${ROUND_ID}-r03-a1 in us-west1-a deleted itself while terraform deleted it; forgetting the self-deleted cells and destroying once more" "${root}/run.log" \
        && expect_forgotten_instance "${root}" r03 \
        && expect_terraform_runs "${root}" destroy 2 \
        && expect_destroyed_and_empty "${root}" ;;
    describe-denied)
      expect_exit "${root}" 1 \
        && grep -qF "Required 'compute.instances.get' permission" "${root}/run.log" \
        && grep -q "could not tell whether VM mhv27-${ROUND_ID}-r0[12]-a1 in us-west1-a still exists (gcloud above); the Terraform state is left as it is" "${root}/run.log" \
        && expect_no_terraform "${root}" 'state rm' \
        && [[ "$(wc -l < "${root}/cloud/applies.log")" -eq 1 ]] \
        && [[ "$(jq '.instances | length' "${root}/cloud/state.json")" -eq 2 ]] ;;
    networks-full)
      expect_exit "${root}" 1 \
        && grep -q 'the NETWORKS quota is full (0 free)' "${root}/run.log" \
        && expect_no_terraform "${root}" 'plan|apply' ;;
    quota-clamps)
      expect_exit "${root}" 0 \
        && grep -q 'max_parallel 3, quota room for 2 cell(s): running 2 at a time' "${root}/run.log" \
        && expect_max_cells_per_apply "${root}" 2 ;;
    too-long)
      expect_exit "${root}" 1 \
        && grep -q "max_run_seconds ${EXPECTED_MAX_RUN_SECONDS} exceeds max_round_hours 0.4" "${root}/run.log" \
        && expect_no_terraform "${root}" 'plan|apply' ;;
    without-yes)
      expect_exit "${root}" 0 \
        && grep -q 'stopping after plan' "${root}/run.log" \
        && grep -q '^Plan: ' "${root}/run.log" \
        && grep -q '^terraform plan ' "${root}/commands.log" \
        && expect_no_terraform "${root}" 'apply' \
        && expect_destroyed_and_empty "${root}" ;;
    inventory-leftover)
      expect_exit "${root}" 1 \
        && grep -q '^disk mhv27-r2-dry-r01-a1$' "${root}/run.log" \
        && grep -q 'inventory not empty' "${root}/run.log" ;;
    inventory-without-control)
      expect_exit "${root}" 1 && grep -q 'inventory inconclusive' "${root}/run.log" ;;
    inventory-other-round)
      expect_exit "${root}" 0 && expect_destroyed_and_empty "${root}" \
        && ! grep -q 'mhv27-bench-r2-dry-bbr' "${root}/run.log" ;;
    rejects-suite-4)
      expect_exit "${root}" 1 && grep -q 'benchmark/tests/ at [0-9a-f]* has no suite 4' "${root}/run.log" \
        && expect_no_terraform "${root}" 'plan|apply' ;;
    stale-index-lock)
      expect_exit "${root}" 0 \
        && grep -qE "WARNING: ${root}/harness/.git/index.lock is 3[0-9] min old: if no git process is using it, delete it" "${root}/run.log" \
        && [[ -e "${root}/harness/.git/index.lock" ]] ;;
    lanes-new-in-harness)
      expect_exit "${root}" 0 \
        && grep -qE 'lanes and their compose profiles match benchmark/protocols.py at [0-9a-f]{40}: moq-ffmpeg=moq-ffmpeg,moq-obs-sdt125-desc=moq-obs,moq-ffmpeg-sdt125-desc=moq-ffmpeg$' "${root}/run.log" \
        && grep -qE "preflight: gs://test-bucket/sources/moq-benchmark-[0-9a-f]{40}.tar.gz and gs://test-bucket/media-builds/${MEDIA_BUILD_ID}/ have what the cells fetch" "${root}/run.log" ;;
    lane-not-in-harness)
      expect_exit "${root}" 1 \
        && grep -qF "benchmark/protocols.py at ${HARNESS_COMMIT} has no lane moq-ffmpeg-sdt125-desc" "${root}/run.log" \
        && ! grep -q '^gcloud ' "${root}/commands.log" && expect_no_terraform "${root}" 'plan|apply' ;;
    libmoq-pin-branch | libmoq-pin-branch-waived)
      expect_exit "${root}" 0 \
        && grep -qE "libmoq: the cells build the receiver with BUILDINFO.md's libmoq commit \(subscribers/moq/Dockerfile at [0-9a-f]{40} defaults LIBMOQ_COMMIT to 'benchmark-system'\)" "${root}/run.log" \
        && ! grep -q 'WARNING.*libmoq' "${root}/run.log" \
        && grep -qE "preflight: gs://test-bucket/sources/moq-benchmark-[0-9a-f]{40}.tar.gz and gs://test-bucket/media-builds/${MEDIA_BUILD_ID}/ have what the cells fetch" "${root}/run.log" ;;
    libmoq-arg-missing)
      expect_exit "${root}" 1 \
        && grep -qE "subscribers/moq/Dockerfile at [0-9a-f]{40} declares no ARG LIBMOQ_COMMIT, so the cells could not build the receiver with the media build's libmoq" "${root}/run.log" \
        && ! grep -q '^gcloud ' "${root}/commands.log" && expect_no_terraform "${root}" 'plan|apply' ;;
    libmoq-buildinfo-differs)
      expect_exit "${root}" 0 && ! grep -q 'WARNING.*libmoq' "${root}/run.log" && expect_preflight_passed "${root}" ;;
    libmoq-buildinfo-not-sha)
      expect_preflight_problem "${root}" "gs://test-bucket/media-builds/${MEDIA_BUILD_ID}/BUILDINFO.md has libmoq 'benchmark-system', not a 40-hex commit sha, so the cells cannot tell which libmoq the receiver must build" ;;
    libmoq-buildinfo-not-sha-waived)
      expect_exit "${root}" 0 \
        && grep -qF "preflight: WARNING: gs://test-bucket/media-builds/${MEDIA_BUILD_ID}/BUILDINFO.md has libmoq 'benchmark-system', not a commit sha; the cells will build the receiver with the Dockerfile's default and not verify libmoq (waiver: ${BUILDINFO_WAIVER})" "${root}/run.log" \
        && expect_preflight_passed "${root}" ;;
    summary-cc-mixed)
      expect_exit "${root}" 0 && expect_cc_line "${root}" mixed "cubic in 5/9 MoQ lanes, bbr in 3/9 MoQ lanes, not logged in 1/9 MoQ lanes" "unset (kernel default)" 20261102 ;;
    summary-cc-undeclared)
      expect_exit "${root}" 0 && expect_cc_line "${root}" "not declared" "not recorded" bbr unset ;;
    seeds-check)
      expect_exit "${root}" 0 \
        && [[ "$(grep -A3 'netem seeds of seed_base 20261102, per replica and suite:$' "${root}/run.log" | tail -n 3 | paste -sd '|' -)" \
          == "  r01: 1=696829109,5=549976944|  r02: 1=1693953216,5=723733651|  r03: 1=2005020866,5=267713066" ]] ;;
    seeds-unsupported)
      expect_exit "${root}" 1 \
        && grep -qF "seed_base is set, but benchmark/runner.py at $(git -C "${root}/harness" rev-parse HEAD) takes no --seed" "${root}/run.log" \
        && ! grep -q '^gcloud ' "${root}/commands.log" && expect_no_terraform "${root}" 'plan|apply' ;;
    kernel-cc-check)
      expect_exit "${root}" 0 \
        && grep -qF 'kernel TCP congestion control: bbr, set by each cell before its first container; TCP lanes it applies to: rtmp-obs' "${root}/run.log" ;;
    lane-profile-mismatch)
      expect_exit "${root}" 1 \
        && grep -qE 'lane moq-obs-asc runs compose profile moq-ffmpeg at [0-9a-f]{40}, but the module derives moq-obs$' "${root}/run.log" \
        && expect_no_terraform "${root}" 'plan|apply' ;;
    suite-missing-at-commit)
      expect_exit "${root}" 1 && grep -q 'benchmark/tests/ at [0-9a-f]* has no suite 7' "${root}/run.log" \
        && expect_no_terraform "${root}" 'plan|apply' ;;
    impersonation)
      expect_exit "${root}" 0 \
        && [[ "$(grep -c '^gcloud ' "${root}/commands.log")" -gt 0 ]] \
        && ! grep '^gcloud ' "${root}/commands.log" | grep -qv -- '--impersonate-service-account deployer@test-project.iam.gserviceaccount.com' ;;
    source-missing)
      expect_exit "${root}" 1 \
        && [[ "$(cat "${root}/check-exit-code")" == 1 ]] \
        && [[ "$(grep -c "^  gs://test-bucket/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz is missing: run ./run-round.sh upload-source .*/rounds/${ROUND_ID}.tfvars --yes$" "${root}/run.log")" -eq 2 ]] \
        && expect_preflight_stopped "${root}" 2 ;;
    ffmpeg-missing)
      expect_preflight_problem "${root}" "/ has 0 ffmpeg-*-linux-x86_64.tar.gz, the cells need exactly one" ;;
    ffmpeg-two)
      expect_preflight_problem "${root}" "/ has 2 ffmpeg-*-linux-x86_64.tar.gz, the cells need exactly one" ;;
    obs-debs-missing)
      expect_preflight_problem "${root}" "/ has 0 obs-moq-*.deb, the cells need exactly one" \
        && ! grep -q 'obs-studio-' "${root}/run.log" ;;
    obs-debs-not-needed)
      expect_exit "${root}" 0 && expect_preflight_passed "${root}" ;;
    buildinfo-missing-without-waiver)
      expect_preflight_problem "${root}" "/BUILDINFO.md is missing, so the cells cannot tell which libmoq the receiver must build" ;;
    buildinfo-missing-with-waiver)
      expect_exit "${root}" 0 \
        && grep -qF "preflight: WARNING: gs://test-bucket/media-builds/${MEDIA_BUILD_ID}/ has no BUILDINFO.md; the cells will not verify libmoq (waiver: ${BUILDINFO_WAIVER})" "${root}/run.log" \
        && expect_preflight_passed "${root}" ;;
    media-build-status-failed)
      expect_preflight_problem "${root}" '/status.json does not say succeeded ({"outcome":"failed","stage":"build"})' ;;
    bucket-unreadable)
      expect_exit "${root}" 1 \
        && grep -q "could not list gs://test-bucket/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" "${root}/run.log" \
        && expect_no_terraform "${root}" 'plan|apply' ;;
    cpus-pinned)
      expect_exit "${root}" 0 \
        && grep -qE 'CPU pinning: publisher 1-5, subscriber 6, housekeeping 7, x264 threads 5; CPUs left to the kernel and dockerd: 0$' "${root}/run.log" \
        && expect_preflight_passed "${root}" ;;
    cpus-beyond-machine)
      expect_exit "${root}" 1 \
        && grep -qF 'CPU pinning names CPU 8, but a t2d-standard-8 cell with threads_per_core default has 8 CPUs (0-7)' "${root}/run.log" \
        && ! grep -q '^gcloud ' "${root}/commands.log" && expect_no_terraform "${root}" 'plan|apply' ;;
    cpus-beyond-smt-off)
      expect_exit "${root}" 1 \
        && grep -qF 'CPU pinning names CPU 8, but a c2d-standard-16 cell with threads_per_core 1 has 8 CPUs (0-7)' "${root}/run.log" \
        && expect_no_terraform "${root}" 'plan|apply' ;;
    cpus-partial)
      expect_exit "${root}" 1 && grep -q 'CPU pinning is all or none' "${root}/run.log" \
        && grep -q 'terraform rejects' "${root}/run.log" && expect_no_terraform "${root}" 'plan|apply' ;;
    upload-source)
      expect_exit "${root}" 0 \
        && grep -q 'stopping before the upload: it writes to the bucket; run again with --yes' "${root}/run.log" \
        && [[ ! -s "${root}/sources-without-yes" ]] \
        && grep -q "^gcloud storage cp --no-clobber .* gs://test-bucket/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz " "${root}/commands.log" \
        && [[ "$(git get-tar-commit-id < <(gzip -dc "${root}/bucket/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz"))" == "${HARNESS_COMMIT}" ]] \
        && grep -q "uploaded gs://test-bucket/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" "${root}/run.log" \
        && expect_no_temporaries "${root}" ;;
    upload-source-unknown-commit)
      expect_exit "${root}" 1 \
        && grep -qF "harness_commit ${UNKNOWN_COMMIT} is not in ${HARNESS_REPO}: fetch it (git -C ${HARNESS_REPO} fetch origin ${UNKNOWN_COMMIT})" "${root}/run.log" \
        && ! grep -q '^gcloud storage cp' "${root}/commands.log" \
        && [[ -z "$(find "${root}/bucket/sources" -type f)" ]] ;;
    upload-source-exists)
      expect_exit "${root}" 0 \
        && grep -q "already exists and is a git archive of ${HARNESS_COMMIT}: nothing to upload" "${root}/run.log" \
        && expect_source_untouched "${root}" "${WORK_DIR}/source.tar.gz" \
        && expect_no_temporaries "${root}" ;;
    upload-source-exists-mismatch)
      expect_exit "${root}" 1 \
        && grep -q "moq-benchmark-${HARNESS_COMMIT}.tar.gz exists but is $(git -C "${HARNESS_REPO}" rev-parse "${HARNESS_COMMIT}~1"), not ${HARNESS_COMMIT}, so the cells will refuse it" "${root}/run.log" \
        && expect_source_untouched "${root}" "${WORK_DIR}/parent-source.tar.gz" \
        && expect_no_temporaries "${root}" ;;
    r1-check)
      expect_exit "${root}" 0 \
        && grep -qF "lanes and their compose profiles match benchmark/protocols.py at ${R1_HARNESS_COMMIT}: rtmp=rtmp,srt-0=srt,srt-125=srt,webrtc=webrtc-gstreamer,moq-direct-125=moq-direct,moq-direct=moq-direct,moq-direct-inf=moq-direct,moq-direct-125-asc=moq-direct,moq-direct-asc=moq-direct,moq-direct-inf-asc=moq-direct" "${root}/run.log" \
        && grep -qF "preflight: gs://test-bucket/sources/moq-benchmark-${R1_HARNESS_COMMIT}-with-submodules.tar.gz is there; harness layout r1-v1.2.0 fetches no media build" "${root}/run.log" \
        && ! grep -q 'media-builds' "${root}/commands.log" \
        && grep -qF 'estimate: 2250 s x 150% = max_run_seconds 3375' "${root}/run.log" ;;
    r1-profile-mismatch)
      expect_exit "${root}" 1 \
        && grep -qF "lane webrtc runs compose profile webrtc-gstreamer at ${R1_HARNESS_COMMIT}, but lane_profiles says webrtc" "${root}/run.log" ;;
    upload-source-r1)
      expect_exit "${root}" 0 && expect_r1_tarball "${root}" && expect_no_temporaries "${root}" ;;
    upload-source-r1-without-submodules)
      expect_exit "${root}" 1 \
        && grep -qF "harness layout r1-v1.2.0 takes the moq submodule from harness_commit ${HARNESS_COMMIT}, which has no submodules" "${root}/run.log" \
        && [[ -z "$(find "${root}/bucket/sources" -type f)" ]] && expect_no_temporaries "${root}" ;;
    *) echo "unknown scenario ${scenario}" >&2; return 1 ;;
  esac
}

# The scenarios that run against the R1 fixture harness.
is_r1_scenario() {
  [[ "$1" == r1-* || "$1" == upload-source-r1 ]]
}

needs_r1_harness() {
  is_r1_scenario "$1" || [[ "$1" == "upload-source-r1-without-submodules" ]]
}

# The uploaded tarball of the R1 fixture: the superproject's commit ID, the
# submodule's files under moq/, and the manifest the cell reads, with the
# submodule's commit and URL.
expect_r1_tarball() {
  local tarball="$1/bucket/sources/moq-benchmark-${R1_HARNESS_COMMIT}-with-submodules.tar.gz" entries entry
  [[ -f "${tarball}" ]] || { echo "  no ${tarball##*/} uploaded" >&2; return 1; }
  [[ "$(git get-tar-commit-id < <(gzip -dc "${tarball}"))" == "${R1_HARNESS_COMMIT}" ]] \
    || { echo "  the tarball's commit ID is not ${R1_HARNESS_COMMIT}" >&2; return 1; }
  entries="$(tar -tzf "${tarball}")"
  for entry in moq/Cargo.toml moq/Cargo.lock moq/rs/moq-gst/Cargo.toml benchmark/protocols.py .mhv27-submodules.tsv; do
    grep -qxF "${entry}" <<< "${entries}" || { echo "  the tarball lacks ${entry}" >&2; return 1; }
  done
  [[ "$(tar -xzOf "${tarball}" .mhv27-submodules.tsv)" == "moq"$'\t'"${R1_SUBMODULE_COMMIT}"$'\t'"${R1_SUBMODULE_URL}" ]] \
    || { echo "  manifest: $(tar -xzOf "${tarball}" .mhv27-submodules.tsv)" >&2; return 1; }
  [[ "$(tar -xzOf "${tarball}" moq/Cargo.lock)" == "# lock" ]] \
    || { echo "  moq/Cargo.lock is not the one of the recorded commit" >&2; return 1; }
  grep -qF "submodule moq: ${R1_SUBMODULE_COMMIT} from " "$1/run.log" || { echo "  no submodule line in the log" >&2; return 1; }
}

# A round file that does not name a harness layout runs the current one, with
# the interceptor monitor off.
expect_current_layout_by_default() {
  grep -q ', harness layout current$' "$1/run.log" \
    && grep -q 'interceptor monitor: counters false, pcap false (snaplen 128), queue backlog false$' "$1/run.log" \
    || { echo "  the round file without harness_layout did not run the current layout with the monitor off" >&2; return 1; }
}

# The preflight names the problem and stops run --yes before any plan.
expect_preflight_problem() {
  grep -qF -- "$2" "$1/run.log" || { echo "  no preflight problem '$2'" >&2; return 1; }
  expect_exit "$1" 1 && expect_preflight_stopped "$1" 1
}

expect_preflight_stopped() {
  [[ "$(grep -c 'preflight: the bucket lacks what the cells fetch (above); nothing was planned' "$1/run.log")" -eq "$2" ]] \
    || { echo "  the preflight did not stop $2 time(s)" >&2; return 1; }
  expect_no_terraform "$1" 'plan|apply'
}

expect_preflight_passed() {
  grep -qF "preflight: gs://test-bucket/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz and gs://test-bucket/media-builds/${MEDIA_BUILD_ID}/ have what the cells fetch" "$1/run.log" \
    || { echo "  the preflight did not pass" >&2; return 1; }
}

# The object the scenario seeded is still there, byte for byte, and nothing
# tried to write it.
expect_source_untouched() {
  cmp -s "$2" "$1/bucket/sources/moq-benchmark-${HARNESS_COMMIT}.tar.gz" || { echo "  the source object changed" >&2; return 1; }
  ! grep -q '^gcloud storage cp --no-clobber' "$1/commands.log" || { echo "  an upload ran" >&2; return 1; }
}

# run-round.sh's TMPDIR is the scenario's root: mktemp leaves tmp.* there.
expect_no_temporaries() {
  local left
  left="$(find "$1" -maxdepth 1 -name 'tmp.*')"
  [[ -z "${left}" ]] || { echo "  temporaries left: ${left}" >&2; return 1; }
}

expect_exit() {
  local actual
  actual="$(cat "$1/exit-code")"
  [[ "${actual}" == "$2" ]] || { echo "  exit code ${actual}, expected $2" >&2; return 1; }
}

# The first applies, in order, each as replica:zone:attempt of its cells map.
expect_batches() {
  local root="$1"
  shift
  local expected actual
  expected="$(printf '%s\n' "$@")"
  actual="$(head -n $# "${root}/cloud/applies.log" | cut -d' ' -f1)"
  [[ "${actual}" == "${expected}" ]] || { echo "  applies: $(paste -sd ' ' <<< "${actual}"), expected $*" >&2; return 1; }
}

expect_max_cells_per_apply() {
  local most
  most="$(awk '{ print split($1, cells, ",") }' "$1/cloud/applies.log" | sort -n | tail -n 1)"
  [[ "${most}" -le "$2" ]] || { echo "  an apply had ${most} cells, more than $2" >&2; return 1; }
}

expect_max_run_seconds() {
  local values
  values="$(cut -d' ' -f2 "$1/cloud/applies.log" | sort -u)"
  [[ "${values}" == "max_run_seconds=${EXPECTED_MAX_RUN_SECONDS}" ]] \
    || { echo "  applies got ${values}, expected max_run_seconds=${EXPECTED_MAX_RUN_SECONDS}" >&2; return 1; }
}

expect_states() {
  local states
  states="$(jq -cS '.replicas | map_values(.state)' "$1/state/${ROUND_ID}/ledger.json")"
  [[ "${states}" == "$(jq -cS . <<< "$2")" ]] || { echo "  states ${states}, expected $2" >&2; return 1; }
}

expect_attempts() {
  local attempts
  attempts="$(jq -cS --arg r "$2" '.replicas[$r].attempts | map({attempt, zone, outcome})' "$1/state/${ROUND_ID}/ledger.json")"
  [[ "${attempts}" == "$(jq -cS . <<< "$3")" ]] || { echo "  $2 attempts ${attempts}, expected $3" >&2; return 1; }
}

expect_no_terraform() {
  ! grep -qE "^terraform ($2) " "$1/commands.log" || { echo "  terraform $2 ran" >&2; return 1; }
}

# expect_forgotten ROOT REPLICA... -- each replica's attempt-1 VM, gone, left
# the state with its IAM member, before an apply or the destroy needed it.
expect_forgotten() {
  local root="$1" replica instance member
  shift
  for replica in "$@"; do
    instance="google_compute_instance.cell[\"${replica}\"]"
    member="google_compute_instance_iam_member.cell_self_delete[\"${replica}\"]"
    grep -qF "terraform state rm ${instance} ${member}" "${root}/commands.log" \
      && grep -qF "${replica}: VM mhv27-${ROUND_ID}-${replica}-a1 in us-west1-a deleted itself; removed ${instance} ${member} from the Terraform state" "${root}/run.log" \
      || { echo "  ${replica} was not removed from the state" >&2; return 1; }
  done
}

expect_not_forgotten() {
  local root="$1" replica
  shift
  for replica in "$@"; do
    ! grep -qF "terraform state rm google_compute_instance.cell[\"${replica}\"]" "${root}/commands.log" \
      || { echo "  ${replica} was removed from the state while its VM was alive" >&2; return 1; }
  done
}

# No apply or destroy tried to delete a VM that was gone.
expect_no_not_found_error() {
  local hits
  hits="$(grep -rl 'Error 404' "$1/state/${ROUND_ID}" || true)"
  [[ -z "${hits}" ]] || { echo "  terraform hit a gone VM: ${hits//$1/<root>}" >&2; return 1; }
}

# expect_terraform_runs ROOT COMMAND COUNT
expect_terraform_runs() {
  local runs
  runs="$(grep -c "^terraform $2 " "$1/commands.log" || true)"
  [[ "${runs}" -eq "$3" ]] || { echo "  terraform $2 ran ${runs} time(s), expected $3" >&2; return 1; }
}

# expect_gone_on_delete ROOT LOG_GLOB REPLICA -- terraform's delete of the
# replica's attempt-1 VM failed with the 404 of a VM already gone, in a log of
# round-state matching LOG_GLOB.
expect_gone_on_delete() {
  local text="Error deleting instance: googleapi: Error 404: The resource 'projects/test-project/zones/us-west1-a/instances/mhv27-${ROUND_ID}-$3-a1' was not found, notFound"
  grep -qF "${text}" "$1/state/${ROUND_ID}"/$2 2>/dev/null || { echo "  no 404 on deleting $3 in $2" >&2; return 1; }
}

# expect_bare_gone_on_delete ROOT LOG_GLOB REPLICA -- as expect_gone_on_delete,
# with the diagnostic as Terraform 1.17 sends it: without an address.
expect_bare_gone_on_delete() {
  expect_gone_on_delete "$@" || return 1
  local text="instances/mhv27-${ROUND_ID}-$3-a1' was not found, notFound"
  ! grep -hF "${text}" "$1/state/${ROUND_ID}"/$2 | jq -e 'select(.type == "diagnostic") | .diagnostic | has("address")' > /dev/null \
    || { echo "  the 404 on deleting $3 in $2 has an address" >&2; return 1; }
}

# expect_forgotten_instance ROOT REPLICA... -- each replica's attempt-1
# instance, gone on delete after Terraform had deleted its IAM member, left the
# state alone, and the round said so.
expect_forgotten_instance() {
  local root="$1" replica instance
  shift
  for replica in "$@"; do
    instance="google_compute_instance.cell[\"${replica}\"]"
    grep -qFx "terraform state rm ${instance}" "${root}/commands.log" \
      && grep -qF "${replica}: VM mhv27-${ROUND_ID}-${replica}-a1 in us-west1-a deleted itself; removed ${instance} from the Terraform state" "${root}/run.log" \
      || { echo "  ${replica}'s instance was not removed alone from the state" >&2; return 1; }
  done
}

# expect_destroyed_alive ROOT "COMMAND VM"... -- what terraform destroyed while it was running, in order.
expect_destroyed_alive() {
  local root="$1" expected actual
  shift
  expected="$(printf '%s\n' "$@")"
  actual="$(cat "${root}/cloud/destroyed-alive.log" 2>/dev/null || true)"
  [[ "${actual}" == "${expected}" ]] || { echo "  destroyed alive: $(paste -sd ',' <<< "${actual}"), expected $*" >&2; return 1; }
}

expect_created_once() {
  local twice
  twice="$(sort "$1/cloud/created.log" | uniq -d)"
  [[ -z "${twice}" ]] || { echo "  created more than once: ${twice}" >&2; return 1; }
}

expect_destroyed_and_empty() {
  local root="$1"
  grep -q '^terraform destroy ' "${root}/commands.log" || { echo "  no terraform destroy" >&2; return 1; }
  [[ ! -e "${root}/cloud/workspaces/${ROUND_ID}" ]] || { echo "  workspace ${ROUND_ID} not deleted" >&2; return 1; }
  grep -q "inventory: nothing of round ${ROUND_ID} left (control: found network default)" "${root}/run.log" \
    || { echo "  no empty inventory" >&2; return 1; }
}

# The cell table: 30 min each (the fake cells finish 1800 s after creation) at
# 0.349768 USD/h; the metrics table: every test case, phase, lane and replica,
# with the values the fake cell of that replica wrote.
expect_summary() {
  local summary="$1/state/${ROUND_ID}/summary.md" rows
  [[ -f "${summary}" ]] || { echo "  no summary.md" >&2; return 1; }
  # The orchestrator starts the clock when apply returns, a second or two
  # after the fake VM was created.
  [[ "$(grep -cE '\| succeeded \| - \| (29m5[89]s|30m00s) \| 0\.17 \|' "${summary}")" -eq 3 ]] \
    || { echo "  cell table:" >&2; grep '^| r' "${summary}" | head -n 3 >&2; return 1; }
  grep -qE 'Total: (89|90) min of t2d-standard-8, about 0\.52 USD' "${summary}" || { echo "  no total" >&2; return 1; }
  rows="$(grep -c '^| [0-9]' "${summary}")"
  [[ "${rows}" -eq "${EXPECTED_METRIC_ROWS}" ]] || { echo "  ${rows} metric rows, expected ${EXPECTED_METRIC_ROWS}" >&2; return 1; }
  grep -q '^| 5.2 | Recovery | srt-obs-120 | r03 | 103 | 203 | 1 |$' "${summary}" \
    || { echo "  no row for 5.2 Recovery srt-obs-120 r03" >&2; return 1; }
  expect_results_without_media "$1"
}

# The summary's local copy of the round has every *.json, *.csv, *.log and *.md
# the bucket has, and none of the video.h264 and audio.ogg the bucket has too.
expect_results_without_media() {
  local bucket="$1/bucket/runs/${ROUND_ID}" results="$1/state/${ROUND_ID}/results/${ROUND_ID}" kept media
  kept="$(cd "${bucket}" && find . -type f \( -name '*.json' -o -name '*.csv' -o -name '*.log' -o -name '*.md' \) | sort)"
  media="$(cd "${bucket}" && find . -type f \( -name '*.h264' -o -name '*.ogg' \) | wc -l)"
  [[ "${media}" -gt 0 && "${kept}" == *'/report.json'* && "${kept}" == *'/provenance.json'* && "${kept}" == *'/status.json'* \
    && "${kept}" == *'/run.log'* && "${kept}" == *'/metrics.csv'* && "${kept}" == *'/summary/report.md'* ]] \
    || { echo "  the fake bucket lacks the media or the files the summary needs" >&2; return 1; }
  [[ "$(cd "${results}" && find . -type f | sort)" == "${kept}" ]] \
    || { echo "  local results differ from the bucket's json/csv/log/md:" >&2; diff <(echo "${kept}") <(cd "${results}" && find . -type f | sort) | head -n 5 >&2; return 1; }
}

# expect_cc_line ROOT LIBMOQ_CC OBSERVED KERNEL_CC SEED_BASE -- the line
# under the summary's header that tags the round's results.
expect_cc_line() {
  local summary="$1/state/${ROUND_ID}/summary.md"
  local expected="Media build ${MEDIA_BUILD_ID} (libmoq congestion control: $2, observed: $3), kernel congestion control $4, seed_base $5."
  [[ "$(sed -n 3p "${summary}")" == "${expected}" ]] \
    || { echo "  line 3 of summary.md: '$(sed -n 3p "${summary}")', expected '${expected}'" >&2; return 1; }
}

# The fake cells write no interceptor-net.csv and no phase network, so every
# check of the succeeded attempts (3 replicas x cases 1, 5.1 and 5.2 x 2
# lanes) is NO-DATA, and the round still exits 0: the check reports.
expect_rate_check() {
  local summary="$1/state/${ROUND_ID}/summary.md" json="$1/state/${ROUND_ID}/rate-check.json"
  grep -q '^## Send-rate check$' "${summary}" || { echo "  no rate-check section" >&2; return 1; }
  [[ "$(grep -c '^| r0[123] | 1 | [0-9.]* | \(moq-ffmpeg\|srt-obs-120\) | .* | NO-DATA | ' "${summary}")" -eq 18 ]] \
    || { echo "  rate-check rows:" >&2; grep 'NO-DATA' "${summary}" | head -n 3 >&2; return 1; }
  jq -e '.counts == {"PASS": 0, "REPEAT": 0, "NO-DATA": 18}' "${json}" >/dev/null \
    || { echo "  rate-check.json counts: $(jq -c .counts "${json}" 2>&1)" >&2; return 1; }
}

write_round_file() {
  local root="$1" scenario="$2"
  local max_parallel=2 max_round_hours=4 tests='["1", "5"]' identity="" lanes="${LANES}" waiver="" pinning=""
  local machine_type="t2d-standard-8" layout="" extra="" media_build_line="media_build_id  = \"${MEDIA_BUILD_ID}\""
  [[ "${scenario}" == "quota-clamps" || "${scenario}" == "destroy-race-twice" ]] && max_parallel=3
  [[ "${scenario}" == "too-long" ]] && max_round_hours=0.4
  [[ "${scenario}" == "rejects-suite-4" ]] && tests='["1", "4"]'
  [[ "${scenario}" == "suite-missing-at-commit" ]] && tests='["1", "7"]'
  [[ "${scenario}" == "obs-debs-not-needed" ]] && lanes="${FFMPEG_ONLY_LANES}"
  [[ "${scenario}" == "lanes-new-in-harness" ]] && lanes='["moq-ffmpeg", "moq-obs-sdt125-desc", "moq-ffmpeg-sdt125-desc"]'
  [[ "${scenario}" == "lane-not-in-harness" ]] && lanes='["moq-ffmpeg", "moq-ffmpeg-sdt125-desc"]'
  [[ "${scenario}" == "lane-profile-mismatch" ]] && lanes='["moq-ffmpeg", "moq-obs-asc"]'
  [[ "${scenario}" == seeds-* || "${scenario}" == "summary-cc-mixed" ]] && extra='seed_base = 20261102'
  [[ "${scenario}" == "summary-cc-undeclared" ]] && extra='kernel_congestion_control = "bbr"'
  [[ "${scenario}" == "kernel-cc-check" ]] && lanes='["moq-ffmpeg", "rtmp-obs"]' && extra='kernel_congestion_control = "bbr"'
  [[ "${scenario}" == "buildinfo-missing-with-waiver" || "${scenario}" == "libmoq-pin-branch-waived" || "${scenario}" == "libmoq-buildinfo-not-sha-waived" ]] \
    && waiver=$'allow_missing_buildinfo = true\nbuildinfo_waiver        = '"\"${BUILDINFO_WAIVER}\""
  [[ "${scenario}" == "impersonation" ]] \
    && identity=$'credentials_file            = null\nimpersonate_service_account = "deployer@test-project.iam.gserviceaccount.com"'
  case "${scenario}" in
    cpus-pinned) pinning="$(pinning_block 1-5 6 7 5)" ;;
    cpus-beyond-machine) pinning="$(pinning_block 1-8 6 7 5)" ;;
    cpus-beyond-smt-off)
      machine_type="c2d-standard-16"
      pinning="$(pinning_block 1-5 6 8 5)"$'\nthreads_per_core    = 1' ;;
    cpus-partial) pinning='publisher_cpuset = "1-5"' ;;
  esac
  local commit="${HARNESS_COMMIT}"
  if is_r1_scenario "${scenario}" || [[ "${scenario}" == "upload-source-r1-without-submodules" ]]; then
    local profiles="${R1_LANE_PROFILES}"
    [[ "${scenario}" == "r1-profile-mismatch" ]] && profiles="${profiles/webrtc = \"webrtc-gstreamer\"/webrtc = \"webrtc\"}"
    layout=$'harness_layout = "r1-v1.2.0"\nlane_profiles  = '"${profiles}"$'\nmeasure_interface_rate = true\ncapture_pcap   = true'
    media_build_line=""
    lanes="${R1_LANES}"
    tests='["1"]'
    is_r1_scenario "${scenario}" && commit="${R1_HARNESS_COMMIT}"
  fi
  [[ "${scenario}" == "suite-missing-at-commit" ]] && commit="$(git -C "${root}/harness" rev-parse HEAD 2>/dev/null || echo "${HARNESS_COMMIT}")"
  [[ "${scenario}" == "upload-source-unknown-commit" ]] && commit="${UNKNOWN_COMMIT}"
  cat > "${root}/rounds/${ROUND_ID}.tfvars" <<EOF
round_id        = "${ROUND_ID}"
harness_commit  = "${commit}"
${media_build_line}
tests           = ${tests}
lanes           = ${lanes}
machine_type    = "${machine_type}"
replicas        = 3
region          = "us-west1"
zones           = ["us-west1-a", "us-west1-b"]
max_parallel    = ${max_parallel}
max_round_hours = ${max_round_hours}
${identity}
${waiver}
${pinning}
${layout}
${extra}
EOF
}

# pinning_block PUBLISHER SUBSCRIBER HOUSEKEEPING X264_THREADS -- the four
# pinning variables of a round file.
pinning_block() {
  printf 'publisher_cpuset    = "%s"\nsubscriber_cpuset   = "%s"\nhousekeeping_cpuset = "%s"\nvideo_x264_threads  = %s' "$@"
}

# What a round needs in the bucket, minus what the scenario takes away: the
# source tarball of the round's harness_commit and a media build with one
# ffmpeg tarball, the two OBS packages and a BUILDINFO.md whose libmoq row is
# the receiver's default when it is a sha (zeros otherwise), another sha in
# libmoq-buildinfo-differs and a branch in libmoq-buildinfo-not-sha*.
seed_bucket() {
  local root="$1" scenario="$2" harness_repo="$3"
  local commit sources="${root}/bucket/sources" media="${root}/bucket/media-builds/${MEDIA_BUILD_ID}"
  commit="$(sed -n 's/^harness_commit *= "\(.*\)"$/\1/p' "${root}/rounds/${ROUND_ID}.tfvars")"
  mkdir -p "${sources}" "${media}"
  local source_name="moq-benchmark-${commit}.tar.gz"
  grep -q '^harness_layout = "r1-v1.2.0"' "${root}/rounds/${ROUND_ID}.tfvars" && source_name="moq-benchmark-${commit}-with-submodules.tar.gz"
  case "${scenario}" in
    source-missing | upload-source | upload-source-unknown-commit | upload-source-r1*) ;;
    r1-*) ln "${WORK_DIR}/source.tar.gz" "${sources}/${source_name}" ;;
    upload-source-exists-mismatch) cp "${WORK_DIR}/parent-source.tar.gz" "${sources}/moq-benchmark-${commit}.tar.gz" ;;
    *) ln "${WORK_DIR}/source.tar.gz" "${sources}/moq-benchmark-${commit}.tar.gz" ;;
  esac
  echo "fake tarball" > "${media}/ffmpeg-00000000-x264-00000000-linux-x86_64.tar.gz"
  echo "fake package" > "${media}/obs-studio-32.2.1-fake_amd64.deb"
  echo "fake package" > "${media}/obs-moq-1.0.0-fake_amd64.deb"
  local libmoq
  libmoq="$(git -C "${harness_repo}" show "${commit}:subscribers/moq/Dockerfile" 2>/dev/null | sed -n 's/^ARG LIBMOQ_COMMIT=//p')" || true
  [[ "${libmoq}" =~ ^[0-9a-f]{40}$ ]] || libmoq="0000000000000000000000000000000000000000"
  [[ "${scenario}" == "libmoq-buildinfo-differs" ]] && libmoq="1111111111111111111111111111111111111111"
  [[ "${scenario}" == libmoq-buildinfo-not-sha* ]] && libmoq="benchmark-system"
  echo "| libmoq | qualabs/moq5 | benchmark-system | ${libmoq} |" > "${media}/BUILDINFO.md"
  case "${scenario}" in
    happy-path) echo '{"outcome":"succeeded","stage":"done"}' > "${media}/status.json" ;;
    # An arm64 tarball is not the one the cells take.
    ffmpeg-missing) mv "${media}"/ffmpeg-*-linux-x86_64.tar.gz "${media}/ffmpeg-00000000-x264-00000000-linux-arm64.tar.gz" ;;
    ffmpeg-two) echo "fake tarball" > "${media}/ffmpeg-11111111-x264-11111111-linux-x86_64.tar.gz" ;;
    obs-debs-missing) rm "${media}"/obs-moq-*.deb ;;
    obs-debs-not-needed) rm "${media}"/obs-*.deb ;;
    buildinfo-missing-*) rm "${media}/BUILDINFO.md" ;;
    media-build-status-failed) echo '{"outcome":"failed","stage":"build"}' > "${media}/status.json" ;;
  esac
}

# make_r1_harness -- a stand-in for v1.2.0: its benchmark/protocols.py and
# benchmark/tests/, verbatim from the tag in HARNESS_REPO, and a moq submodule
# at a commit of a fixture repository reachable by a file:// URL, which lets
# upload-source fetch that commit by its SHA, as GitHub does. The fixture's
# head is a later commit, so only the recorded one gives the expected files.
make_r1_harness() {
  git -C "${HARNESS_REPO}" rev-parse --verify -q 'v1.2.0^{commit}' >/dev/null \
    || { echo "${HARNESS_REPO} has no tag v1.2.0, whose protocols.py the r1 scenarios read" >&2; exit 1; }
  local sub="${WORK_DIR}/r1-moq"
  mkdir -p "${sub}/rs/moq-gst"
  git init -q "${sub}"
  echo '[workspace]' > "${sub}/Cargo.toml"
  echo '# lock' > "${sub}/Cargo.lock"
  echo '[package]' > "${sub}/rs/moq-gst/Cargo.toml"
  git -C "${sub}" add -A
  fixture_commit "${sub}" moq
  git -C "${sub}" config uploadpack.allowAnySHA1InWant true
  R1_SUBMODULE_COMMIT="$(git -C "${sub}" rev-parse HEAD)"
  R1_SUBMODULE_URL="file://${sub}"
  echo '# later' >> "${sub}/Cargo.lock"
  git -C "${sub}" add -A
  fixture_commit "${sub}" later

  R1_HARNESS="${WORK_DIR}/r1-harness"
  mkdir -p "${R1_HARNESS}"
  git -C "${HARNESS_REPO}" archive v1.2.0 benchmark/protocols.py benchmark/tests | tar -x -C "${R1_HARNESS}"
  git init -q "${R1_HARNESS}"
  printf '[submodule "moq"]\n\tpath = moq\n\turl = %s\n' "${R1_SUBMODULE_URL}" > "${R1_HARNESS}/.gitmodules"
  git -C "${R1_HARNESS}" add -A
  git -C "${R1_HARNESS}" update-index --add --cacheinfo "160000,${R1_SUBMODULE_COMMIT},moq"
  fixture_commit "${R1_HARNESS}" r1-fixture
  R1_HARNESS_COMMIT="$(git -C "${R1_HARNESS}" rev-parse HEAD)"
}

fixture_commit() {
  git -C "$1" -c user.name=dry-run -c user.email=dry-run@example.invalid commit -q -m "$2"
}

# A harness repository whose benchmark/tests/ lacks suite 7.
make_harness_without_suite_7() {
  local repo="$1/harness"
  mkdir -p "${repo}/benchmark/tests"
  git -C "${HARNESS_REPO}" archive "${HARNESS_COMMIT}" benchmark/protocols.py benchmark/tests | tar -x -C "${repo}"
  rm "${repo}"/benchmark/tests/07_*.yaml
  git init -q "${repo}"
  git -C "${repo}" add -A
  git -C "${repo}" -c user.name=dry-run -c user.email=dry-run@example.invalid commit -q -m fixture
  sed -i "s/^harness_commit  = .*/harness_commit  = \"$(git -C "${repo}" rev-parse HEAD)\"/" "$1/rounds/${ROUND_ID}.tfvars"
  echo "${repo}"
}

# make_harness_with_lanes ROOT KEY=PROFILE... -- a harness repository with
# the files run-round.sh check reads at the harness commit, and in its
# benchmark/protocols.py one more lane per argument, with that profile, as
# the team would add a SUBGROUP lane. The round file takes its commit.
make_harness_with_lanes() {
  local root="$1" repo="$1/harness" entry key profile entries=""
  shift
  mkdir -p "${repo}"
  git -C "${HARNESS_REPO}" archive "${HARNESS_COMMIT}" benchmark/protocols.py benchmark/runner.py benchmark/tests \
    subscribers/moq/Dockerfile | tar -x -C "${repo}"
  for entry in "$@"; do
    key="${entry%%=*}" profile="${entry#*=}"
    entries+="    \"${key}\": Protocol(name=\"${key}\", profile=\"${profile}\", output_dir=\"${key}\"),"$'\n'
  done
  awk -v entries="${entries}" '!done && /^}$/ { printf "%s", entries; done = 1 } { print }' \
    "${repo}/benchmark/protocols.py" > "${repo}/protocols.py.new"
  mv "${repo}/protocols.py.new" "${repo}/benchmark/protocols.py"
  # With LIBMOQ_PIN, a receiver whose libmoq defaults to that ref; with
  # LIBMOQ_ARG_MISSING, one that declares no ARG LIBMOQ_COMMIT.
  [[ -z "${LIBMOQ_PIN:-}" ]] || sed -i "s/^ARG LIBMOQ_COMMIT=.*/ARG LIBMOQ_COMMIT=${LIBMOQ_PIN}/" "${repo}/subscribers/moq/Dockerfile"
  [[ -z "${LIBMOQ_ARG_MISSING:-}" ]] || sed -i '/^ARG LIBMOQ_COMMIT/d' "${repo}/subscribers/moq/Dockerfile"
  # With SEED_RUNNER, a runner that takes --seed, as main's since #80.
  # With NO_SEED_RUNNER, a runner from before #80, which takes no --seed.
  [[ -z "${NO_SEED_RUNNER:-}" ]] || sed -i 's/"--seed"/"--no-seed-option"/' "${repo}/benchmark/runner.py"
  [[ -z "${SEED_RUNNER:-}" ]] || echo 'parser.add_argument("--seed", type=int, default=None)  # fixture: what #80 adds' >> "${repo}/benchmark/runner.py"
  git init -q "${repo}"
  git -C "${repo}" add -A
  fixture_commit "${repo}" "fixture with lanes $*"
  sed -i "s/^harness_commit  = .*/harness_commit  = \"$(git -C "${repo}" rev-parse HEAD)\"/" "${root}/rounds/${ROUND_ID}.tfvars"
  echo "${repo}"
}

# Free quota: T2D_CPUS 16 of 24 in quota-clamps (two 8-vCPU cells), plenty otherwise.
write_quotas() {
  local root="$1" scenario="$2" family_limit=800
  [[ "${scenario}" == "quota-clamps" ]] && family_limit=24
  jq -n --argjson limit "${family_limit}" '{quotas: [{metric: "T2D_CPUS", limit: $limit, usage: 8},
    {metric: "CPUS", limit: 1000, usage: 8}, {metric: "IN_USE_ADDRESSES", limit: 100, usage: 1}]}' > "${root}/cloud/region-quotas.json"
  local networks_usage=1
  [[ "${scenario}" == "networks-full" ]] && networks_usage=5
  jq -n --argjson networks_usage "${networks_usage}" '{quotas: [{metric: "CPUS_ALL_REGIONS", limit: 1000, usage: 8},
    {metric: "NETWORKS", limit: 5, usage: $networks_usage}]}' > "${root}/cloud/project-quotas.json"
}

install_stubs() {
  local bin="$1/bin"
  write_stub "${bin}/terraform" "$(terraform_stub)"
  write_stub "${bin}/gcloud" "$(gcloud_stub)"
}

write_stub() {
  printf '#!/bin/bash\nset -euo pipefail\nrecord() { echo "$(basename "$0") $*" >> "${STUB_ROOT}/commands.log"; }\n%s\n' "$2" > "$1"
  chmod +x "$1"
}

# plan reads the cells map of the last -var-file, refreshes the state in
# memory and saves, in its -out file, the resource changes that create what is
# missing and drop the cells that left the map or changed attempt or zone, as
# Terraform would; show -json of that file prints them. apply takes only a
# saved plan, refuses it when the state changed since the plan (as Terraform's
# "Saved plan is stale"), and makes the changes it planned without refreshing
# again in ${STUB_ROOT}/cloud. A zone the scenario has no capacity in gets the
# error Compute Engine gives, as a diagnostic of that instance. The state
# (cloud/state.json) holds each cell's instance and IAM member, which show -json
# and state rm read and edit.
terraform_stub() {
  cat <<'STUB'
case "$1" in
  console | init | validate | fmt | version) exec "${REAL_TERRAFORM}" "$@" ;;
esac
record "$@"
cloud="${STUB_ROOT}/cloud"
state="${cloud}/state.json"
[[ -f "${state}" ]] || echo '{"instances": {}, "iam_members": {}}' > "${state}"
case "$1" in
  workspace)
    case "$2" in
      list) echo "* default"; ls "${cloud}/workspaces" | sed 's/^/  /' ;;
      new) touch "${cloud}/workspaces/$3" ;;
      delete)
        [[ "$(jq '.instances + .iam_members | length' "${state}")" -eq 0 ]] \
          || { echo "Error: Workspace is not empty" >&2; exit 1; }
        rm "${cloud}/workspaces/$3" ;;
    esac
    exit 0 ;;
esac
[[ "${TF_WORKSPACE:-}" == "${ROUND_ID}" ]] || { echo "TF_WORKSPACE is '${TF_WORKSPACE:-}', not ${ROUND_ID}" >&2; exit 3; }
[[ -e "${cloud}/workspaces/${ROUND_ID}" ]] || { echo "no workspace ${ROUND_ID}" >&2; exit 3; }
cells_file="" out="" max_run_seconds="" saved_plan=""
for arg in "$@"; do
  case "${arg}" in
    -var-file=*cells.tfvars.json) cells_file="${arg#-var-file=}" ;;
    -out=*) out="${arg#-out=}" ;;
    max_run_seconds=*) max_run_seconds="${arg}" ;;
    -*) ;;
    *.tfplan) saved_plan="${arg}" ;;
  esac
done
state_update() {
  jq "$@" "${state}" > "${state}.new" && mv "${state}.new" "${state}"
}
# The state as a refresh leaves it. The google provider drops from the state a
# resource whose read answers 404, so the instance and the IAM member of a VM
# that is gone leave it without an error. A VM in cloud/lost-from-state is read
# as gone while it still runs (recreate-vm-alive). Plan keeps the refreshed
# state in its saved plan, for the apply; destroy refreshes the state itself.
refreshed_state() {
  local gone="[]" key name
  while IFS=$'\t' read -r key name; do
    [[ -e "${cloud}/instances/${name}" && ! -e "${cloud}/lost-from-state/${name}" ]] \
      || gone="$(jq -c --arg key "${key}" '. + [$key]' <<< "${gone}")"
  done < <(jq -r '.instances | to_entries[] | [.key, .value.name] | @tsv' "${state}")
  jq --argjson gone "${gone}" 'reduce $gone[] as $key (.; del(.instances[$key], .iam_members[$key]))' "${state}"
}
refresh() {
  refreshed_state > "${state}.new" && mv "${state}.new" "${state}"
}
# diagnostic ADDRESS SUMMARY -- an error diagnostic; without an address when
# ADDRESS is empty, as Terraform 1.17 sends the 404 of a delete (rounds
# two earlier rounds).
diagnostic() {
  jq -nc --arg address "$1" --arg summary "$2" '{"@level": "error", "@message": "Error: \($summary)", "@module": "terraform.ui",
    type: "diagnostic", diagnostic: ({severity: "error", summary: $summary, detail: ""} + if $address == "" then {} else {address: $address} end)}'
}
# The scenarios whose deletes fail as in two earlier rounds: the
# diagnostic has no address, and the apply deleted the cell's IAM member first.
bare_diagnostics() {
  case "${SCENARIO}" in *-bare | *-bare-*) return 0 ;; esac
  return 1
}
# delete_vm COMMAND KEY -- terraform deletes the VM of a cell in the state;
# false when the delete fails, with its diagnostic on stdout. A cell still
# deleting itself (cloud/self-deleting/<name>) was there at the refresh and is
# gone by the delete, which fails with the 404 of a pilot round (2026-10-23).
# In destroy-404-vm-alive the 404 comes while the VM stays; in
# apply-error-finished-replica the delete of r01 fails with a 503. A VM deleted
# while it runs (a cell kept by keep_vm_on_failure) is logged.
delete_vm() {
  local command="$1" key="$2" name zone address
  name="$(jq -r --arg key "${key}" '.instances[$key].name' "${state}")"
  zone="$(jq -r --arg key "${key}" '.instances[$key].zone' "${state}")"
  address="google_compute_instance.cell[\"${key}\"]"
  local not_found="Error deleting instance: googleapi: Error 404: The resource 'projects/test-project/zones/${zone}/instances/${name}' was not found, notFound"
  bare_diagnostics && address=""
  case "${SCENARIO}:${key}" in
    destroy-404-vm-alive:r03) diagnostic "${address}" "${not_found}"; return 1 ;;
    apply-error-finished-replica:r01 | apply-503-bare:r01)
      diagnostic "${address}" "Error deleting instance: googleapi: Error 503: The service is currently unavailable., backendError"; return 1 ;;
    # The diagnostic of an earlier round as it was (apply-20261027T161948-24714.jsonl):
    # a VM of another round and project.
    apply-404-foreign:r01)
      cat <<'LINE'
{"@level":"error","@message":"Error: Error deleting instance: googleapi: Error 404: The resource 'projects/my-gcp-project/zones/us-west1-a/instances/mhv27-bridge-r1-r03-a1' was not found, notFound","@module":"terraform.ui","@timestamp":"2026-10-27T13:20:07.630090-03:00","diagnostic":{"severity":"error","summary":"Error deleting instance: googleapi: Error 404: The resource 'projects/my-gcp-project/zones/us-west1-a/instances/mhv27-bridge-r1-r03-a1' was not found, notFound","detail":""},"type":"diagnostic"}
LINE
      return 1 ;;
  esac
  if [[ -e "${cloud}/self-deleting/${name}" ]]; then
    rm -f "${cloud}/self-deleting/${name}" "${cloud}/instances/${name}" "${cloud}/disks/${name}"
    diagnostic "${address}" "${not_found}"
    return 1
  fi
  [[ -e "${cloud}/instances/${name}" ]] && echo "${command} ${name}" >> "${cloud}/destroyed-alive.log"
  rm -f "${cloud}/instances/${name}" "${cloud}/instances/${name}.seen" "${cloud}/disks/${name}"
}
shared() {
  touch "${cloud}/networks/mhv27-bench-${ROUND_ID}" "${cloud}/subnets/mhv27-cells-${ROUND_ID}" \
    "${cloud}/firewalls/mhv27-allow-iap-ssh-${ROUND_ID}" "${cloud}/service-accounts/mhv27-${ROUND_ID}-$(printf '%s' "${ROUND_ID}" | sha1sum | cut -c1-7)"
}
case "$1" in
  show)
    [[ -z "${saved_plan}" ]] || { jq '{format_version: "1.2", resource_changes}' "${saved_plan}"; exit 0; }
    jq '{format_version: "1.0"} + (if (.instances | length) == 0 then {} else {values: {root_module: {resources:
      [(.instances | to_entries[] | {address: "google_compute_instance.cell[\"\(.key)\"]", mode: "managed",
         type: "google_compute_instance", name: "cell", index: .key, values: {name: .value.name, zone: .value.zone}}),
       (.iam_members | to_entries[] | {address: "google_compute_instance_iam_member.cell_self_delete[\"\(.key)\"]",
         mode: "managed", type: "google_compute_instance_iam_member", name: "cell_self_delete", index: .key,
         values: {instance_name: .value.name, zone: .value.zone}})]}}} end)' "${state}"
    ;;
  state)
    [[ "$2" == "rm" ]] || { echo "unexpected terraform state $2" >&2; exit 2; }
    for address in "${@:3}"; do
      if [[ "${address}" =~ ^google_compute_instance\.cell\[\"(r[0-9]{2})\"\]$ ]]; then map=instances
      elif [[ "${address}" =~ ^google_compute_instance_iam_member\.cell_self_delete\[\"(r[0-9]{2})\"\]$ ]]; then map=iam_members
      else echo "Error: Invalid target address ${address}" >&2; exit 1; fi
      jq -e --arg map "${map}" --arg key "${BASH_REMATCH[1]}" '.[$map] | has($key)' "${state}" >/dev/null \
        || { echo "Error: Invalid target address: no matching objects for ${address}" >&2; exit 1; }
      state_update --arg map "${map}" --arg key "${BASH_REMATCH[1]}" 'del(.[$map][$key])'
      echo "Removed ${address}"
    done
    ;;
  plan)
    jq -n --slurpfile prior "${state}" --argjson refreshed "$(refreshed_state)" --slurpfile cells "${cells_file}" \
      --arg max_run_seconds "${max_run_seconds}" --arg round "${ROUND_ID}" '
      $cells[0].cells as $wanted
      | {prior_state: $prior[0], refreshed_state: $refreshed, cells: $wanted, max_run_seconds: $max_run_seconds,
         resource_changes: [($refreshed.instances | keys) + ($wanted | keys) | unique[] as $key
           | ($refreshed.instances[$key] // null | if . == null then null else "\(.name) \(.zone)" end) as $have
           | ($wanted[$key] // null | if . == null then null else "mhv27-\($round)-\($key)-a\(.attempt) \(.zone)" end) as $want
           | (if $have == $want then [] elif $have == null then ["create"] elif $want == null then ["delete"]
              else ["delete", "create"] end) as $actions
           | select($actions != [])
           | {address: "google_compute_instance.cell[\"\($key)\"]", type: "google_compute_instance", name: "cell"},
             {address: "google_compute_instance_iam_member.cell_self_delete[\"\($key)\"]",
              type: "google_compute_instance_iam_member", name: "cell_self_delete"}
           | . + {mode: "managed", index: $key, change: {actions: $actions}}]}' > "${out}"
    jq -r '.resource_changes[] | "  # \(.address) \(.change.actions
      | if . == ["create"] then "will be created" elif . == ["delete"] then "will be destroyed" else "must be replaced" end)"' "${out}"
    jq -r '[.resource_changes[].change.actions] | "Plan: \(map(select(index("create"))) | length) to add, 0 to change, \(map(select(index("delete"))) | length) to destroy."' "${out}"
    ;;
  apply)
    [[ -n "${saved_plan}" ]] || { echo "Error: the dry run applies saved plans only: apply $*" >&2; exit 2; }
    if ! jq -e --slurpfile current "${state}" '.prior_state == $current[0]' "${saved_plan}" > /dev/null; then
      diagnostic "" "Saved plan is stale: the given plan file can no longer be applied because the state was changed by another operation after the plan was created."
      exit 1
    fi
    echo "$(jq -r '[.cells | to_entries[] | "\(.key):\(.value.zone):\(.value.attempt)"] | join(",")' "${saved_plan}") $(jq -r .max_run_seconds "${saved_plan}")" >> "${cloud}/applies.log"
    jq .refreshed_state "${saved_plan}" > "${state}"
    shared
    # A failed delete leaves the cell in the state, and its replacement waits for it.
    failed=0
    while read -r key; do
      bare_diagnostics && state_update --arg key "${key}" 'del(.iam_members[$key])'
      delete_vm apply "${key}" || { failed=1; continue; }
      state_update --arg key "${key}" 'del(.instances[$key], .iam_members[$key])'
    done < <(jq -r '.resource_changes[] | select(.type == "google_compute_instance" and (.change.actions | index("delete"))) | .index' "${saved_plan}")
    while IFS=$'\t' read -r key zone attempt; do
      name="mhv27-${ROUND_ID}-${key}-a${attempt}"
      [[ -z "$(jq -r --arg key "${key}" '.instances[$key].name // ""' "${state}")" ]] || continue
      if [[ ( "${SCENARIO}" == "stockout-first-zone" && "${zone}" == "us-west1-a" ) || ( "${SCENARIO}" == "stockout-all-zones" && "${key}" == "r02" ) ]]; then
        jq -nc --arg address "google_compute_instance.cell[\"${key}\"]" --arg zone "${zone}" '{type: "diagnostic",
          diagnostic: {severity: "error", summary: "Error waiting for instance to create", address: $address,
          detail: "The zone '\''projects/test-project/zones/\($zone)'\'' does not have enough resources available to fulfill the request. (ZONE_RESOURCE_POOL_EXHAUSTED)"}}'
        failed=1
        continue
      fi
      printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "${key}" "${attempt}" "${zone}" > "${cloud}/instances/${name}"
      touch "${cloud}/disks/${name}"
      echo "${name}" >> "${cloud}/created.log"
      state_update --arg key "${key}" --arg name "${name}" --arg zone "${zone}" \
        '.instances[$key] = {name: $name, zone: $zone} | .iam_members[$key] = {name: $name, zone: $zone}'
    done < <(jq -r '.cells as $cells | .resource_changes[] | select(.type == "google_compute_instance" and (.change.actions | index("create")))
      | [.index, $cells[.index].zone, $cells[.index].attempt] | @tsv' "${saved_plan}")
    echo '{"type": "apply_complete"}'
    exit "${failed}"
    ;;
  destroy)
    refresh
    if [[ "${SCENARIO}" == "destroy-fails" ]]; then
      diagnostic google_compute_network.bench "Error waiting for Deleting Network: The network resource 'projects/test-project/global/networks/mhv27-bench-${ROUND_ID}' is already being used by 'projects/test-project/global/firewalls/manual-rule'"
      exit 1
    fi
    # Each cell's IAM member goes before its instance. Terraform goes on with the
    # deletes that do not wait for a failed one; the stub stops at the first
    # failure, which is what leaves destroy-race-twice a second race for the retry.
    while read -r key; do
      state_update --arg key "${key}" 'del(.iam_members[$key])'
      delete_vm destroy "${key}" || exit 1
      state_update --arg key "${key}" 'del(.instances[$key])'
    done < <(jq -r '.instances | keys[]' "${state}")
    echo '{"instances": {}, "iam_members": {}}' > "${state}"
    rm -f "${cloud}"/instances/* "${cloud}/networks/mhv27-bench-${ROUND_ID}" "${cloud}"/subnets/* \
      "${cloud}/firewalls/mhv27-allow-iap-ssh-${ROUND_ID}" "${cloud}"/routers/* "${cloud}"/service-accounts/*
    # In inventory-leftover a boot disk outlived its VM: destroy does not know about it.
    [[ "${SCENARIO}" == "inventory-leftover" ]] || rm -f "${cloud}"/disks/*
    echo '{"type": "apply_complete"}'
    ;;
esac
STUB
}

# Every call must carry --project test-project (and, in the impersonation
# scenario, the deployer to impersonate). instances list is the fake cells'
# clock: a VM seen running once finishes at the next listing, writes what its
# scenario says to the bucket, and deletes itself, unless keep_vm_on_failure
# keeps it (vm-kept-on-failure) or it is still deleting itself when terraform
# next deletes it (deletes_itself_slowly). In self-deletes-before-apply, r02
# outlives r01 by one listing and finishes right after the poll read that it
# had not: its status.json is written and its VM gone before the next apply.
# Once r02 has been seen running, in self-deletes-before-refresh it finishes
# right after the check before the next plan describes it, so the plan's
# refresh finds it gone; in recreate-vm-alive the Terraform state loses its VM,
# which keeps running.
gcloud_stub() {
  cat <<'STUB'
record "$@"
cloud="${STUB_ROOT}/cloud"
bucket="${STUB_ROOT}/bucket"
[[ " $* " == *" --project test-project "* ]] || { echo "gcloud without --project test-project: $*" >&2; exit 2; }
if [[ "${SCENARIO}" == "impersonation" && " $* " != *" --impersonate-service-account deployer@test-project.iam.gserviceaccount.com "* ]]; then
  echo "gcloud without the impersonated deployer: $*" >&2; exit 2
fi
filter=""
for arg in "$@"; do [[ "${arg}" == --filter=* ]] && filter="${arg#--filter=}"; done
# name= lists every resource whose name starts with the value, as gcloud's
# filter does for these names (inventory-other-round relies on it).
named() {
  local want="${filter#name=}" entry
  if [[ -z "${want}" ]]; then [[ -e "${cloud}/$1/" ]] && echo ""; return 0; fi
  for entry in "${cloud}/$1/${want}"*; do [[ -e "${entry}" ]] && basename "${entry}"; done
  return 0
}
no_match() { echo "ERROR: (gcloud.storage.ls) One or more URLs matched no objects." >&2; exit 1; }

# storage ls of an object prints its URI; of a prefix ending in /, the objects
# and folders right under it, as gcloud does.
list_bucket() {
  local uri="$1" path="${1#gs://test-bucket/}" entry
  if [[ "${uri}" != */ ]]; then
    [[ -f "${bucket}/${path}" ]] || no_match
    echo "${uri}"
    return
  fi
  [[ -d "${bucket}/${path}" && -n "$(ls -A "${bucket}/${path}")" ]] || no_match
  for entry in "${bucket}/${path}"*; do
    if [[ -d "${entry}" ]]; then echo "${uri}$(basename "${entry}")/"; else echo "${uri}$(basename "${entry}")"; fi
  done
}

# The cells whose VM is still there, deleting itself, when terraform deletes
# it next: in the final destroy (destroy-race: the last cell; destroy-race-twice:
# every cell, run in one batch) or in the apply of the next batch (apply-race,
# apply-error-finished-replica: r01).
deletes_itself_slowly() {
  case "${SCENARIO}:$1" in
    destroy-race:r03 | destroy-race-twice:* | destroy-404-vm-alive:r03 | apply-race:r01 | apply-error-finished-replica:r01) return 0 ;;
    apply-404-bare:r01 | apply-404-bare-many:r0[12] | apply-404-foreign:r01 | apply-503-bare:r01 | destroy-404-bare:r03) return 0 ;;
  esac
  return 1
}

# storage rsync -r --exclude=REGEX gs://SOURCE DESTINATION: copies the objects
# under SOURCE whose path relative to it the regex does not match, as gcloud
# does (Python's re.match on that relative path).
rsync_from_bucket() {
  [[ "$1" == --exclude=* && "$2" == gs://test-bucket/* ]] || { echo "unexpected gcloud storage rsync: $*" >&2; exit 2; }
  python3 -I -c '
import re, shutil, sys
from pathlib import Path
exclude, source, destination = re.compile(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
for path in sorted(source.rglob("*")):
    relative = path.relative_to(source).as_posix()
    if path.is_file() and not exclude.match(relative):
        (destination / relative).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, destination / relative)
' "${1#--exclude=}" "${bucket}/${2#gs://test-bucket/}" "$3"
}

finish_cell() {
  local name="$1" created key attempt zone
  IFS=$'\t' read -r created key attempt zone < "${cloud}/instances/${name}"
  local prefix="${bucket}/runs/${ROUND_ID}/${key}/a${attempt}"
  local at
  at="$(date -u -d "@$((created + 1800))" +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "${prefix}"
  if [[ "${SCENARIO}" == "vm-kept-on-failure" && "${key}" != "r02" ]]; then
    mkdir -p "${cloud}/kept"
    touch "${cloud}/kept/${name}"
    echo "{\"outcome\":\"failed\",\"stage\":\"benchmark\",\"test\":\"1\",\"at\":\"${at}\"}" > "${prefix}/status.json"
    return
  fi
  if deletes_itself_slowly "${key}"; then
    mkdir -p "${cloud}/self-deleting"
    touch "${cloud}/self-deleting/${name}"
  else
    rm -f "${cloud}/instances/${name}"
    [[ "${SCENARIO}:${name}" == "inventory-leftover:mhv27-${ROUND_ID}-r01-a1" ]] || rm -f "${cloud}/disks/${name}"
  fi
  case "${SCENARIO}:${key}:${attempt}" in
    install-fails-once:r01:1) echo "{\"outcome\":\"failed\",\"stage\":\"install\",\"at\":\"${at}\"}" > "${prefix}/status.json"; return ;;
    benchmark-fails:r01:1) echo "{\"outcome\":\"failed\",\"stage\":\"benchmark\",\"test\":\"5\",\"at\":\"${at}\"}" > "${prefix}/status.json"; return ;;
    vm-gone:r01:1) rmdir "${prefix}"; return ;;
  esac
  local number="${key#r}" case_dir test_id phases
  for case_dir in test1_Oct22_0800:1:Baseline test5-1_Oct22_0800:5.1:Baseline,Disconnect,Recovery test5-2_Oct22_0800:5.2:Baseline,Disconnect,Recovery; do
    IFS=: read -r case_dir test_id phases <<< "${case_dir}"
    mkdir -p "${prefix}/results/${case_dir}"
    jq -n --arg test "${test_id}" --arg phases "${phases}" --argjson n "$((10#${number}))" --argjson attempt "${attempt}" '
      ["moq-ffmpeg", "srt-obs-120"] as $lanes
      | {test_id: $test, csv_dirs: ($lanes | map({key: "Lane \(.)", value: .}) | from_entries),
         phases: [$phases | split(",")[] | {label: ., results: ($lanes | map({key: "Lane \(.)",
           value: {p50_latency_ms: (100 + $n), p95_latency_ms: (200 + $n), frames_lost: $attempt}}) | from_entries)}]}' \
      > "${prefix}/results/${case_dir}/report.json"
    # What the summary keeps (the case's run.log and report.md, each lane's
    # metrics.csv) next to what it leaves in the bucket (each lane's video and
    # audio).
    echo "fake run of ${case_dir}" > "${prefix}/results/${case_dir}/run.log"
    mkdir -p "${prefix}/results/${case_dir}/summary"
    echo "# ${case_dir}" > "${prefix}/results/${case_dir}/summary/report.md"
    local lane
    for lane in moq-ffmpeg srt-obs-120; do
      mkdir -p "${prefix}/results/${case_dir}/${lane}"
      echo "frame,latency_ms" > "${prefix}/results/${case_dir}/${lane}/metrics.csv"
      echo "fake video" > "${prefix}/results/${case_dir}/${lane}/video.h264"
      echo "fake audio" > "${prefix}/results/${case_dir}/${lane}/audio.ogg"
    done
  done
  # The provenance's libmoq congestion control: cubic, as the build of round
  # A declares, but bbr for r02 in summary-cc-mixed and absent, as before
  # builds declared one, in summary-cc-undeclared. What the MoQ publisher of
  # each case logged follows it, but case 5.2 of r03 logged nothing in
  # summary-cc-mixed; summary-cc-undeclared, as cells before it, records none.
  local libmoq_cc='"cubic"' silent_case=""
  [[ "${SCENARIO}:${key}" == "summary-cc-mixed:r02" ]] && libmoq_cc='"bbr"'
  [[ "${SCENARIO}:${key}" == "summary-cc-mixed:r03" ]] && silent_case="test5-2_Oct22_0800"
  [[ "${SCENARIO}" == "summary-cc-undeclared" ]] && libmoq_cc=null
  jq -n --argjson cc "${libmoq_cc}" --arg silent "${silent_case}" '
    {builds: ({buildinfo: "present"} + if $cc == null then {} else {libmoq_congestion_control: $cc} end)}
    + if $cc == null then {} else
        {run: {congestion_control_observed: {lanes: [["test1_Oct22_0800", "test5-1_Oct22_0800", "test5-2_Oct22_0800"][]
           | {case: ., lane: "moq-ffmpeg", publisher_values: (if . == $silent then [] else [$cc] end)}]}}} end' \
    > "${prefix}/provenance.json"
  echo "{\"outcome\":\"succeeded\",\"stage\":\"done\",\"at\":\"${at}\"}" > "${prefix}/status.json"
}

case "$1 $2 $3" in
  "compute regions describe") cat "${cloud}/region-quotas.json" ;;
  "compute project-info describe") cat "${cloud}/project-quotas.json" ;;
  "compute instances list")
    for instance in "${cloud}"/instances/*; do
      [[ -e "${instance}" && "${instance}" != *.seen && ! -e "${cloud}/kept/$(basename "${instance}")" \
        && ! -e "${cloud}/self-deleting/$(basename "${instance}")" ]] || continue
      if [[ "${SCENARIO}:$(basename "${instance}")" == "self-deletes-before-apply:mhv27-${ROUND_ID}-r02-a1" \
        && -e "${instance}.seen" && ! -e "${cloud}/late" ]]; then
        touch "${cloud}/late"
        continue
      fi
      case "${SCENARIO}:$(basename "${instance}")" in
        "self-deletes-before-refresh:mhv27-${ROUND_ID}-r02-a1" | "recreate-vm-alive:mhv27-${ROUND_ID}-r02-a1")
          if [[ -e "${instance}.seen" ]]; then
            held="${cloud}/finishes-after-describe"
            [[ "${SCENARIO}" == "recreate-vm-alive" ]] && held="${cloud}/lost-from-state"
            mkdir -p "${held}"
            touch "${held}/$(basename "${instance}")"
            continue
          fi ;;
      esac
      if [[ -e "${instance}.seen" ]]; then rm "${instance}.seen"; finish_cell "$(basename "${instance}")"; else touch "${instance}.seen"; fi
    done
    ls "${cloud}/instances" | grep -v '\.seen$' || true ;;
  "compute instances describe")
    name="$4" zone=""
    for ((i = 5; i <= $#; i++)); do [[ "${!i}" == "--zone" ]] && { j=$((i + 1)); zone="${!j}"; }; done
    if [[ "${SCENARIO}" == "describe-denied" ]]; then
      printf "ERROR: (gcloud.compute.instances.describe) Could not fetch resource:\n - Required 'compute.instances.get' permission for 'projects/test-project/zones/%s/instances/%s'\n" "${zone}" "${name}" >&2
      exit 1
    fi
    if [[ -e "${cloud}/instances/${name}" && "$(cut -f4 "${cloud}/instances/${name}")" == "${zone}" ]]; then
      echo "${name}"
      if [[ -e "${cloud}/finishes-after-describe/${name}" ]]; then
        rm -f "${cloud}/finishes-after-describe/${name}" "${cloud}/instances/${name}.seen"
        finish_cell "${name}"
      fi
    else
      printf "ERROR: (gcloud.compute.instances.describe) Could not fetch resource:\n - The resource 'projects/test-project/zones/%s/instances/%s' was not found\n" "${zone}" "${name}" >&2
      exit 1
    fi ;;
  "compute disks list") ls "${cloud}/disks" ;;
  "compute networks list") named networks ;;
  "compute networks subnets") named subnets ;;
  "compute firewall-rules list") named firewalls ;;
  "compute routers list") named routers ;;
  "iam service-accounts list")
    account="${filter#email:}"
    [[ -e "${cloud}/service-accounts/${account%@}" ]] && echo "${account}test-project.iam.gserviceaccount.com"; true ;;
  "storage ls "*)
    if [[ "${SCENARIO}" == "bucket-unreadable" ]]; then
      echo "ERROR: (gcloud.storage.ls) HTTPError 403: the caller does not have storage.objects.list access" >&2
      exit 1
    fi
    list_bucket "$3" ;;
  "storage cat "*)
    late_cell="mhv27-${ROUND_ID}-r02-a1"
    if [[ "${SCENARIO}" == "self-deletes-before-apply" && "$3" == */r02/a1/status.json \
      && -e "${cloud}/late" && -e "${cloud}/instances/${late_cell}" ]]; then
      echo "ERROR: (gcloud.storage.cat) The following URLs matched no objects or files: $3" >&2
      rm -f "${cloud}/instances/${late_cell}.seen"
      finish_cell "${late_cell}"
      exit 1
    fi
    cat "${bucket}/${3#gs://test-bucket/}" ;;
  "storage cp --no-clobber")
    destination="${bucket}/${5#gs://test-bucket/}"
    [[ -e "${destination}" ]] || { mkdir -p "$(dirname "${destination}")"; cp "$4" "${destination}"; } ;;
  "storage cp gs://"*) cp "${bucket}/${3#gs://test-bucket/}" "$4" ;;
  # cp -r copies everything; no call of run-round.sh makes it, but a summary
  # that went back to it would download the media again (expect_results_without_media).
  "storage cp -r") mkdir -p "$5"; cp -r "${bucket}/${4#gs://test-bucket/}" "$5" ;;
  "storage rsync -r") rsync_from_bucket "$4" "$5" "$6" ;;
  *) echo "unexpected gcloud call: $*" >&2; exit 2 ;;
esac
STUB
}

main "$@"
