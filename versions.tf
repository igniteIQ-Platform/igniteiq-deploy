# igniteiq-deploy — Terraform that provisions an IgniteIQ Depot ingestion stack
# inside the customer's own GCP project. IgniteIQ's onboarding runner applies it as
# a deployer identity the customer grants for the build; IgniteIQ never receives the
# customer's credentials and keeps only the write-only + data-plane grants this module
# creates. See igniteiq-platform services/onboarding/BUILD.md.

terraform {
  required_version = ">= 1.5"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 5.40, < 7.0"
    }
    # No resource uses google-beta any more. The entry stays because every tenant applied
    # before this change still has three resources recorded under it in state, and
    # `terraform init` installs whatever state references: without this constraint it would
    # fetch the newest release, outside the ceiling above. Delete it once every live tenant
    # has applied, together with the `moved` blocks.
    google-beta = {
      source  = "hashicorp/google-beta"
      version = ">= 5.40, < 7.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6"
    }
    null = {
      source  = "hashicorp/null"
      version = ">= 3.2"
    }
    # time_sleep in apis.tf: waits for newly enabled APIs to become usable.
    time = {
      source  = "hashicorp/time"
      version = ">= 0.9"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

data "google_project" "this" {
  project_id = var.project_id
}
