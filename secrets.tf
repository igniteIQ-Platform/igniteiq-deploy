# ── Relay signing secret (X-Relay-Secret) ────────────────────────────────────
# The relay proxies Platform → Depot status requests. Deployed in bootstrap
# (it needs the internal LB address, created post-Helm); the secret is here.

resource "random_password" "relay" {
  length  = var.relay_secret_length
  special = var.relay_secret_special
}

resource "google_secret_manager_secret" "relay" {
  project   = var.project_id
  secret_id = "depot-relay-secret-${var.slug}"
  replication {
    auto {}
  }
  depends_on = [google_project_service.enabled]
}

resource "google_secret_manager_secret_version" "relay" {
  secret      = google_secret_manager_secret.relay.id
  secret_data = random_password.relay.result
}

# ── Depot v2 install-time secrets ────────────────────────────────────────────
resource "random_password" "depot_v2" {
  for_each = toset(local.v2_secrets)
  length   = 48
  special  = false
}

resource "google_secret_manager_secret" "depot_v2" {
  for_each  = toset(local.v2_secrets)
  project   = var.project_id
  secret_id = "depot-v2-${each.value}-${var.slug}"
  replication {
    auto {}
  }
  depends_on = [google_project_service.enabled]
}

resource "google_secret_manager_secret_version" "depot_v2" {
  # 🔴 Static keys, like the two resources above. Iterating the SECRET resource instead made
  # the key set unknown until apply, which `terraform plan` tolerates by deferring and
  # `terraform import` cannot: import evaluates the whole configuration up front, so EVERY
  # import in the root failed with "Invalid for_each argument",
  # whatever resource was being imported. Found on the first tenant import, 2026-10-22.
  #
  # Terraform's own advice in that error: "define the map keys statically in your
  # configuration and place apply-time results only in the map values." local.v2_secrets is
  # that list, and it is already what random_password.depot_v2 and
  # google_secret_manager_secret.depot_v2 iterate.
  for_each    = toset(local.v2_secrets)
  secret      = google_secret_manager_secret.depot_v2[each.key].id
  secret_data = random_password.depot_v2[each.key].result
}

# The tenant's one relay runs as depot-sa and, for v2, mounts `depot-v2-client-secret-<slug>`
# as a file from Secret Manager (--update-secrets in the v2 bootstrap), which it exchanges
# for the engine's token (ENG-1084). Its RELAY_SECRET is the one it already has. The prefix
# condition in iam.tf does not match this secret (the prefix ends in `<slug>-`), so it needs
# its own grant, on the one secret.
resource "google_secret_manager_secret_iam_member" "depot_v2_relay_reader" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.depot_v2["client-secret"].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.depot.email}"
}

# A relay deployed by the v2 bootstrap mounts RELAY_SECRET from Secret Manager, and depot-sa
# reads it at start-up, so it needs this one secret.
resource "google_secret_manager_secret_iam_member" "depot_v2_relay_secret_reader" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.relay.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.depot.email}"
}
