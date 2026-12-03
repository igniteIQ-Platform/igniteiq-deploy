# Depot ingestion cluster — GKE Autopilot. Autopilot auto-sizes pod resources,
# so the ingestion control plane and dynamically-launched connector pods
# schedule with no hand-set requests.

resource "google_container_cluster" "depot" {
  project          = var.project_id
  name             = "depot-cluster"
  location         = var.region
  enable_autopilot = true

  # Workload Identity is on by default under Autopilot; declared for clarity.
  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  # Autopilot's defaults also turn on the CADVISOR, KUBELET and DCGM metrics packages. They are
  # billed to the project as managed Prometheus samples, about $21 a month on a Depot cluster,
  # ~95% of it CADVISOR's per-container counters, and nothing reads them. The free system
  # metrics already cover container CPU, memory and restarts. The kube-state packages stay on
  # (well under $1 a month) so the console's workload charts keep working.
  monitoring_config {
    enable_components = [
      "SYSTEM_COMPONENTS",
      "STORAGE",
      "HPA",
      "POD",
      "DAEMONSET",
      "DEPLOYMENT",
      "STATEFULSET",
      "JOBSET",
    ]

    # Both declared to match what Autopilot runs, so a plan changes only the packages above.
    managed_prometheus {
      enabled = true
    }
    advanced_datapath_observability_config {
      enable_metrics = true
      enable_relay   = false
    }
  }

  # 🔴 R4. The cluster can be rebuilt, but not while a tenant is syncing, and a destroy here
  # takes both engines with it. Protected for the same reason as the database.
  deletion_protection = true

  lifecycle {
    precondition {
      condition     = var.depot_v2_enabled
      error_message = "depot_v2_enabled must be true: Depot v2 is the only ingestion runtime (v1 was retired on 2026-12-03), and a cluster with no runtime has nothing to run."
    }
  }

  depends_on = [google_project_service.enabled]
}
