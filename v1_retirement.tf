# v1 is forgotten, not destroyed: its resources stay in the project for the per-tenant
# decommission (igniteiq-docs depot-filament-deployment.md, section 7.1). Keep this file.
# Without it, a tenant that has not applied it yet would plan to drop db-depot.

removed {
  from = google_sql_database.depot # db-depot
  lifecycle {
    destroy = false
  }
}

removed {
  from = google_secret_manager_secret.st # the ServiceTitan secret shells
  lifecycle {
    destroy = false
  }
}

removed {
  from = google_secret_manager_secret_iam_member.st_depot_reader
  lifecycle {
    destroy = false
  }
}

removed {
  from = google_service_account_iam_member.depot_wi # v1's Workload Identity binding
  lifecycle {
    destroy = false
  }
}

removed {
  from = null_resource.depot_bootstrap
  lifecycle {
    destroy = false
  }
}

# Depot v2 is no longer optional, so its resources lose their count index.
moved {
  from = null_resource.depot_v2_bootstrap[0]
  to   = null_resource.depot_v2_bootstrap
}

moved {
  from = google_service_account_iam_member.depot_v2_wi[0]
  to   = google_service_account_iam_member.depot_v2_wi
}

moved {
  from = google_project_iam_custom_role.depot_v2_secret_creator[0]
  to   = google_project_iam_custom_role.depot_v2_secret_creator
}

moved {
  from = google_project_iam_custom_role.depot_v2_secret_owner[0]
  to   = google_project_iam_custom_role.depot_v2_secret_owner
}

moved {
  from = google_project_iam_member.depot_v2_secret_creator[0]
  to   = google_project_iam_member.depot_v2_secret_creator
}

moved {
  from = google_project_iam_member.depot_v2_secret_owner[0]
  to   = google_project_iam_member.depot_v2_secret_owner
}

moved {
  from = google_secret_manager_secret_iam_member.depot_v2_relay_secret_reader[0]
  to   = google_secret_manager_secret_iam_member.depot_v2_relay_secret_reader
}

moved {
  from = google_secret_manager_secret_iam_member.depot_v2_relay_reader["client-secret"]
  to   = google_secret_manager_secret_iam_member.depot_v2_relay_reader
}
