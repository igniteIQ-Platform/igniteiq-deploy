# ── Intake — files the customer sends, kept and processed in this project ──────────────
#
# Every file sent to IgniteIQ (a Studio upload or a drop) lands in this project's intake
# bucket and is checked, scanned for personal data, labeled and indexed here, by an intake
# worker that runs in the Depot cluster. File content never leaves this project for
# IgniteIQ: only ids, states and PII levels cross to the IgniteIQ platform.
#
# 🔴 Everything in this file costs nothing while it sits idle, and nothing in it runs.
# Intake ships turned off. IgniteIQ turns it on per customer, with no apply: the worker is
# installed only then, and every secret value is added only then. What this file creates:
#   - an empty bucket, with its lifecycle, CORS and arrival notifications;
#   - the arrival topic, with no message retention, and the worker's subscription to it;
#   - the APIs the worker calls, enabled but unused;
#   - two service accounts (the worker, and a create-only drop writer) and their grants;
#   - two secret shells with no versions (a version is what Secret Manager bills).
# The worker's own database is created later, by a separate opt-in, because it bills from
# the hour it exists. No Helm release, no secret value and no key is created here.
#
# Everything here is additive: on a running tenant an apply only adds these resources.
#
# This is the Google Cloud form of intake's storage, events and identity. The worker reaches
# each of them through its own interface, so the same worker runs on another cloud's
# equivalent of this file.

locals {
  intake_bucket    = "${var.project_id}-intake"
  intake_namespace = "intake"        # the Kubernetes namespace the intake chart installs into
  intake_ksa       = "intake-worker" # the chart's Kubernetes ServiceAccount for the worker

  # Where each kind of object lives. GCS has no folders: these prefixes come into being as
  # the worker writes under them, and the rules below are keyed on them.
  intake_prefix = {
    inbox      = "intake/inbox/"      # uploads waiting to be checked; transient
    drop       = "intake/drop/"       # files written by the drop identity, one folder per drop
    blobs      = "intake/blobs/"      # accepted files, content-addressed, kept
    quarantine = "intake/quarantine/" # refused files, readable by no one, deleted after 7 days
    extracts   = "intake/extracts/"   # data extracted from accepted files
  }

  # An upload that is never processed, and a file refused for carrying a full card number,
  # are deleted 7 days after they arrive. Accepted files and extracts are kept.
  intake_inbox_days      = 7
  intake_quarantine_days = 7

  # Enabled in their own resource, with their own wait, rather than added to apis.tf's list:
  # a change to that list re-creates apis.tf's wait, which a running tenant should not see.
  # Enabling an API costs nothing; they bill only when called. Kept on destroy, as apis.tf does.
  intake_apis = [
    "storage.googleapis.com",
    "pubsub.googleapis.com",     # arrival events
    "dlp.googleapis.com",        # Sensitive Data Protection: finding personal data
    "aiplatform.googleapis.com", # Vertex AI: embeddings
    "documentai.googleapis.com", # Document AI: text from scanned pages
  ]
}

resource "google_project_service" "intake" {
  for_each                   = toset(local.intake_apis)
  project                    = var.project_id
  service                    = each.value
  disable_on_destroy         = false
  disable_dependent_services = false
}

# The same wait as apis.tf's, for the same reason: an API reports enabled before it is usable.
resource "time_sleep" "intake_apis_ready" {
  create_duration = "90s"

  triggers = {
    apis = join(",", sort(local.intake_apis))
  }

  depends_on = [google_project_service.intake]
}

# ── The intake bucket ───────────────────────────────────────────────────────────────────
resource "google_storage_bucket" "intake" {
  project                     = var.project_id
  name                        = local.intake_bucket
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false
  labels                      = local.labels

  # A deleted object is gone, not kept for a week as GCS keeps it by default. A refused file
  # may hold a full card number, and its deletion must be a deletion. Soft-deleted bytes
  # would also bill.
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  lifecycle_rule {
    condition {
      age            = local.intake_inbox_days
      matches_prefix = [local.intake_prefix.inbox]
    }
    action {
      type = "Delete"
    }
  }

  lifecycle_rule {
    condition {
      age            = local.intake_quarantine_days
      matches_prefix = [local.intake_prefix.quarantine]
    }
    action {
      type = "Delete"
    }
  }

  # A drop writer that stops halfway through a multipart upload leaves parts that bill as
  # storage and are never listed as objects.
  lifecycle_rule {
    condition {
      age = 1
    }
    action {
      type = "AbortIncompleteMultipartUpload"
    }
  }

  # Studio uploads straight into this bucket, from the browser, as a form POST against a
  # policy the worker signs for one object and 15 minutes. The policy carries the size range,
  # so the store enforces it. CORS lets those browsers POST, from Studio's own origins only.
  # With no origins set there is no CORS rule, and a browser upload is refused.
  dynamic "cors" {
    for_each = length(var.intake_upload_origins) > 0 ? [1] : []
    content {
      origin          = var.intake_upload_origins
      method          = ["POST"]
      response_header = ["Content-Type"]
      max_age_seconds = 3600
    }
  }

  depends_on = [time_sleep.intake_apis_ready]
}

# ── Arrival events ──────────────────────────────────────────────────────────────────────
# GCS announces every new object under the inbox and drop prefixes on this topic. The topic
# keeps no messages of its own (topic retention bills); the worker's subscription holds
# what it has not yet read.
resource "google_pubsub_topic" "intake_arrivals" {
  project = var.project_id
  name    = "intake-arrivals"
  labels  = local.labels

  depends_on = [time_sleep.intake_apis_ready]
}

resource "google_pubsub_subscription" "intake_arrivals_worker" {
  project = var.project_id
  name    = "intake-arrivals-worker"
  topic   = google_pubsub_topic.intake_arrivals.id
  labels  = local.labels

  ack_deadline_seconds       = 60
  message_retention_duration = "604800s" # 7 days, Pub/Sub's default, for unread messages only
  retain_acked_messages      = false

  # Never expires. A subscription with no reader for 31 days is otherwise deleted, and intake
  # is off for most tenants for longer than that.
  expiration_policy {
    ttl = ""
  }
}

# GCS publishes as its own service agent in this project, which must be allowed to.
data "google_storage_project_service_account" "this" {
  project = var.project_id
}

resource "google_pubsub_topic_iam_member" "intake_arrivals_gcs_publisher" {
  project = var.project_id
  topic   = google_pubsub_topic.intake_arrivals.name
  role    = "roles/pubsub.publisher"
  member  = "serviceAccount:${data.google_storage_project_service_account.this.email_address}"
}

resource "google_storage_notification" "intake_arrivals" {
  for_each           = toset(["inbox", "drop"])
  bucket             = google_storage_bucket.intake.name
  topic              = google_pubsub_topic.intake_arrivals.id
  payload_format     = "JSON_API_V1"
  event_types        = ["OBJECT_FINALIZE"]
  object_name_prefix = local.intake_prefix[each.key]

  depends_on = [google_pubsub_topic_iam_member.intake_arrivals_gcs_publisher]
}

# ── The intake worker's identity ────────────────────────────────────────────────────────
resource "google_service_account" "intake_worker" {
  project      = var.project_id
  account_id   = "intake-worker"
  display_name = "Intake worker — processes files in the intake bucket"
}

# Same ordering trap as iam.tf: the identity pool exists only once the cluster does.
resource "google_service_account_iam_member" "intake_worker_wi" {
  service_account_id = google_service_account.intake_worker.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${local.intake_namespace}/${local.intake_ksa}]"

  depends_on = [google_container_cluster.depot]
}

# Signing the upload links: iam.serviceAccounts.signBlob, on its own account only.
resource "google_service_account_iam_member" "intake_worker_signer" {
  service_account_id = google_service_account.intake_worker.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.intake_worker.email}"
}

# Object admin, not creator: the worker moves files between prefixes and rewrites its own
# state with generation preconditions. On this bucket only, which holds nothing but intake.
resource "google_storage_bucket_iam_member" "intake_worker_objects" {
  bucket = google_storage_bucket.intake.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.intake_worker.email}"
}

resource "google_pubsub_subscription_iam_member" "intake_worker_subscriber" {
  project      = var.project_id
  subscription = google_pubsub_subscription.intake_arrivals_worker.name
  role         = "roles/pubsub.subscriber"
  member       = "serviceAccount:${google_service_account.intake_worker.email}"
}

# The three services the worker calls on a file, in this project: finding personal data,
# embeddings, and text from scanned pages. None of the three roles reads BigQuery, storage
# or secrets.
resource "google_project_iam_member" "intake_worker_dlp_user" {
  project = var.project_id
  role    = "roles/dlp.user"
  member  = "serviceAccount:${google_service_account.intake_worker.email}"
}

resource "google_project_iam_member" "intake_worker_aiplatform_user" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = "serviceAccount:${google_service_account.intake_worker.email}"
}

resource "google_project_iam_member" "intake_worker_documentai_user" {
  project = var.project_id
  role    = "roles/documentai.apiUser"
  member  = "serviceAccount:${google_service_account.intake_worker.email}"
}

# ── The drop identity: write-only, under intake/drop/ ──────────────────────────────────
# One per tenant. Whoever holds its key can create objects under intake/drop/ and do nothing
# else: not read, list, overwrite or delete anything, there or anywhere. A drop folder is a set
# of default labels, not a security boundary. Its key is created when intake is turned on and
# kept in the secret below; none exists until then, and none is ever in Terraform state.
resource "google_service_account" "intake_drop" {
  project      = var.project_id
  account_id   = "intake-drop"
  display_name = "Intake drop writer — can only add files under intake/drop/"
}

resource "google_storage_bucket_iam_member" "intake_drop_creator" {
  bucket = google_storage_bucket.intake.name
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${google_service_account.intake_drop.email}"
  condition {
    title      = "intake drop prefix only"
    expression = "resource.name.startsWith(\"projects/_/buckets/${local.intake_bucket}/objects/${local.intake_prefix.drop}\")"
  }
}

# ── Secret shells, with no versions ─────────────────────────────────────────────────────
# A shell costs nothing; a version bills. Every value is added when intake is turned on,
# never here, so none is ever in Terraform state.

# The secret the IgniteIQ platform presents to the worker. The platform adds its value when
# intake is turned on, through the write-only path in iam.tf (secretVersionAdder), and can
# never read it back. The worker reads it to check each request.
resource "google_secret_manager_secret" "intake_api" {
  project   = var.project_id
  secret_id = "${var.slug}-intake-api-secret"
  labels    = local.labels
  replication {
    auto {}
  }
  depends_on = [time_sleep.apis_ready]
}

resource "google_secret_manager_secret_iam_member" "intake_api_worker_reader" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.intake_api.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.intake_worker.email}"
}

# The drop identity's key, written here as the first version when intake is turned on.
resource "google_secret_manager_secret" "intake_drop_key" {
  project   = var.project_id
  secret_id = "${var.slug}-intake-drop-key"
  labels    = local.labels
  replication {
    auto {}
  }
  depends_on = [time_sleep.apis_ready]
}

resource "google_secret_manager_secret_iam_member" "intake_drop_key_worker_reader" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.intake_drop_key.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.intake_worker.email}"
}

resource "google_secret_manager_secret_iam_member" "intake_drop_key_worker_writer" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.intake_drop_key.secret_id
  role      = "roles/secretmanager.secretVersionAdder"
  member    = "serviceAccount:${google_service_account.intake_worker.email}"
}
