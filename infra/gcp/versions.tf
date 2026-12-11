terraform {
  required_version = ">= 1.9"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.8"
    }
  }
}

# The deployer identity is always explicit: either its key file, or the
# operator's own ADC impersonating it. Plain ambient ADC is never the deployer:
# on a GCE VM it would be the VM's service account, from another project.
provider "google" {
  credentials                 = var.credentials_file == null ? null : file(var.credentials_file)
  impersonate_service_account = var.impersonate_service_account
  project                     = var.project_id
  region                      = var.region
}
