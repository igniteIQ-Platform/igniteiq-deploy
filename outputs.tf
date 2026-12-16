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
