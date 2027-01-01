# ── Intake — files the customer sends, kept and processed in this project ──────────────
#
# Every file sent to IgniteIQ (a Studio upload or a drop) lands in this project's intake
# bucket and is checked, scanned for personal data, labeled and indexed here, by an intake
# worker that runs in the Depot cluster. File content never leaves this project for
# IgniteIQ: only ids, states and PII levels cross to the IgniteIQ platform.
#
# 🔴 Everything in this file costs nothing while it sits idle, and nothing in it runs.
# Intake ships turned off. The first time IgniteIQ turns it on for a customer, the customer
# runs an apply that adds intake's database and one command that makes the drop key; after
# that, turning it off and on needs neither. The worker is installed only once intake is on,
# and every secret value is added only then. What this file creates:
#   - an empty bucket, with its lifecycle, CORS and arrival notifications;
#   - the arrival topic and its dead-letter topic, with no message retention, and a
#     subscription to each;
#   - the APIs the worker calls, enabled but unused;
#   - an empty bucket for the malware scanner's signatures;
#   - four service accounts (the worker, a create-only drop writer, the malware scanner and its
#     signatures' refresh) and their grants;
#   - two secret shells with no versions (a version is what Secret Manager bills).
# The worker's own database is created later, by a separate opt-in, because it bills from
# the hour it exists. No Helm release, no secret value and no key is created here.
#
# This is the Google Cloud form of intake's storage, events and identity. The worker reaches
# each of them through its own interface, so the same worker runs on another cloud's
# equivalent of this file.

locals {
  intake_bucket    = "${var.project_id}-intake"
  intake_namespace = "intake"
  intake_ksa       = "intake-worker"

  # The Kubernetes accounts intake's chart gives the scanner and the signature refresh.
  intake_scanner_ksa    = "intake-scanner"
  intake_signatures_ksa = "intake-signatures"

  # Where the scanner's signatures are kept: a folder in a bucket of their own.
  intake_signatures_mirror = "${google_storage_bucket.intake_signatures.name}/clamav"

  # GCS has no folders: these prefixes come into being as the worker writes under them.
  intake_prefix = {
    inbox      = "intake/inbox/"
    drop       = "intake/drop/"
    blobs      = "intake/blobs/"      # content-addressed, kept
    quarantine = "intake/quarantine/" # refused files; the worker never serves them
    extracts   = "intake/extracts/"
  }

  # An upload that is never processed, and a file refused for carrying a full card number,
  # are deleted 7 days after they arrive. Accepted files and extracts are kept. A file stuck
  # in received for 7 days loses its object too; the worker's sweeper is what prevents that.
  intake_inbox_days      = 7
  intake_quarantine_days = 7

  # Unset: Studio's own hosts for this customer, in prod and in dev.
  intake_upload_origins = var.intake_upload_origins != null ? var.intake_upload_origins : [
    "https://${var.slug}.studio.igniteiq.com",
    "https://${var.slug}.studio-dev.igniteiq.com",
  ]

  # Enabled in their own resource, with their own wait, rather than added to apis.tf's list:
  # a change to that list re-creates apis.tf's wait, which a running tenant should not see.
  # Enabling an API costs nothing; they bill only when called. Kept on destroy, as apis.tf does.
  intake_apis = [
    "storage.googleapis.com",
    "pubsub.googleapis.com",     # arrival events
    "dlp.googleapis.com",        # Sensitive Data Protection: finding personal data
    "aiplatform.googleapis.com", # Vertex AI: embeddings
    "documentai.googleapis.com", # Document AI: text from scanned pages
    # Upload policies are signed with signBlob: under Workload Identity the worker has no key.
    "iamcredentials.googleapis.com",
  ]
}

resource "google_project_service" "intake" {
  for_each                   = toset(local.intake_apis)
  project                    = var.project_id
  service                    = each.value
  disable_on_destroy         = false
  disable_dependent_services = false
}

# An API reports enabled before it is usable.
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
  # so the store enforces it, and is what keeps others out: CORS only lets Studio's pages see
  # the response. Studio reads the generation to name the object version it reports.
  dynamic "cors" {
    for_each = length(local.intake_upload_origins) > 0 ? [1] : []
    content {
      origin          = local.intake_upload_origins
      method          = ["POST"]
      response_header = ["Content-Type", "ETag", "x-goog-generation"]
      max_age_seconds = 3600
    }
  }

  depends_on = [time_sleep.intake_apis_ready]
}

# ── Arrival events ──────────────────────────────────────────────────────────────────────
# Topics keep no messages of their own (topic retention bills); subscriptions hold what is
# unread.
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
  message_retention_duration = "604800s"
  retain_acked_messages      = false

  # A subscription with no reader for 31 days is otherwise deleted, and intake is off for most
  # tenants for longer than that.
  expiration_policy {
    ttl = ""
  }

  retry_policy {
    minimum_backoff = "10s"
    maximum_backoff = "600s"
  }

  # An arrival the worker keeps failing on stops being redelivered and waits, for 7 days, on
  # intake-arrivals-dead. The file itself stays in the bucket for the sweeper.
  dead_letter_policy {
    dead_letter_topic     = google_pubsub_topic.intake_arrivals_dead.id
    max_delivery_attempts = 10
  }

  depends_on = [
    google_pubsub_topic_iam_member.intake_arrivals_dead_pubsub_publisher,
  ]
}

resource "google_pubsub_topic" "intake_arrivals_dead" {
  project = var.project_id
  name    = "intake-arrivals-dead"
  labels  = local.labels

  depends_on = [time_sleep.intake_apis_ready]
}

# A dead-letter topic with no subscription drops what it is sent.
resource "google_pubsub_subscription" "intake_arrivals_dead" {
  project = var.project_id
  name    = "intake-arrivals-dead"
  topic   = google_pubsub_topic.intake_arrivals_dead.id
  labels  = local.labels

  message_retention_duration = "604800s"
  retain_acked_messages      = false

  expiration_policy {
    ttl = ""
  }
}

# Pub/Sub moves a message to the dead-letter topic as its own service agent, which needs to
# publish there and to acknowledge on the subscription it is moving the message from.
locals {
  intake_pubsub_agent = "serviceAccount:service-${data.google_project.this.number}@gcp-sa-pubsub.iam.gserviceaccount.com"
}

resource "google_pubsub_topic_iam_member" "intake_arrivals_dead_pubsub_publisher" {
  project = var.project_id
  topic   = google_pubsub_topic.intake_arrivals_dead.name
  role    = "roles/pubsub.publisher"
  member  = local.intake_pubsub_agent
}

resource "google_pubsub_subscription_iam_member" "intake_arrivals_worker_pubsub_subscriber" {
  project      = var.project_id
  subscription = google_pubsub_subscription.intake_arrivals_worker.name
  role         = "roles/pubsub.subscriber"
  member       = local.intake_pubsub_agent
}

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

# signBlob on its own account only, for upload policies.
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

# None of the three roles reads BigQuery, storage or secrets.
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
# of default labels, not a security boundary. Customers using their own service account get
# the same condition on it.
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

# ── The malware scanner's signatures ────────────────────────────────────────────────────
# Every file is scanned with ClamAV before it is read. Its signatures are public data that
# change daily: a scheduled job in the cluster fetches them from ClamAV's own servers into this
# bucket, and each scanner loads them from here when it starts, so a scanner needs no internet
# access of its own and never runs on signatures as old as its image.
#
# A bucket of its own, because the scanner parses untrusted files: its identity reads this and
# nothing else, and no customer file is ever here. Empty until intake is turned on, then about
# 115 MB.
resource "google_storage_bucket" "intake_signatures" {
  project                     = var.project_id
  name                        = "${var.project_id}-intake-signatures"
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  labels                      = local.labels

  # Nothing here is worth keeping: the next refresh fetches it again.
  force_destroy = true

  # The refresh replaces objects all day, and soft-deleted copies would bill for a week.
  soft_delete_policy {
    retention_duration_seconds = 0
  }

  lifecycle_rule {
    condition {
      age = 1
    }
    action {
      type = "AbortIncompleteMultipartUpload"
    }
  }

  depends_on = [time_sleep.intake_apis_ready]
}

resource "google_service_account" "intake_scanner" {
  project      = var.project_id
  account_id   = "intake-scanner"
  display_name = "Intake scanner — can only read the malware signatures"
}

resource "google_service_account" "intake_signatures" {
  project      = var.project_id
  account_id   = "intake-signatures"
  display_name = "Intake signature refresh — can only write the malware signatures"
}

# 🔴 These two grants are everything either account may do. Neither may ever reach the intake
# bucket, and neither is the worker's account. tests/test_intake_signatures.py fails otherwise.
resource "google_storage_bucket_iam_member" "intake_scanner_reader" {
  bucket = google_storage_bucket.intake_signatures.name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.intake_scanner.email}"
}

# Object user, not creator: a refresh starts from what is here, replaces it and removes what is
# superseded. Unlike object admin, it cannot change who may reach an object.
resource "google_storage_bucket_iam_member" "intake_signatures_writer" {
  bucket = google_storage_bucket.intake_signatures.name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.intake_signatures.email}"
}

resource "google_service_account_iam_member" "intake_scanner_wi" {
  service_account_id = google_service_account.intake_scanner.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${local.intake_namespace}/${local.intake_scanner_ksa}]"

  depends_on = [google_container_cluster.depot]
}

resource "google_service_account_iam_member" "intake_signatures_wi" {
  service_account_id = google_service_account.intake_signatures.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${local.intake_namespace}/${local.intake_signatures_ksa}]"

  depends_on = [google_container_cluster.depot]
}

# ── Secret shells, with no versions ─────────────────────────────────────────────────────
# A shell costs nothing; a version bills. Every value is added when intake is turned on,
# never here, so none is ever in Terraform state.

# What the IgniteIQ platform presents to the worker. The platform adds its value through the
# write-only path in iam.tf (secretVersionAdder) and can never read it back.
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

# The drop identity's HMAC key, for S3 tools. scripts/intake_drop_hmac.sh, run by the customer
# when intake is turned on, creates it and writes it here. Only the customer reads it: the
# worker writes through its own account and never needs the key, so the key never passes
# through IgniteIQ. Nothing of IgniteIQ's holds HMAC key admin: that role is project-wide and
# cannot be narrowed to one account, so it could mint a key for any service account here.
resource "google_secret_manager_secret" "intake_drop_key" {
  project   = var.project_id
  secret_id = "${var.slug}-intake-drop-key"
  labels    = local.labels
  replication {
    auto {}
  }
  depends_on = [time_sleep.apis_ready]
}
