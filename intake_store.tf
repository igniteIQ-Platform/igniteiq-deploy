# ── Intake's store — its own Postgres instance, created only when intake_store is on ──────
#
# The intake worker keeps its catalog and vector index (Postgres with pgvector) on an instance
# of its own, not on depot-sql: intake's load and index builds never compete with Depot's
# cursor state, and the store is the same on every cloud.
#
# 🔴 This instance bills every hour from the moment it exists (about $52 a month at the
# default tier). That is why it is off by default and created only when IgniteIQ chooses this
# customer to turn intake on: the customer turns intake_store on and runs an apply, and that
# apply is their consent to the cost. Everything else intake needs is in intake.tf and is free
# while idle.
#
# Terraform creates the instance, one database and two database users, and nothing inside
# the database. The pgvector extension, tables, roles and row-level security are versioned
# migrations that intake's chart runs, as their own identity, before each new worker serves.
#
# Two identities, so that row-level security binds the worker:
#   intake-migrate  the chart's migrations Job. In cloudsqlsuperuser: it creates the extension
#                   and owns every table.
#   intake-worker   an ordinary database user. It owns nothing; the migrations grant it the
#                   table privileges it needs, and row-level security applies to it.
#
# Both sign in with Cloud SQL IAM database authentication, each as its own service account: a
# short-lived token from Workload Identity is the password, over TLS. No database password
# exists, so none is in state, in a secret or in the cluster.
#
# On another cloud the module makes that cloud's managed Postgres with pgvector instead.

locals {
  intake_store          = var.intake_store ? 1 : 0
  intake_store_instance = "intake-sql"
  intake_store_database = "intake"
  intake_migrate_ksa    = "intake-migrate"
  # Postgres names an IAM service-account user by its email without ".gserviceaccount.com".
  intake_store_user = trimsuffix(google_service_account.intake_worker.email, ".gserviceaccount.com")
}

resource "google_sql_database_instance" "intake_store" {
  count            = local.intake_store
  project          = var.project_id
  name             = local.intake_store_instance
  region           = var.region
  database_version = "POSTGRES_15"

  settings {
    # Enterprise, said outright: the db-custom tiers exist only in it, and a provider or API
    # default that moves would otherwise propose a new instance.
    edition           = "ENTERPRISE"
    tier              = var.intake_store_tier
    availability_type = "ZONAL"
    disk_type         = "PD_SSD"
    disk_size         = 10
    disk_autoresize   = true
    user_labels       = local.labels

    # Blocks deleting the instance through the console, gcloud or the API, not only Terraform.
    deletion_protection_enabled = true

    ip_configuration {
      ipv4_enabled    = false
      private_network = "projects/${var.project_id}/global/networks/default"
      # TLS on every connection; no client certificate, so any Postgres client can connect.
      ssl_mode = "ENCRYPTED_ONLY"
    }

    database_flags {
      name  = "cloudsql.iam_authentication"
      value = "on"
    }

    # As depot-sql (R4 in cloudsql.tf): this holds every file's catalog record, labels and
    # vectors, and rebuilding them means reprocessing every file.
    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = true
      start_time                     = "09:00"
      transaction_log_retention_days = 7

      backup_retention_settings {
        retained_backups = 30
        retention_unit   = "COUNT"
      }
    }
  }

  deletion_protection = true

  # 🔴 Turning intake_store off after it was on must not delete the customer's data. With
  # prevent_destroy, any plan that would delete this instance stops with an error, and the
  # apply never starts; turning intake off is a platform switch and needs no apply. Deleting
  # the store is a separate, deliberate act: edit this line, then the deletion protection above.
  lifecycle {
    prevent_destroy = true
  }

  # Ordering trap 1 (network.tf): without the peering the instance never gets a private IP.
  depends_on = [google_service_networking_connection.depot_psa]
}

resource "google_sql_database" "intake_store" {
  count    = local.intake_store
  project  = var.project_id
  name     = local.intake_store_database
  instance = google_sql_database_instance.intake_store[0].name

  # A failed teardown is better than a dropped database.
  deletion_policy = "ABANDON"

  lifecycle {
    prevent_destroy = true
  }
}

# ── The migrations' identity — exists only with the store ───────────────────────────────
resource "google_service_account" "intake_migrate" {
  count        = local.intake_store
  project      = var.project_id
  account_id   = "intake-migrate"
  display_name = "Intake migrations — owns the schema on intake's store"
}

# The Kubernetes service account intake's chart runs its migrations Job as. Same ordering trap
# as iam.tf: the identity pool exists only once the cluster does.
resource "google_service_account_iam_member" "intake_migrate_wi" {
  count              = local.intake_store
  service_account_id = google_service_account.intake_migrate[0].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${local.intake_namespace}/${local.intake_migrate_ksa}]"

  depends_on = [google_container_cluster.depot]
}

resource "google_sql_user" "intake_migrate" {
  count    = local.intake_store
  project  = var.project_id
  instance = google_sql_database_instance.intake_store[0].name
  # Postgres names an IAM service-account user by its email without ".gserviceaccount.com".
  name = trimsuffix(google_service_account.intake_migrate[0].email, ".gserviceaccount.com")
  type = "CLOUD_IAM_SERVICE_ACCOUNT"

  # Postgres refuses to drop a role that owns objects, and this one owns the schema.
  deletion_policy = "ABANDON"
}

resource "google_sql_user" "intake_worker" {
  count    = local.intake_store
  project  = var.project_id
  instance = google_sql_database_instance.intake_store[0].name
  name     = local.intake_store_user
  type     = "CLOUD_IAM_SERVICE_ACCOUNT"

  # Postgres also refuses to drop a role that holds privileges, and the migrations grant this
  # one privileges on their tables.
  deletion_policy = "ABANDON"
}

# The migrations' database user joins cloudsqlsuperuser, the Cloud SQL role that may create
# extensions, for CREATE EXTENSION vector. The worker's user does not. Through gcloud because
# the Google provider this module allows (< 7.0) cannot set a user's database roles. Runs as
# whoever runs the apply, once per user.
resource "null_resource" "intake_store_migrate_roles" {
  count = local.intake_store
  triggers = {
    user = google_sql_user.intake_migrate[0].id
  }

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      if ! gcloud sql users assign-roles --help >/dev/null 2>&1; then
        echo "[intake-store] this gcloud has no 'sql users assign-roles'; run 'gcloud components update' and apply again" >&2
        exit 1
      fi
      gcloud sql users assign-roles "$DB_USER" \
        --project="$PROJECT_ID" --instance="$INSTANCE" \
        --type=CLOUD_IAM_SERVICE_ACCOUNT --database-roles=cloudsqlsuperuser --quiet
    EOT
    environment = {
      PROJECT_ID = var.project_id
      INSTANCE   = google_sql_database_instance.intake_store[0].name
      DB_USER    = google_sql_user.intake_migrate[0].name
    }
  }
}

# Sign in to the store (IAM database authentication) and connect to it, on this instance
# only, for both identities. instanceUser is what lets the token be a password; client also
# lets them use Google's connectors, and read the instance's server certificate to verify it.
resource "google_project_iam_member" "intake_worker_store_user" {
  count   = local.intake_store
  project = var.project_id
  role    = "roles/cloudsql.instanceUser"
  member  = "serviceAccount:${google_service_account.intake_worker.email}"
  condition {
    title      = "intake store only"
    expression = "resource.name == \"projects/${var.project_id}/instances/intake-sql\""
  }
}

resource "google_project_iam_member" "intake_worker_store_client" {
  count   = local.intake_store
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.intake_worker.email}"
  condition {
    title      = "intake store only"
    expression = "resource.name == \"projects/${var.project_id}/instances/intake-sql\""
  }
}

resource "google_project_iam_member" "intake_migrate_store_user" {
  count   = local.intake_store
  project = var.project_id
  role    = "roles/cloudsql.instanceUser"
  member  = "serviceAccount:${google_service_account.intake_migrate[0].email}"
  condition {
    title      = "intake store only"
    expression = "resource.name == \"projects/${var.project_id}/instances/intake-sql\""
  }
}

resource "google_project_iam_member" "intake_migrate_store_client" {
  count   = local.intake_store
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.intake_migrate[0].email}"
  condition {
    title      = "intake store only"
    expression = "resource.name == \"projects/${var.project_id}/instances/intake-sql\""
  }
}
