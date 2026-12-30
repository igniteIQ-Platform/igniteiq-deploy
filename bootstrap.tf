# ── Imperative sequence (the steps Terraform can't model declaratively) ──────
# Two ordered local-execs. Everything above is declarative GCP infra; these two
# handle the Depot runtime lifecycle and the completion callbacks. See the
# design doc §5.1 (ordering traps) and §5.7 (connector distribution).

# 1. Connector-push pre-flight (D1/C2). Once the depot-connectors repo + write
#    grant exist, ask IgniteIQ to copy the runtime artifacts into it: the relay image
#    and Depot v2's chart, operator chart and operator image. The bootstrap depends on
#    this, so they are in-project before the cluster ever needs them. (Depot v1's
#    connector image and chart are no longer requested, ENG-1357.)
resource "null_resource" "connector_push" {
  triggers = {
    repo = google_artifact_registry_repository.depot_connectors.id
    # Depot v2 (ENG-1085): a new chart version or operator digest must be copied in before
    # depot_v2_bootstrap re-runs and asks the cluster for it. Empty strings while v2 is off.
    v2_chart         = local.v2_chart_version
    operator_version = local.operator_chart_version
    operator_digest  = local.operator_image_digest
  }

  provisioner "local-exec" {
    command     = "${path.module}/scripts/connector_push.sh"
    interpreter = ["bash", "-c"]
    environment = {
      CALLBACK_BASE_URL = var.callback_base_url
      TFVARS_FILE       = "${path.module}/terraform.tfvars"
      ORG_ID            = var.igniteiq_org_id
      PROJECT_ID        = var.project_id
      REGION            = var.region
      TARGET_REPO       = local.connector_repo
      # Depot v2: the engine chart, the operator chart and the operator image, into the same
      # repo. All empty while depot_v2_enabled is false, and the script then sends none of them,
      # so a tenant without v2 makes the exact request it made before.
      V2_CHART_NAME          = local.v2_chart_name
      V2_CHART_VERSION       = local.v2_chart_version
      OPERATOR_CHART_NAME    = local.operator_chart_name
      OPERATOR_CHART_VERSION = local.operator_chart_version
      OPERATOR_IMAGE_DIGEST  = local.operator_image_digest
    }
  }

  depends_on = [
    google_artifact_registry_repository.depot_connectors,
    google_artifact_registry_repository_iam_member.publisher_writer,
  ]
}


# ── 2. Depot runtime bootstrap (Depot v2, ENG-1021) ──────────────────────────
# Depot v1 and its bootstrap (depot_bootstrap.sh) were retired on 2026-12-03 (ENG-1333,
# ENG-1355); this is the only runtime. Auth is on from the first install, no connector is
# registered and nothing is read back out of the cluster. It creates the BigQuery sink, then
# reaches the tenant's one relay: it UPDATES the relay where it exists (every live tenant,
# keeping its RELAY_SECRET), and deploys it only on a new tenant. Last it registers the
# engine with infra-ready (igniteiq-platform onboarding/infraReady.ts).
# Re-runs on a chart version change, which is how an upgrade reaches the tenant, and when
# intake_store changes, because only this step can give the operator its rights in intake's
# namespace. It does not wait for the store: a store that fails to create must not hold back Depot,
# and the operator runs nothing there until IgniteIQ turns intake on.
resource "null_resource" "depot_v2_bootstrap" {
  count = local.v2
  triggers = {
    cluster          = google_container_cluster.depot.id
    chart_version    = var.depot_v2_chart_version
    operator_version = var.depot_operator_chart_version
    operator_digest  = var.depot_operator_image_digest
    intake_store     = var.intake_store
  }

  provisioner "local-exec" {
    command     = "${path.module}/scripts/depot_v2_bootstrap.sh"
    interpreter = ["bash", "-c"]
    environment = {
      PROJECT_ID   = var.project_id
      REGION       = var.region
      SLUG         = var.slug
      CLUSTER_NAME = google_container_cluster.depot.name
      NAMESPACE    = local.v2_namespace
      DEPOT_SA     = google_service_account.depot.email
      IMAGE_REPO   = "${var.region}-docker.pkg.dev/${var.project_id}/${local.connector_repo}" # the operator and worker images
      # The server and control-plane images: empty pulls the chart's defaults from their public registry.
      ENGINE_IMAGE_REPO = var.depot_v2_engine_image_repo
      SQL_PRIVATE_IP    = google_sql_database_instance.depot.private_ip_address
      SQL_ROOT_SECRET   = google_secret_manager_secret.depot_sql_root.secret_id
      SECRET_PREFIX     = local.v2_secret_prefix
      BQ_LOCATION       = local.bq_location # the sink writes into the dataset the Platform names; this is only its location
      CHART_OCI_REF     = "oci://${var.region}-docker.pkg.dev/${var.project_id}/${local.connector_repo}/${var.depot_v2_chart_name}"
      CHART_VERSION     = var.depot_v2_chart_version
      # The operator (decision 0045, option C). Empty OPERATOR_CHART_VERSION installs none.
      OPERATOR_NAMESPACE     = local.operator_namespace
      OPERATOR_CHART_OCI_REF = "oci://${var.region}-docker.pkg.dev/${var.project_id}/${local.connector_repo}/${var.depot_operator_chart_name}"
      OPERATOR_CHART_VERSION = var.depot_operator_chart_version
      OPERATOR_IMAGE_DIGEST  = var.depot_operator_image_digest
      PLATFORM_URL           = var.callback_base_url # also the audience of the operator's identity token
      INTAKE_ENABLED         = tostring(var.intake_store)
      # The relay: updated when it exists (every live tenant), deployed only on a new tenant (DEPLOY_RELAY=1).
      DEPLOY_RELAY      = tostring(local.v2_only)
      RELAY_IMAGE       = "${var.region}-docker.pkg.dev/${var.project_id}/${local.connector_repo}/depot-relay:latest"
      RELAY_SECRET_NAME = google_secret_manager_secret.relay.secret_id
      # Registration (infra-ready, engine V2).
      CALLBACK_BASE_URL = var.callback_base_url
      TFVARS_FILE       = "${path.module}/terraform.tfvars"
      ORG_ID            = var.igniteiq_org_id
    }
  }

  depends_on = [
    null_resource.connector_push, # the v2 chart, operator chart and operator image are copied there
    google_secret_manager_secret_version.relay,
    google_secret_manager_secret_iam_member.depot_v2_relay_secret_reader,
    google_container_cluster.depot,
    google_service_account_iam_member.depot_v2_wi,
    google_project_iam_member.depot_v2_secret_creator,
    google_project_iam_member.depot_v2_secret_owner,
    google_secret_manager_secret_version.depot_v2,
    google_secret_manager_secret_iam_member.depot_v2_relay_reader,
    google_sql_database.depot_v2,
    google_service_account_iam_member.depot_operator_wi,
    google_artifact_registry_repository_iam_member.depot_operator_chart_reader,
  ]
}
