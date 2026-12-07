# Enable the APIs the stack needs. Kept non-destroy so a `terraform destroy`
# doesn't disable APIs other workloads in the project may rely on.

locals {
  required_apis = [
    "container.googleapis.com",
    "sqladmin.googleapis.com",
    "servicenetworking.googleapis.com",
    "artifactregistry.googleapis.com",
    "secretmanager.googleapis.com",
    "bigquery.googleapis.com",
    "run.googleapis.com",
    "compute.googleapis.com",
    "iam.googleapis.com",
  ]
}

resource "google_project_service" "enabled" {
  for_each                   = toset(local.required_apis)
  project                    = var.project_id
  service                    = each.value
  disable_on_destroy         = false
  disable_dependent_services = false
}

# Google reports an API as enabled before it is usable: for a few minutes after Compute Engine is
# turned on, creating a GKE cluster fails with a 403 that says the API "has not been used in
# project … or it is disabled" (GCE_PERMISSION_DENIED). A brand-new project hits that on its first
# apply, because this module is what turns the APIs on. Everything that needs an API waits on this
# instead of on google_project_service directly.
#
# It waits once, on the first apply. Later applies find it in state and do not wait, unless the
# API list changes, which re-creates it and waits again for the new ones.
resource "time_sleep" "apis_ready" {
  create_duration = "90s"

  triggers = {
    apis = join(",", sort(local.required_apis))
  }

  depends_on = [google_project_service.enabled]
}
