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

# The relay URL is produced by the runtime bootstrap and reported to IgniteIQ by the
# infra-ready callback. It is not a Terraform output.

output "quickbooks_desktop_qbwc_url" {
  value       = local.qbd == 1 ? google_cloud_run_v2_service.depot_qbwc[0].uri : null
  description = "The Web Connector service's URL: the AppURL in the .QWC file. Null unless quickbooks_desktop_enabled."
}

output "quickbooks_desktop_read_api_url" {
  value       = local.qbd == 1 ? google_cloud_run_v2_service.depot_read_api[0].uri : null
  description = "The read API's URL: the base_url of the ingestion runtime's QuickBooks Desktop connection. Null unless quickbooks_desktop_enabled."
}
