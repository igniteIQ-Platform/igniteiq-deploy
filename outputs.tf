output "project_id" {
  value       = var.project_id
  description = "The project this Depot stack was provisioned into."
}

output "cluster_name" {
  value       = google_container_cluster.depot.name
  description = "Depot ingestion cluster."
}

output "sql_private_ip" {
  value       = google_sql_database_instance.depot.private_ip_address
  description = "Depot config database private IP."
}

output "connector_repository" {
  value       = google_artifact_registry_repository.depot_connectors.name
  description = "In-project Depot connector repository."
}

output "servicetitan_secret_shells" {
  value       = [for s in google_secret_manager_secret.st : s.secret_id]
  description = "Empty ServiceTitan credential secrets — populated later, self-serve, in Studio."
}

# The relay URL / workspace ID / client creds are produced by the runtime
# bootstrap and reported to IgniteIQ via the infra-ready callback; they are not
# Terraform-managed outputs (they originate inside the cluster at apply time).

output "quickbooks_desktop_qbwc_url" {
  value       = local.qbd == 1 ? google_cloud_run_v2_service.depot_qbwc[0].uri : null
  description = "The Web Connector service's URL: the AppURL in the .QWC file. Null unless quickbooks_desktop_enabled."
}

output "quickbooks_desktop_read_api_url" {
  value       = local.qbd == 1 ? google_cloud_run_v2_service.depot_read_api[0].uri : null
  description = "The read API's URL: the base_url of the ingestion runtime's QuickBooks Desktop connection. Null unless quickbooks_desktop_enabled."
}

output "intake_bucket" {
  value       = google_storage_bucket.intake.name
  description = "The intake bucket: every file sent to IgniteIQ lands and stays here. Empty until intake is turned on."
}

output "intake_worker_service_account" {
  value       = google_service_account.intake_worker.email
  description = "The intake worker's identity. Nothing runs as it until intake is turned on."
}

output "intake_drop_service_account" {
  value       = google_service_account.intake_drop.email
  description = "The write-only drop identity: it can add files under intake/drop/ and nothing else. It has no key until intake is turned on."
}

output "intake_signatures_mirror" {
  value       = local.intake_signatures_mirror
  description = "Where the malware scanner's signatures are kept, as bucket/folder. Empty until intake is turned on."
}

output "intake_scanner_service_account" {
  value       = google_service_account.intake_scanner.email
  description = "The malware scanner's identity: it can read its signatures and nothing else."
}

output "intake_signatures_service_account" {
  value       = google_service_account.intake_signatures.email
  description = "The signature refresh's identity: it can write the scanner's signatures and nothing else."
}

# Null until intake_store is on.
output "intake_store_connection_name" {
  value       = one(google_sql_database_instance.intake_store[*].connection_name)
  description = "Intake's store, as project:region:instance. Null until intake_store is on."
}

output "intake_store_private_ip" {
  value       = one(google_sql_database_instance.intake_store[*].private_ip_address)
  description = "The store's private IP address, reachable only from this project's network, over TLS. Null until intake_store is on."
}

output "intake_store_database" {
  value       = one(google_sql_database.intake_store[*].name)
  description = "The worker's database on the store. Null until intake_store is on."
}

output "intake_store_user" {
  value       = one(google_sql_user.intake_worker[*].name)
  description = "The worker's database user: an ordinary user that owns nothing, so row-level security applies to it. It signs in with IAM database authentication and has no password. Null until intake_store is on."
}

output "intake_migrate_service_account" {
  value       = one(google_service_account.intake_migrate[*].email)
  description = "The identity intake's migrations Job runs as: it owns the schema on the store. Null until intake_store is on."
}

output "intake_store_migrate_user" {
  value       = one(google_sql_user.intake_migrate[*].name)
  description = "The migrations' database user, in cloudsqlsuperuser. It signs in with IAM database authentication and has no password. Null until intake_store is on."
}
