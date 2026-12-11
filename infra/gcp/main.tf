locals {
  media_build = var.cell_mode == "media-build"

  r1_layout = var.harness_layout == "r1-v1.2.0"

  # In the current harness a lane's compose profile is the first two parts of
  # its key, <family>-<publisher>: srt-ffmpeg-0 and srt-ffmpeg-120 run the
  # srt-ffmpeg profile, moq-ffmpeg-inf-asc runs moq-ffmpeg
  # (benchmark/protocols.py); run-round.sh check compares each with the
  # profile protocols.py gives the lane at harness_commit. R1's keys do not
  # follow it, so its round file names each lane's profile. The benchmark
  # profile is the runner itself.
  lane_profiles = [for lane in var.lanes : (local.r1_layout
    ? var.lane_profiles[lane]
  : regex("^[a-z0-9]+-[a-z0-9]+", lane))]
  compose_profiles = concat(distinct(local.lane_profiles), ["benchmark"])

  # What a benchmark cell fetches; run-round.sh checks both before a round.
  # R1's tarball carries the moq submodule, so it never shares a name with a
  # plain git archive of the same commit. R1 fetches no media build.
  source_uri      = "gs://${var.bucket}/sources/moq-benchmark-${var.harness_commit}${local.r1_layout ? "-with-submodules" : ""}.tar.gz"
  media_build_uri = var.media_build_id == null ? "" : "gs://${var.bucket}/media-builds/${var.media_build_id}"

  # Every named resource carries the round_id, so that several rounds, each in
  # its own Terraform workspace, can exist in the project at the same time. A
  # service account ID has 6-30 characters, so it keeps a readable prefix of
  # the round_id plus a hash of all of it: two round_ids that share the prefix
  # still get different accounts. run-round.sh derives the same names for its
  # inventory check.
  names = {
    network         = "mhv27-bench-${var.round_id}"
    subnetwork      = "mhv27-cells-${var.round_id}"
    iap_firewall    = "mhv27-allow-iap-ssh-${var.round_id}"
    nat_router      = "mhv27-nat-router-${var.round_id}"
    nat             = "mhv27-nat-${var.round_id}"
    service_account = "mhv27-${replace(substr(var.round_id, 0, 16), "/-+$/", "")}-${substr(sha1(var.round_id), 0, 7)}"
  }

  # One VM per replica and attempt. The attempt is in the name and in the
  # results prefix: objectCreator cannot overwrite, so a retry must not write
  # where the failed attempt did.
  cells = {
    for key, cell in var.cells : key => {
      zone    = cell.zone
      attempt = cell.attempt
      name    = "mhv27-${var.round_id}-${key}-a${cell.attempt}"
      prefix = (local.media_build
        ? local.media_build_uri
      : "gs://${var.bucket}/runs/${var.round_id}/${key}/a${cell.attempt}")
    }
  }

  labels = {
    project = "mhv27-bench"
    role    = local.media_build ? "media-build" : "cell"
    round   = var.round_id
  }

  # Only a media-build VM gets these: the commits it must build and where the
  # sources are. try() keeps a benchmark plan valid with media_build_commits = null.
  media_build_metadata = local.media_build ? {
    mhv27-sources-prefix         = "gs://${var.bucket}/sources"
    mhv27-builder-commit         = try(var.media_build_commits.builder, "")
    mhv27-x264-commit            = try(var.media_build_commits.x264, "")
    mhv27-ffmpeg-commit          = try(var.media_build_commits.ffmpeg, "")
    mhv27-libmoq-commit          = try(var.media_build_commits.libmoq, "")
    mhv27-media-build-components = join(" ", var.media_build_components)
    mhv27-media-build-cc         = var.media_build_congestion_control == null ? "" : var.media_build_congestion_control
  } : {}

  # The CPU ids the three cpusets name, expanded, as numbers in ascending
  # order: run-round.sh compares them with the guest CPUs of the machine type.
  # Empty when unpinned. (sort() would turn them into strings, where "10" < "2".)
  named_cpu_ids = distinct(flatten([
    for spec in [var.publisher_cpuset, var.subscriber_cpuset, var.housekeeping_cpuset] : [
      for part in compact(split(",", spec)) : (length(split("-", part)) == 1
        ? [tonumber(part)]
      : range(tonumber(split("-", part)[0]), tonumber(split("-", part)[1]) + 1))
    ]
  ]))
  pinned_cpu_ids = (length(local.named_cpu_ids) == 0 ? [] :
  [for cpu in range(max(local.named_cpu_ids...) + 1) : cpu if contains(local.named_cpu_ids, cpu)])

  # The --seed of each replica and suite: a function of seed_base,
  # the replica key and the suite ID only, so a retry, and the same replica in
  # another round with the same seed_base, run each suite with the same seed.
  # The first 8 hex digits of the sha256, modulo 2^31, the range the
  # orchestrator accepts (benchmark/seeding.py SEED_LIMIT). Empty without
  # seed_base. run-round.sh check prints them.
  suite_seeds = var.seed_base == null ? {} : {
    for replica in [for n in range(1, var.replicas + 1) : format("r%02d", n)] : replica => {
      for test in var.tests : test => parseint(substr(sha256("mhv27-seed:${var.seed_base}:${replica}:${test}"), 0, 8), 16) % 2147483648
    }
  }

  # Google's documented source range for IAP TCP forwarding.
  iap_tcp_forwarding_range = "35.235.240.0/20"
}

# A dedicated network: unlike "default", it has no ingress rules, and its
# subnet stays clear of the harness bridges (10.0.1.0/24 and 10.0.2.0/24).
# Each round has its own network, shared by its cells, and none is peered, so
# every round can reuse the same subnet range.
resource "google_compute_network" "bench" {
  name                    = local.names.network
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "cells" {
  name                     = local.names.subnetwork
  network                  = google_compute_network.bench.id
  region                   = var.region
  ip_cidr_range            = "10.128.0.0/24"
  private_ip_google_access = true
}

resource "google_compute_firewall" "iap_ssh" {
  count = var.allow_iap_ssh ? 1 : 0

  name          = local.names.iap_firewall
  network       = google_compute_network.bench.id
  direction     = "INGRESS"
  source_ranges = [local.iap_tcp_forwarding_range]
  target_tags   = ["mhv27-cell"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

resource "google_compute_router" "nat" {
  count = var.assign_external_ip ? 0 : 1

  name    = local.names.nat_router
  network = google_compute_network.bench.id
  region  = var.region
}

resource "google_compute_router_nat" "nat" {
  count = var.assign_external_ip ? 0 : 1

  name                               = local.names.nat
  router                             = google_compute_router.nat[0].name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

resource "google_service_account" "cell" {
  account_id   = local.names.service_account
  display_name = "mhv27 cells of round ${var.round_id}"

  lifecycle {
    precondition {
      condition     = can(regex("^[a-z][-a-z0-9]{4,28}[a-z0-9]$", local.names.service_account))
      error_message = "The service account ID derived from round_id must be 6-30 lowercase letters, digits and dashes, start with a letter and not end with a dash."
    }
  }
}

# A benchmark cell reads sources/ and media-builds/ and writes runs/; a
# media-build VM reads sources/ and writes media-builds/. objectCreator cannot
# overwrite, so a finished run or build cannot be clobbered.
resource "google_storage_bucket_iam_member" "cell_reader" {
  bucket = var.bucket
  role   = "roles/storage.objectViewer"
  member = google_service_account.cell.member
}

resource "google_storage_bucket_iam_member" "cell_writer" {
  bucket = var.bucket
  role   = "roles/storage.objectCreator"
  member = google_service_account.cell.member
}

resource "google_compute_instance" "cell" {
  for_each = local.cells

  name         = each.value.name
  machine_type = var.machine_type
  zone         = each.value.zone
  labels       = merge(local.labels, { replica = each.key, attempt = tostring(each.value.attempt) })
  tags         = ["mhv27-cell"]

  lifecycle {
    precondition {
      condition     = can(regex("^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$", each.value.name))
      error_message = "The VM name derived from round_id, replica and attempt must be at most 63 lowercase letters, digits and dashes, start with a letter and not end with a dash."
    }
  }

  # Only when asked for: T2D rejects the block, and null keeps the machine
  # type's own SMT setting.
  dynamic "advanced_machine_features" {
    for_each = var.threads_per_core == null ? [] : [var.threads_per_core]
    content {
      threads_per_core = advanced_machine_features.value
    }
  }

  boot_disk {
    auto_delete = true

    initialize_params {
      image  = var.boot_image
      size   = var.boot_disk_gb
      type   = "pd-balanced"
      labels = merge(local.labels, { replica = each.key, attempt = tostring(each.value.attempt) })
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.cells.id

    dynamic "access_config" {
      for_each = var.assign_external_ip ? [1] : []
      content {}
    }
  }

  # On-demand, and a host maintenance event restarts the cell instead of
  # live-migrating it mid-run. max_run_duration is the hard cap.
  scheduling {
    provisioning_model          = "STANDARD"
    on_host_maintenance         = "TERMINATE"
    automatic_restart           = true
    instance_termination_action = "DELETE"

    max_run_duration {
      seconds = var.max_run_seconds
    }
  }

  service_account {
    email  = google_service_account.cell.email
    scopes = ["cloud-platform"]
  }

  metadata = merge({
    startup-script                = file("${path.module}/cell-startup.sh")
    mhv27-mode                    = var.cell_mode
    mhv27-round-id                = var.round_id
    mhv27-replica                 = each.key
    mhv27-attempt                 = tostring(each.value.attempt)
    mhv27-run-prefix              = each.value.prefix
    mhv27-source-uri              = local.source_uri
    mhv27-harness-commit          = var.harness_commit
    mhv27-harness-layout          = var.harness_layout
    mhv27-media-build-uri         = local.media_build_uri
    mhv27-tests                   = join(",", var.tests)
    mhv27-lanes                   = join(",", var.lanes)
    mhv27-compose-profiles        = join(",", local.compose_profiles)
    mhv27-docker-version          = var.docker_version
    mhv27-compose-version         = var.compose_version
    mhv27-keep-vm-on-failure      = tostring(var.keep_vm_on_failure)
    mhv27-max-run-seconds         = tostring(var.max_run_seconds)
    mhv27-provisioning-model      = "STANDARD"
    mhv27-on-host-maintenance     = "TERMINATE"
    mhv27-threads-per-core        = var.threads_per_core == null ? "default" : tostring(var.threads_per_core)
    mhv27-cpu-sample-seconds      = tostring(var.cpu_sample_seconds)
    mhv27-allow-missing-buildinfo = tostring(var.allow_missing_buildinfo)
    mhv27-buildinfo-waiver        = var.buildinfo_waiver
    mhv27-publisher-cpuset        = var.publisher_cpuset
    mhv27-subscriber-cpuset       = var.subscriber_cpuset
    mhv27-housekeeping-cpuset     = var.housekeeping_cpuset
    mhv27-video-x264-threads      = var.video_x264_threads == null ? "" : tostring(var.video_x264_threads)
    mhv27-measure-interface-rate  = tostring(var.measure_interface_rate)
    mhv27-capture-pcap            = tostring(var.capture_pcap)
    mhv27-measure-queue-backlog   = tostring(var.measure_queue_backlog)
    mhv27-pcap-snaplen            = tostring(var.pcap_snaplen)
    mhv27-kernel-cc               = var.kernel_congestion_control == null ? "" : var.kernel_congestion_control
    mhv27-seed-base               = var.seed_base == null ? "" : tostring(var.seed_base)
    mhv27-network-offloads        = var.network_offloads == null ? "" : var.network_offloads
    mhv27-media-dump              = tostring(var.media_dump)
    mhv27-moq-binlog              = tostring(var.moq_binlog)
    mhv27-moq-quic-stats          = tostring(var.moq_quic_stats)
    mhv27-ffmpeg-readrate-catchup = var.ffmpeg_readrate_catchup == null ? "" : tostring(var.ffmpeg_readrate_catchup)
    mhv27-suite-seeds             = var.seed_base == null ? "" : join(",", [for test in var.tests : "${test}=${local.suite_seeds[each.key][test]}"])
  }, local.media_build_metadata)

  depends_on = [
    google_storage_bucket_iam_member.cell_reader,
    google_storage_bucket_iam_member.cell_writer,
    google_compute_router_nat.nat,
  ]
}

# Lets each cell delete itself, and nothing else, when its run ends.
resource "google_compute_instance_iam_member" "cell_self_delete" {
  for_each = google_compute_instance.cell

  instance_name = each.value.name
  zone          = each.value.zone
  role          = "roles/compute.instanceAdmin.v1"
  member        = google_service_account.cell.member
}
