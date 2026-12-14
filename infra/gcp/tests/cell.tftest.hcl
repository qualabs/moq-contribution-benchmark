# Offline checks of the cell module: the provider is mocked, so these run
# without credentials and never call GCP. Run with `terraform test`.

mock_provider "google" {}

# terraform test also reads the module's terraform.tfvars, so an operator's
# values (a waiver, another zone or machine type) would leak into these runs.
# Every variable is set here, defaults included, so the runs below only see
# what they override themselves.
variables {
  project_id                  = "test-project"
  expected_project_id         = "test-project"
  credentials_file            = "tests/fake-credentials.json"
  impersonate_service_account = null
  bucket                      = "test-bucket"
  round_id                    = "first-moq-ffmpeg-s1"
  harness_commit              = "ef64d267b29075b8e553dedc63589a2f348257de"
  media_build_id              = "20261020-000000"

  region                  = "us-central1"
  zones                   = ["us-central1-b", "us-central1-c"]
  tests                   = ["1"]
  lanes                   = ["moq-ffmpeg"]
  replicas                = 1
  max_parallel            = 2
  max_attempts            = 2
  max_round_hours         = 4
  cells                   = { r01 = { zone = "us-central1-b", attempt = 1 } }
  machine_type            = "t2d-standard-8"
  threads_per_core        = null
  boot_image              = "ubuntu-os-cloud/ubuntu-2604-lts-amd64"
  boot_disk_gb            = 50
  max_run_seconds         = 7200
  assign_external_ip      = true
  allow_iap_ssh           = true
  allow_missing_buildinfo = false
  buildinfo_waiver        = ""
  keep_vm_on_failure      = false
  docker_version          = "5:29.9.2-1~ubuntu.26.04~resolute"
  compose_version         = "5.6.1-1~ubuntu.26.04~resolute"
  cpu_sample_seconds      = 1
  cell_mode               = "benchmark"
  media_build_commits     = null
  media_build_components  = ["ffmpeg"]
  publisher_cpuset        = ""
  subscriber_cpuset       = ""
  housekeeping_cpuset     = ""
  video_x264_threads      = null
  harness_layout          = "current"
  lane_profiles           = {}
  measure_interface_rate  = false
  capture_pcap            = false
  pcap_snaplen            = 128

  kernel_congestion_control = null
  seed_base                 = null
  network_offloads          = null
}

run "cell_is_on_demand_with_hard_cap" {
  command = plan

  assert {
    condition     = google_compute_instance.cell["r01"].scheduling[0].provisioning_model == "STANDARD"
    error_message = "The cell must be on-demand."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].scheduling[0].on_host_maintenance == "TERMINATE"
    error_message = "Host maintenance must restart the cell, not live-migrate it."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].scheduling[0].max_run_duration[0].seconds == 7200
    error_message = "max_run_duration must carry max_run_seconds."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].scheduling[0].instance_termination_action == "DELETE"
    error_message = "When the cap expires the VM must be deleted, not stopped."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].machine_type == "t2d-standard-8"
    error_message = "The pilot machine type is t2d-standard-8."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].labels["project"] == "mhv27-bench" && google_compute_instance.cell["r01"].labels["round"] == "first-moq-ffmpeg-s1"
    error_message = "The inventory check filters on labels.project=mhv27-bench."
  }
}

run "cell_metadata_points_at_the_run" {
  command = plan

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-run-prefix"] == "gs://test-bucket/runs/first-moq-ffmpeg-s1/r01/a1"
    error_message = "Results must land under runs/<round_id>/<replica>/a<attempt>/."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-source-uri"] == "gs://test-bucket/sources/moq-benchmark-ef64d267b29075b8e553dedc63589a2f348257de.tar.gz"
    error_message = "The source tarball is named after the harness commit."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-lanes"] == "moq-ffmpeg" && google_compute_instance.cell["r01"].metadata["mhv27-tests"] == "1"
    error_message = "The default use case is suite 1 with the moq-ffmpeg lane."
  }
}

run "external_ip_by_default_without_nat" {
  command = plan

  assert {
    condition     = length(google_compute_instance.cell["r01"].network_interface[0].access_config) == 1
    error_message = "With assign_external_ip = true the cell gets an ephemeral external IP."
  }

  assert {
    condition     = length(google_compute_router_nat.nat) == 0
    error_message = "No Cloud NAT when the cell has its own external IP."
  }
}

run "nat_instead_of_external_ip" {
  command = plan

  variables {
    assign_external_ip = false
  }

  assert {
    condition     = length(google_compute_instance.cell["r01"].network_interface[0].access_config) == 0
    error_message = "With assign_external_ip = false the cell has no external IP."
  }

  assert {
    condition     = length(google_compute_router_nat.nat) == 1
    error_message = "Without an external IP the cell needs Cloud NAT for GitHub, Docker Hub and apt."
  }
}

run "t2d_keeps_its_own_smt_setting" {
  command = plan

  assert {
    condition     = length(google_compute_instance.cell["r01"].advanced_machine_features) == 0
    error_message = "With threads_per_core = null the cell must not carry advanced_machine_features: T2D rejects it."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-threads-per-core"] == "default"
    error_message = "The provenance must say that threads per core was left at the machine type's default."
  }
}

run "c2d_with_smt_off" {
  command = plan

  variables {
    machine_type     = "c2d-standard-16"
    threads_per_core = 1
  }

  assert {
    condition     = google_compute_instance.cell["r01"].machine_type == "c2d-standard-16"
    error_message = "machine_type must reach the instance."
  }

  assert {
    condition     = length(google_compute_instance.cell["r01"].advanced_machine_features) == 1 && google_compute_instance.cell["r01"].advanced_machine_features[0].threads_per_core == 1
    error_message = "threads_per_core = 1 must set advanced_machine_features.threads_per_core = 1 (8 physical cores, SMT off)."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-threads-per-core"] == "1"
    error_message = "The requested threads per core must reach the provenance through the metadata."
  }
}

run "rejects_threads_per_core_on_t2d" {
  command = plan

  variables {
    threads_per_core = 1
  }

  expect_failures = [var.threads_per_core]
}

run "rejects_threads_per_core_other_than_1_or_2" {
  command = plan

  variables {
    machine_type     = "c2d-standard-16"
    threads_per_core = 4
  }

  expect_failures = [var.threads_per_core]
}

run "rejects_a_malformed_machine_type" {
  command = plan

  variables {
    machine_type = "c2d standard 16"
  }

  expect_failures = [var.machine_type]
}

run "rejects_a_short_commit" {
  command = plan

  variables {
    harness_commit = "ef64d26"
  }

  expect_failures = [var.harness_commit]
}

run "rejects_unexpected_project" {
  command = plan

  variables {
    project_id = "my-other-project"
  }

  expect_failures = [var.project_id]
}

run "rejects_missing_credentials_file" {
  command = plan

  variables {
    credentials_file = "tests/does-not-exist.json"
  }

  expect_failures = [var.credentials_file]
}

run "benchmark_mode_has_no_build_metadata" {
  command = plan

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-mode"] == "benchmark" && google_compute_instance.cell["r01"].labels["role"] == "cell"
    error_message = "The default mode is a benchmark cell."
  }

  assert {
    condition     = !contains(keys(google_compute_instance.cell["r01"].metadata), "mhv27-x264-commit") && !contains(keys(google_compute_instance.cell["r01"].metadata), "mhv27-sources-prefix")
    error_message = "A benchmark cell must not carry the media-build attributes."
  }
}

run "media_build_mode_writes_the_build" {
  command = plan

  variables {
    cell_mode = "media-build"
    media_build_commits = {
      builder = "4926795e98b31dbe974a5df4108e0dab1b19218a"
      x264    = "648699ee2cd3fa57b4387aee9adaf6660cbc7fa1"
      ffmpeg  = "b30809d120253c004eda83ed4a6df18bfa34394d"
      libmoq  = "c55be9bc681cc356c748d9b95884e56beca82d98"
    }
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-mode"] == "media-build" && google_compute_instance.cell["r01"].labels["role"] == "media-build"
    error_message = "cell_mode must reach the startup script and the labels."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-run-prefix"] == "gs://test-bucket/media-builds/20261020-000000"
    error_message = "A media build must land under media-builds/<media_build_id>/, where the benchmark cells read it."
  }

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-sources-prefix"] == "gs://test-bucket/sources"
      && google_compute_instance.cell["r01"].metadata["mhv27-builder-commit"] == "4926795e98b31dbe974a5df4108e0dab1b19218a"
      && google_compute_instance.cell["r01"].metadata["mhv27-x264-commit"] == "648699ee2cd3fa57b4387aee9adaf6660cbc7fa1"
      && google_compute_instance.cell["r01"].metadata["mhv27-ffmpeg-commit"] == "b30809d120253c004eda83ed4a6df18bfa34394d"
      && google_compute_instance.cell["r01"].metadata["mhv27-libmoq-commit"] == "c55be9bc681cc356c748d9b95884e56beca82d98"
    && google_compute_instance.cell["r01"].metadata["mhv27-media-build-components"] == "ffmpeg")
    error_message = "Every commit to build, the components and the sources prefix must reach the startup script."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-media-build-cc"] == ""
    error_message = "Without media_build_congestion_control the VM passes none, so libmoq keeps moq5's default."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].scheduling[0].max_run_duration[0].seconds == 7200 && google_compute_instance.cell["r01"].scheduling[0].instance_termination_action == "DELETE"
    error_message = "A media-build VM keeps the hard cap and is deleted when it expires."
  }
}

run "rejects_media_build_without_commits" {
  command = plan

  variables {
    cell_mode = "media-build"
  }

  expect_failures = [var.media_build_commits]
}

run "rejects_media_build_with_a_short_commit" {
  command = plan

  variables {
    cell_mode = "media-build"
    media_build_commits = {
      builder = "4926795"
      x264    = "648699ee2cd3fa57b4387aee9adaf6660cbc7fa1"
      ffmpeg  = "b30809d120253c004eda83ed4a6df18bfa34394d"
      libmoq  = "c55be9bc681cc356c748d9b95884e56beca82d98"
    }
  }

  expect_failures = [var.media_build_commits]
}

run "rejects_an_unknown_cell_mode" {
  command = plan

  variables {
    cell_mode = "build"
  }

  expect_failures = [var.cell_mode]
}

run "rejects_an_unknown_media_build_congestion_control" {
  command = plan

  variables {
    media_build_congestion_control = "reno"
  }

  expect_failures = [var.media_build_congestion_control]
}

run "rejects_an_unknown_media_build_component" {
  command = plan

  variables {
    media_build_components = ["gstreamer"]
  }

  expect_failures = [var.media_build_components]
}

run "buildinfo_is_required_by_default" {
  command = plan

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-allow-missing-buildinfo"] == "false"
    error_message = "By default the cell must require BUILDINFO.md and check libmoq."
  }
}

run "missing_buildinfo_carries_its_waiver" {
  command = plan

  variables {
    allow_missing_buildinfo = true
    buildinfo_waiver        = "test waiver, smoke only"
  }

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-allow-missing-buildinfo"] == "true"
    && google_compute_instance.cell["r01"].metadata["mhv27-buildinfo-waiver"] == "test waiver, smoke only")
    error_message = "The waiver must reach the cell, which records it in the provenance."
  }
}

run "rejects_missing_buildinfo_without_waiver" {
  command = plan

  variables {
    allow_missing_buildinfo = true
  }

  expect_failures = [var.buildinfo_waiver]
}

run "all_ten_lanes_reach_the_cell" {
  command = plan

  variables {
    lanes = ["moq-obs", "moq-ffmpeg", "srt-obs-0", "srt-obs-120", "srt-ffmpeg-0", "srt-ffmpeg-120", "rtmp-obs", "rtmp-ffmpeg", "webrtc-obs", "webrtc-ffmpeg"]
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-lanes"] == "moq-obs,moq-ffmpeg,srt-obs-0,srt-obs-120,srt-ffmpeg-0,srt-ffmpeg-120,rtmp-obs,rtmp-ffmpeg,webrtc-obs,webrtc-ffmpeg"
    error_message = "The lanes must reach the orchestrator's --protocols as one comma-separated list, in order."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-compose-profiles"] == "moq-obs,moq-ffmpeg,srt-obs,srt-ffmpeg,rtmp-obs,rtmp-ffmpeg,webrtc-obs,webrtc-ffmpeg,benchmark"
    error_message = "The profiles derive from the lanes, each once, plus benchmark: the cell builds them and fetches the OBS packages for the *-obs ones."
  }
}

run "profiles_derive_from_the_lanes" {
  command = plan

  variables {
    lanes = ["srt-obs-120", "moq-ffmpeg", "srt-obs-0"]
  }

  assert {
    condition     = output.compose_profiles == ["srt-obs", "moq-ffmpeg", "benchmark"]
    error_message = "A lane's profile is its key without the latency suffix, each profile once, in lane order, plus benchmark."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-compose-profiles"] == "srt-obs,moq-ffmpeg,benchmark"
    error_message = "The derived profiles must reach the cell."
  }
}

# The SUBGROUP lanes of the paper's rounds are named by the team;
# these are the likely forms. Each runs its <family>-<publisher> profile.
run "accepts_lane_names_with_suffixes" {
  command = plan

  variables {
    lanes = ["moq-ffmpeg-sdt125-desc", "moq-obs-sdt2000-desc", "moq-obs-asc", "moq-ffmpeg-inf-asc", "srt-obs-120", "rtmp-ffmpeg"]
  }

  assert {
    condition     = output.compose_profiles == ["moq-ffmpeg", "moq-obs", "srt-obs", "rtmp-ffmpeg", "benchmark"]
    error_message = "A lane's profile is the first two parts of its key, each profile once, in lane order, plus benchmark."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-lanes"] == "moq-ffmpeg-sdt125-desc,moq-obs-sdt2000-desc,moq-obs-asc,moq-ffmpeg-inf-asc,srt-obs-120,rtmp-ffmpeg"
    error_message = "Lanes with suffixes must reach --protocols as they are."
  }
}

run "rejects_a_malformed_lane" {
  command = plan

  variables {
    lanes = ["moq ffmpeg"]
  }

  expect_failures = [var.lanes]
}

run "rejects_a_lane_with_shell_characters" {
  command = plan

  variables {
    lanes = ["moq-ffmpeg;rm-rf"]
  }

  expect_failures = [var.lanes]
}

run "rejects_two_lanes_glued_by_a_comma" {
  command = plan

  variables {
    lanes = ["moq-ffmpeg,srt-obs-0"]
  }

  expect_failures = [var.lanes]
}

run "rejects_an_uppercase_lane" {
  command = plan

  variables {
    lanes = ["TEAM-moq-ffmpeg-sdt125-desc"]
  }

  expect_failures = [var.lanes]
}

run "rejects_a_lane_without_a_publisher" {
  command = plan

  variables {
    lanes = ["moq"]
  }

  expect_failures = [var.lanes]
}

run "rejects_a_lane_with_an_empty_part" {
  command = plan

  variables {
    lanes = ["moq--ffmpeg"]
  }

  expect_failures = [var.lanes]
}

run "rejects_a_lane_with_a_trailing_dash" {
  command = plan

  variables {
    lanes = ["moq-ffmpeg-"]
  }

  expect_failures = [var.lanes]
}

run "rejects_a_lane_of_49_characters" {
  command = plan

  variables {
    lanes = ["moq-ffmpeg-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]
  }

  expect_failures = [var.lanes]
}

run "accepts_a_lane_of_48_characters" {
  command = plan

  variables {
    lanes = ["moq-ffmpeg-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]
  }
}

run "rejects_a_repeated_lane" {
  command = plan

  variables {
    lanes = ["moq-ffmpeg", "moq-ffmpeg"]
  }

  expect_failures = [var.lanes]
}

run "several_tests_reach_the_cell_in_order" {
  command = plan

  variables {
    tests = ["7", "1", "5"]
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-tests"] == "7,1,5"
    error_message = "The tests must reach the cell as one comma-separated list, in order."
  }
}

run "accepts_every_suite" {
  command = plan

  variables {
    tests = ["1", "2", "3", "5", "6", "7"]
  }
}

# Which suites exist is harness_commit's: run-round.sh check refuses suite 4
# there (tests/run-round-dry-run.sh rejects-suite-4). The module takes any
# suite number, so a suite the team adds needs no change here.
run "accepts_a_suite_number_the_harness_may_add" {
  command = plan

  variables {
    tests = ["1", "4", "12"]
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-tests"] == "1,4,12"
    error_message = "A suite number of one or two digits must reach the cell."
  }
}

run "rejects_a_suite_with_a_leading_zero" {
  command = plan

  variables {
    tests = ["01"]
  }

  expect_failures = [var.tests]
}

run "rejects_a_suite_that_is_not_a_number" {
  command = plan

  variables {
    tests = ["1;reboot"]
  }

  expect_failures = [var.tests]
}

run "rejects_a_suite_list_glued_by_a_comma" {
  command = plan

  variables {
    tests = ["1,5"]
  }

  expect_failures = [var.tests]
}

run "rejects_no_tests" {
  command = plan

  variables {
    tests = []
  }

  expect_failures = [var.tests]
}

run "rejects_a_repeated_test" {
  command = plan

  variables {
    tests = ["1", "1"]
  }

  expect_failures = [var.tests]
}

run "names_derive_from_the_round_id" {
  command = plan

  variables {
    round_id           = "cmp10-c2d16tpc1-s1"
    assign_external_ip = false
  }

  assert {
    condition = (google_compute_network.bench.name == "mhv27-bench-cmp10-c2d16tpc1-s1"
      && google_compute_subnetwork.cells.name == "mhv27-cells-cmp10-c2d16tpc1-s1"
      && google_compute_firewall.iap_ssh[0].name == "mhv27-allow-iap-ssh-cmp10-c2d16tpc1-s1"
      && google_compute_router.nat[0].name == "mhv27-nat-router-cmp10-c2d16tpc1-s1"
    && google_compute_router_nat.nat[0].name == "mhv27-nat-cmp10-c2d16tpc1-s1")
    error_message = "Every shared resource must carry the round_id, so that parallel rounds do not collide."
  }

  assert {
    condition     = google_service_account.cell.account_id == "mhv27-cmp10-c2d16tpc1-${substr(sha1("cmp10-c2d16tpc1-s1"), 0, 7)}"
    error_message = "The service account ID is mhv27-, the round_id cut to 16 characters without a trailing dash, and 7 hex digits of its sha1."
  }
}

run "names_of_round_a" {
  command = plan

  variables {
    round_id           = "cmp10-t2d8-s1"
    assign_external_ip = false
  }
}

run "another_round_id_gives_other_names" {
  command = plan

  variables {
    round_id           = "cmp10-c2d8-s1"
    assign_external_ip = false
  }

  assert {
    condition     = alltrue([for key, name in output.names : name != run.names_of_round_a.names[key]])
    error_message = "Two round_ids must not share any resource name: two workspaces would fight over it."
  }

  assert {
    condition     = length(output.names) == 6 && length(run.names_of_round_a.names) == 6
    error_message = "names must list the network, subnet, firewall, router, NAT and service account."
  }
}

run "service_account_id_of_the_longest_round_id" {
  command = plan

  variables {
    round_id = "cmp10-c2d16tpc1-s1-with-a-long-suffix-0001"
  }

  assert {
    condition     = length(var.round_id) == 42 && can(regex("^[a-z][-a-z0-9]{4,28}[a-z0-9]$", google_service_account.cell.account_id))
    error_message = "A 42-character round_id must still give a valid service account ID of 6-30 characters."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].name == "mhv27-cmp10-c2d16tpc1-s1-with-a-long-suffix-0001-r01-a1" && length(google_compute_instance.cell["r01"].name) <= 63
    error_message = "A 42-character round_id must still give a VM name of at most 63 characters."
  }
}

run "long_round_ids_with_a_common_prefix_get_other_accounts" {
  command = plan

  variables {
    round_id = "cmp10-c2d16tpc1-s1-with-a-long-suffix-0002"
  }

  assert {
    condition     = output.names.service_account != run.service_account_id_of_the_longest_round_id.names.service_account
    error_message = "The hash must tell apart round_ids whose first 16 characters are the same."
  }
}

run "rejects_a_round_id_too_long_for_the_names" {
  command = plan

  variables {
    round_id = "cmp10-c2d16tpc1-s1-with-a-long-suffix-00001"
  }

  expect_failures = [var.round_id]
}

run "one_cell_per_replica_and_attempt" {
  command = plan

  variables {
    round_id = "r2-t2d8"
    replicas = 3
    cells = {
      r01 = { zone = "us-central1-b", attempt = 1 }
      r02 = { zone = "us-central1-c", attempt = 1 }
      r03 = { zone = "us-central1-b", attempt = 2 }
    }
    max_parallel = 3
  }

  assert {
    condition = (google_compute_instance.cell["r01"].name == "mhv27-r2-t2d8-r01-a1"
      && google_compute_instance.cell["r02"].name == "mhv27-r2-t2d8-r02-a1"
    && google_compute_instance.cell["r03"].name == "mhv27-r2-t2d8-r03-a2")
    error_message = "Each VM is mhv27-<round_id>-<replica>-a<attempt>."
  }

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-run-prefix"] == "gs://test-bucket/runs/r2-t2d8/r01/a1"
    && google_compute_instance.cell["r03"].metadata["mhv27-run-prefix"] == "gs://test-bucket/runs/r2-t2d8/r03/a2")
    error_message = "Each attempt writes its own prefix: objectCreator cannot overwrite the one a failed attempt wrote."
  }

  assert {
    condition = (google_compute_instance.cell["r03"].metadata["mhv27-replica"] == "r03"
      && google_compute_instance.cell["r03"].metadata["mhv27-attempt"] == "2"
      && google_compute_instance.cell["r03"].labels["replica"] == "r03"
    && google_compute_instance.cell["r03"].labels["attempt"] == "2")
    error_message = "The replica and attempt must reach the cell and its labels."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].zone == "us-central1-b" && google_compute_instance.cell["r02"].zone == "us-central1-c"
    error_message = "Each cell runs in the zone its entry of cells says."
  }

  assert {
    condition = alltrue([for key, cell in google_compute_instance.cell :
    google_compute_instance_iam_member.cell_self_delete[key].instance_name == cell.name && google_compute_instance_iam_member.cell_self_delete[key].zone == cell.zone])
    error_message = "Each cell gets its own self-delete grant, on its own instance and zone."
  }

  assert {
    condition     = length(output.cell_names) == 3 && output.run_prefixes["r02"] == "gs://test-bucket/runs/r2-t2d8/r02/a1"
    error_message = "The outputs list every cell."
  }
}

# The account email and subnet ID are only known after apply; the mocked
# provider makes them up, in a state of its own so that the plans of the other
# runs stay unaffected.
run "cells_share_the_round_service_account_and_subnet" {
  command   = apply
  state_key = "shared"

  # The mock's made-up member would fail the provider's own IAM member check.
  override_resource {
    target = google_service_account.cell
    values = {
      email  = "mhv27-cells@test-project.iam.gserviceaccount.com"
      member = "serviceAccount:mhv27-cells@test-project.iam.gserviceaccount.com"
    }
  }

  variables {
    replicas     = 2
    max_parallel = 2
    cells = {
      r01 = { zone = "us-central1-b", attempt = 1 }
      r02 = { zone = "us-central1-c", attempt = 2 }
    }
  }

  assert {
    condition = (length(google_compute_instance_iam_member.cell_self_delete) == 2
      && alltrue([for cell in google_compute_instance.cell : cell.service_account[0].email == google_service_account.cell.email])
      && alltrue([for cell in google_compute_instance.cell : cell.network_interface[0].subnetwork == google_compute_subnetwork.cells.id])
    && alltrue([for key, grant in google_compute_instance_iam_member.cell_self_delete : grant.member == google_service_account.cell.member]))
    error_message = "The cells of a round share one service account and one subnet, and each grant goes to that account."
  }

  assert {
    condition     = google_storage_bucket_iam_member.cell_reader.member == google_service_account.cell.member && google_storage_bucket_iam_member.cell_writer.member == google_service_account.cell.member
    error_message = "The bucket grants are made once per round, to the shared service account."
  }
}

run "no_cells_keeps_the_shared_resources" {
  command = plan

  variables {
    cells = {}
  }

  assert {
    condition     = length(google_compute_instance.cell) == 0 && google_service_account.cell.account_id != "" && google_compute_network.bench.name == "mhv27-bench-first-moq-ffmpeg-s1"
    error_message = "With no cells the round keeps its network and service account."
  }
}

run "rejects_more_cells_than_max_parallel" {
  command = plan

  variables {
    replicas     = 3
    max_parallel = 2
    cells = {
      r01 = { zone = "us-central1-b", attempt = 1 }
      r02 = { zone = "us-central1-b", attempt = 1 }
      r03 = { zone = "us-central1-b", attempt = 1 }
    }
  }

  expect_failures = [var.cells]
}

run "rejects_a_replica_beyond_replicas" {
  command = plan

  variables {
    replicas = 1
    cells    = { r02 = { zone = "us-central1-b", attempt = 1 } }
  }

  expect_failures = [var.cells]
}

run "rejects_a_malformed_replica_key" {
  command = plan

  variables {
    cells = { replica1 = { zone = "us-central1-b", attempt = 1 } }
  }

  expect_failures = [var.cells]
}

run "rejects_a_cell_outside_the_zones" {
  command = plan

  variables {
    cells = { r01 = { zone = "us-central1-f", attempt = 1 } }
  }

  expect_failures = [var.cells]
}

run "rejects_an_attempt_beyond_max_attempts" {
  command = plan

  variables {
    cells = { r01 = { zone = "us-central1-b", attempt = 3 } }
  }

  expect_failures = [var.cells]
}

run "rejects_a_zone_of_another_region" {
  command = plan

  variables {
    zones = ["us-central1-b", "us-west1-a"]
  }

  expect_failures = [var.zones]
}

run "max_run_seconds_within_max_round_hours" {
  command = plan

  variables {
    max_round_hours = 1.5
    max_run_seconds = 5400
  }

  assert {
    condition     = google_compute_instance.cell["r01"].scheduling[0].max_run_duration[0].seconds == 5400 && google_compute_instance.cell["r01"].metadata["mhv27-max-run-seconds"] == "5400"
    error_message = "max_run_seconds must reach max_run_duration and the provenance."
  }
}

run "rejects_max_run_seconds_beyond_max_round_hours" {
  command = plan

  variables {
    max_round_hours = 1.5
    max_run_seconds = 5401
  }

  expect_failures = [var.max_run_seconds]
}

run "rejects_a_media_build_on_several_vms" {
  command = plan

  variables {
    cell_mode = "media-build"
    media_build_commits = {
      builder = "4926795e98b31dbe974a5df4108e0dab1b19218a"
      x264    = "648699ee2cd3fa57b4387aee9adaf6660cbc7fa1"
      ffmpeg  = "b30809d120253c004eda83ed4a6df18bfa34394d"
      libmoq  = "c55be9bc681cc356c748d9b95884e56beca82d98"
    }
    replicas = 2
    cells = {
      r01 = { zone = "us-central1-b", attempt = 1 }
      r02 = { zone = "us-central1-c", attempt = 1 }
    }
  }

  expect_failures = [var.cell_mode]
}

run "impersonation_instead_of_a_key_file" {
  command = plan

  variables {
    credentials_file            = null
    impersonate_service_account = "deployer@test-project.iam.gserviceaccount.com"
  }

  assert {
    condition     = google_compute_instance.cell["r01"].machine_type == "t2d-standard-8"
    error_message = "A plan with impersonation and no key file must go through."
  }
}

run "rejects_both_key_file_and_impersonation" {
  command = plan

  variables {
    impersonate_service_account = "deployer@test-project.iam.gserviceaccount.com"
  }

  expect_failures = [var.impersonate_service_account]
}

run "rejects_neither_key_file_nor_impersonation" {
  command = plan

  variables {
    credentials_file = null
  }

  expect_failures = [var.impersonate_service_account]
}

run "rejects_an_impersonation_target_that_is_not_a_service_account" {
  command = plan

  variables {
    credentials_file            = null
    impersonate_service_account = "someone@example.com"
  }

  expect_failures = [var.impersonate_service_account]
}

run "unpinned_by_default" {
  command = plan

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-publisher-cpuset"] == ""
      && google_compute_instance.cell["r01"].metadata["mhv27-subscriber-cpuset"] == ""
      && google_compute_instance.cell["r01"].metadata["mhv27-housekeeping-cpuset"] == ""
    && google_compute_instance.cell["r01"].metadata["mhv27-video-x264-threads"] == "")
    error_message = "Without pinning variables the cell must get empty pinning metadata, which it reads as unpinned."
  }

  assert {
    condition     = jsonencode(local.pinned_cpu_ids) == "[]"
    error_message = "An unpinned round names no CPU."
  }
}

run "pinning_reaches_the_cell" {
  command = plan

  variables {
    publisher_cpuset    = "1-5"
    subscriber_cpuset   = "6"
    housekeeping_cpuset = "7"
    video_x264_threads  = 5
  }

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-publisher-cpuset"] == "1-5"
      && google_compute_instance.cell["r01"].metadata["mhv27-subscriber-cpuset"] == "6"
      && google_compute_instance.cell["r01"].metadata["mhv27-housekeeping-cpuset"] == "7"
    && google_compute_instance.cell["r01"].metadata["mhv27-video-x264-threads"] == "5")
    error_message = "The four pinning variables must reach the cell as metadata, verbatim."
  }

  assert {
    condition     = jsonencode(local.pinned_cpu_ids) == "[1,2,3,4,5,6,7]"
    error_message = "pinned_cpu_ids, which run-round.sh compares with the machine type, must expand the ranges."
  }
}

run "pinning_accepts_lists_and_ranges" {
  command = plan

  variables {
    publisher_cpuset    = "0,2-3"
    subscriber_cpuset   = "4,5"
    housekeeping_cpuset = "6-6"
    video_x264_threads  = 3
  }

  assert {
    condition     = jsonencode(local.pinned_cpu_ids) == "[0,2,3,4,5,6]"
    error_message = "pinned_cpu_ids must hold every CPU of every set, once, in order."
  }
}

run "pinned_cpu_ids_are_numbers_in_numeric_order" {
  command = plan

  variables {
    publisher_cpuset    = "8-11"
    subscriber_cpuset   = "2"
    housekeeping_cpuset = "12,3"
    video_x264_threads  = 4
  }

  assert {
    condition     = jsonencode(local.pinned_cpu_ids) == "[2,3,8,9,10,11,12]"
    error_message = "pinned_cpu_ids must be numbers in numeric order, so that run-round.sh reads its maximum right."
  }
}

run "rejects_a_malformed_cpuset" {
  command = plan

  variables {
    publisher_cpuset    = "1-"
    subscriber_cpuset   = "6"
    housekeeping_cpuset = "7"
    video_x264_threads  = 5
  }

  expect_failures = [var.publisher_cpuset]
}

run "rejects_a_cpuset_of_core_counts" {
  command = plan

  variables {
    publisher_cpuset    = "1-5"
    subscriber_cpuset   = "6 7"
    housekeeping_cpuset = "7"
    video_x264_threads  = 5
  }

  expect_failures = [var.subscriber_cpuset]
}

run "rejects_a_backwards_range" {
  command = plan

  variables {
    publisher_cpuset    = "1-5"
    subscriber_cpuset   = "6"
    housekeeping_cpuset = "7-6"
    video_x264_threads  = 5
  }

  expect_failures = [var.housekeeping_cpuset]
}

run "rejects_partial_pinning" {
  command = plan

  variables {
    publisher_cpuset = "1-5"
  }

  expect_failures = [var.video_x264_threads]
}

run "rejects_x264_threads_without_cpusets" {
  command = plan

  variables {
    video_x264_threads = 5
  }

  expect_failures = [var.video_x264_threads]
}

run "rejects_zero_x264_threads" {
  command = plan

  variables {
    publisher_cpuset    = "1-5"
    subscriber_cpuset   = "6"
    housekeeping_cpuset = "7"
    video_x264_threads  = 0
  }

  expect_failures = [var.video_x264_threads]
}

run "rejects_fractional_x264_threads" {
  command = plan

  variables {
    publisher_cpuset    = "1-5"
    subscriber_cpuset   = "6"
    housekeeping_cpuset = "7"
    video_x264_threads  = 2.5
  }

  expect_failures = [var.video_x264_threads]
}

# --- harness_layout = "r1-v1.2.0": R1's harness, tag v1.2.0 (bridge to the earlier harness) -----

run "current_layout_keeps_its_source_and_media_build" {
  command = plan

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-harness-layout"] == "current"
      && google_compute_instance.cell["r01"].metadata["mhv27-source-uri"] == "gs://test-bucket/sources/moq-benchmark-ef64d267b29075b8e553dedc63589a2f348257de.tar.gz"
    && google_compute_instance.cell["r01"].metadata["mhv27-media-build-uri"] == "gs://test-bucket/media-builds/20261020-000000")
    error_message = "Without harness_layout the round runs the current harness, from the plain source tarball and with its media build."
  }

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-measure-interface-rate"] == "false"
      && google_compute_instance.cell["r01"].metadata["mhv27-capture-pcap"] == "false"
      && google_compute_instance.cell["r01"].metadata["mhv27-pcap-snaplen"] == "128"
    && google_compute_instance.cell["r01"].metadata["mhv27-measure-queue-backlog"] == "false")
    error_message = "The interceptor monitor is off unless the round file asks for it."
  }
}

run "r1_layout_reaches_the_cell" {
  command = plan

  variables {
    harness_layout = "r1-v1.2.0"
    harness_commit = "6c128e7b9779c5d84d96b7348ced613ab22fcbb7"
    media_build_id = null
    lanes          = ["rtmp", "srt-0", "srt-125", "webrtc", "moq-direct-125", "moq-direct", "moq-direct-inf", "moq-direct-125-asc", "moq-direct-asc", "moq-direct-inf-asc"]
    lane_profiles = {
      rtmp           = "rtmp", srt-0 = "srt", srt-125 = "srt", webrtc = "webrtc-gstreamer", moq-direct-125 = "moq-direct",
      moq-direct     = "moq-direct", moq-direct-inf = "moq-direct", moq-direct-125-asc = "moq-direct",
      moq-direct-asc = "moq-direct", moq-direct-inf-asc = "moq-direct"
    }
    measure_interface_rate = true
    capture_pcap           = true
    measure_queue_backlog  = true
  }

  assert {
    condition     = output.compose_profiles == ["rtmp", "srt", "webrtc-gstreamer", "moq-direct", "benchmark"]
    error_message = "With the R1 layout the profiles come from lane_profiles, each once, in lane order, plus benchmark."
  }

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-harness-layout"] == "r1-v1.2.0"
      && google_compute_instance.cell["r01"].metadata["mhv27-source-uri"] == "gs://test-bucket/sources/moq-benchmark-6c128e7b9779c5d84d96b7348ced613ab22fcbb7-with-submodules.tar.gz"
    && google_compute_instance.cell["r01"].metadata["mhv27-media-build-uri"] == "")
    error_message = "An R1 cell fetches the tarball with the submodules, under its own name, and no media build."
  }

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-lanes"] == "rtmp,srt-0,srt-125,webrtc,moq-direct-125,moq-direct,moq-direct-inf,moq-direct-125-asc,moq-direct-asc,moq-direct-inf-asc"
      && google_compute_instance.cell["r01"].metadata["mhv27-measure-interface-rate"] == "true"
      && google_compute_instance.cell["r01"].metadata["mhv27-capture-pcap"] == "true"
    && google_compute_instance.cell["r01"].metadata["mhv27-measure-queue-backlog"] == "true")
    error_message = "R1's lanes, in order, and the interceptor monitor must reach the cell."
  }
}

run "r1_layout_rejects_pinning" {
  command = plan

  variables {
    harness_layout      = "r1-v1.2.0"
    media_build_id      = null
    lanes               = ["rtmp"]
    lane_profiles       = { rtmp = "rtmp" }
    publisher_cpuset    = "1-5"
    subscriber_cpuset   = "6"
    housekeeping_cpuset = "7"
    video_x264_threads  = 5
  }

  expect_failures = [var.harness_layout]
}

run "r1_layout_rejects_a_lane_v1_2_0_does_not_have" {
  command = plan

  variables {
    harness_layout = "r1-v1.2.0"
    media_build_id = null
    lanes          = ["rtmp", "moq-ffmpeg"]
    lane_profiles  = { rtmp = "rtmp", moq-ffmpeg = "moq-ffmpeg" }
  }

  expect_failures = [var.lanes]
}

run "r1_layout_needs_a_profile_per_lane" {
  command = plan

  variables {
    harness_layout = "r1-v1.2.0"
    media_build_id = null
    lanes          = ["rtmp", "webrtc"]
    lane_profiles  = { rtmp = "rtmp" }
  }

  expect_failures = [var.lane_profiles]
}

run "r1_layout_rejects_a_media_build" {
  command = plan

  variables {
    harness_layout = "r1-v1.2.0"
    lanes          = ["rtmp"]
    lane_profiles  = { rtmp = "rtmp" }
  }

  expect_failures = [var.media_build_id]
}

run "current_layout_needs_a_media_build" {
  command = plan

  variables {
    media_build_id = null
  }

  expect_failures = [var.media_build_id]
}

run "current_layout_rejects_r1_lanes" {
  command = plan

  variables {
    lanes = ["rtmp", "moq-direct-inf"]
  }

  expect_failures = [var.lanes]
}

run "current_layout_rejects_lane_profiles" {
  command = plan

  variables {
    lane_profiles = { moq-ffmpeg = "moq-ffmpeg" }
  }

  expect_failures = [var.lane_profiles]
}

run "rejects_an_unknown_layout" {
  command = plan

  variables {
    harness_layout = "r1"
  }

  expect_failures = [var.harness_layout]
}

run "network_offloads_are_left_alone_by_default" {
  command = plan

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-network-offloads"] == ""
    error_message = "Without network_offloads the cell must leave docker's defaults."
  }
}

run "network_offloads_off_reaches_the_cell" {
  command = plan

  variables {
    network_offloads = "off"
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-network-offloads"] == "off"
    error_message = "network_offloads = off must reach the cell."
  }
}

run "rejects_a_network_offloads_value_other_than_off" {
  command = plan

  variables {
    network_offloads = "on"
  }

  expect_failures = [var.network_offloads]
}

run "kernel_congestion_control_is_left_alone_by_default" {
  command = plan

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-kernel-cc"] == ""
    error_message = "Without kernel_congestion_control the cell must leave the kernel's default."
  }
}

run "kernel_congestion_control_reaches_the_cell" {
  command = plan

  variables {
    kernel_congestion_control = "bbr"
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-kernel-cc"] == "bbr"
    error_message = "The kernel congestion control of the round must reach the cell."
  }
}

run "rejects_a_kernel_congestion_control_r2_does_not_compare" {
  command = plan

  variables {
    kernel_congestion_control = "reno"
  }

  expect_failures = [var.kernel_congestion_control]
}

run "rejects_an_empty_kernel_congestion_control" {
  command = plan

  variables {
    kernel_congestion_control = ""
  }

  expect_failures = [var.kernel_congestion_control]
}

run "no_seed_without_seed_base" {
  command = plan

  assert {
    condition = (google_compute_instance.cell["r01"].metadata["mhv27-seed-base"] == ""
    && google_compute_instance.cell["r01"].metadata["mhv27-suite-seeds"] == "")
    error_message = "Without seed_base the cell must pass no --seed."
  }
}

# The expected seeds come from Python's hashlib, not from Terraform:
# int(sha256("mhv27-seed:20261102:<replica>:<suite>").hexdigest()[:8], 16) % 2**31.
run "each_replica_gets_its_own_seed_per_suite" {
  command = plan

  variables {
    seed_base = 20261102
    tests     = ["1", "2", "5"]
    replicas  = 2
    cells     = { r01 = { zone = "us-central1-b", attempt = 1 }, r02 = { zone = "us-central1-c", attempt = 1 } }
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-suite-seeds"] == "1=696829109,2=1650754813,5=549976944"
    error_message = "r01's seeds must be the sha256 derivation of seed_base, r01 and each suite."
  }

  assert {
    condition     = google_compute_instance.cell["r02"].metadata["mhv27-suite-seeds"] == "1=1693953216,2=1784510427,5=723733651"
    error_message = "r02's seeds must be the sha256 derivation of seed_base, r02 and each suite."
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-seed-base"] == "20261102"
    error_message = "seed_base must reach the cell for its provenance."
  }

  assert {
    condition     = length(distinct(flatten([for replica in values(local.suite_seeds) : values(replica)]))) == 6
    error_message = "Every replica and suite must get a seed of its own."
  }
}

# Another round with the same seed_base (the BBR one after the CUBIC one), a
# retry, another zone and another suite order give replica r01 the same seed
# for each suite.
run "a_replica_keeps_its_seeds_across_rounds_and_attempts" {
  command = plan

  variables {
    round_id     = "r2-b"
    seed_base    = 20261102
    tests        = ["5", "1"]
    max_attempts = 3
    cells        = { r01 = { zone = "us-central1-c", attempt = 3 } }
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-suite-seeds"] == "5=549976944,1=696829109"
    error_message = "r01's seed of each suite must not depend on the round, the attempt, the zone or the suite order."
  }
}

run "replica_10_gets_its_seeds" {
  command = plan

  variables {
    seed_base    = 20261102
    tests        = ["1", "2", "5"]
    replicas     = 10
    max_parallel = 10
    cells        = { r10 = { zone = "us-central1-b", attempt = 1 } }
  }

  assert {
    condition     = google_compute_instance.cell["r10"].metadata["mhv27-suite-seeds"] == "1=1715300793,2=1141111047,5=870276541"
    error_message = "r10's seeds must be the sha256 derivation of seed_base, r10 and each suite."
  }
}

run "another_seed_base_gives_other_seeds" {
  command = plan

  variables {
    seed_base = 20261103
  }

  assert {
    condition     = google_compute_instance.cell["r01"].metadata["mhv27-suite-seeds"] == "1=852463016"
    error_message = "r01's seed of suite 1 with seed_base 20261103 must be its sha256 derivation, not 20261102's 696829109."
  }
}

run "rejects_a_negative_seed_base" {
  command = plan

  variables {
    seed_base = -1
  }

  expect_failures = [var.seed_base]
}

run "rejects_a_seed_base_beyond_the_orchestrator_range" {
  command = plan

  variables {
    seed_base = 2147483648
  }

  expect_failures = [var.seed_base]
}

run "rejects_a_fractional_seed_base" {
  command = plan

  variables {
    seed_base = 1.5
  }

  expect_failures = [var.seed_base]
}

run "r1_layout_rejects_a_seed_base" {
  command = plan

  variables {
    harness_layout = "r1-v1.2.0"
    media_build_id = null
    lanes          = ["rtmp"]
    lane_profiles  = { rtmp = "rtmp" }
    seed_base      = 1
  }

  expect_failures = [var.seed_base]
}

run "rejects_a_tiny_snaplen" {
  command = plan

  variables {
    pcap_snaplen = 16
  }

  expect_failures = [var.pcap_snaplen]
}
