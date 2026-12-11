output "cell_names" {
  description = "Name of each cell VM, by replica."
  value       = { for key, cell in google_compute_instance.cell : key => cell.name }
}

output "run_prefixes" {
  description = "Where each VM uploads its log and status, by replica: runs/<round_id>/<replica>/a<attempt>/ for a benchmark cell (with results and provenance), media-builds/<media_build_id>/ for a media-build VM (with the build output)."
  value       = { for key, cell in local.cells : key => cell.prefix }
}

output "serial_log_commands" {
  description = "Prints each cell's startup script output from the serial console, by replica."
  value = {
    for key, cell in google_compute_instance.cell :
    key => "gcloud compute instances get-serial-port-output ${cell.name} --zone ${cell.zone} --project ${var.project_id}"
  }
}

output "compose_profiles" {
  description = "Compose profiles the cells build: derived from lanes, or taken from lane_profiles with harness_layout = \"r1-v1.2.0\"."
  value       = local.compose_profiles
}

output "names" {
  description = "Names of the resources the cells of this round share, all derived from round_id: what the inventory check looks for after destroy."
  value       = local.names
}
