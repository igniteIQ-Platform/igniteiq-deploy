# ── Paylocity credential secret shells — off unless paylocity_enabled = true ─────────────
#
# Studio's "Connect Paylocity" writes the customer's Paylocity client credentials into these
# secrets through the write-only path in iam.tf (platform_secret_version_adder): the platform
# can add a version but cannot create a secret or read one back, so the empty secrets must
# exist first. depot-sa reads them, for the ingestion runtime's Paylocity connection.
#
# No value is ever written here. Terraform state holds only the secret names.
#
# Kept out of secrets.tf on purpose: the parity check derives its expectations from that file
# and expands every for_each'd secret over the ServiceTitan fields.

locals {
  paylocity_secret_fields = ["client-id", "client-secret", "company-ids", "environment"]
}

resource "google_secret_manager_secret" "paylocity" {
  for_each  = var.paylocity_enabled ? toset(local.paylocity_secret_fields) : toset([])
  project   = var.project_id
  secret_id = "${var.slug}-paylocity-${each.value}"
  replication {
    auto {}
  }
  depends_on = [time_sleep.apis_ready]

  # The values are the customer's and exist nowhere else; a plan that would delete them
  # should fail, not proceed.
  lifecycle {
    prevent_destroy = true
  }
}

resource "google_secret_manager_secret_iam_member" "paylocity_depot_reader" {
  for_each  = google_secret_manager_secret.paylocity
  project   = var.project_id
  secret_id = each.value.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.depot.email}"
}
