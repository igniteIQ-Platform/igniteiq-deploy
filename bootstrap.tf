# The steps Terraform cannot model, as two ordered local-execs.

# 1. Once the depot-connectors repository and the publisher's write grant exist, ask
#    IgniteIQ to copy the runtime artifacts into it, so they are in the project before
#    the cluster needs them.
resource "null_resource" "connector_push" {
  triggers = {
    repo = google_artifact_registry_repository.depot_connectors.id
    tag  = var.connector_image_tag
    # A new chart version or operator digest has to be copied in before the bootstrap
    # re-runs and asks the cluster for it.
    v2_chart         = var.depot_v2_chart_version
    operator_version = var.depot_operator_chart_version
    operator_digest  = var.depot_operator_image_digest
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
      # The v1 connector image and chart are still part of the Platform's connector-push
      # request. Drop them once the Platform no longer expects them.
      IMAGE_NAME             = var.connector_image_name
      IMAGE_TAG              = var.connector_image_tag
      CHART_NAME             = var.depot_chart_name
      CHART_VERSION          = var.depot_chart_version
      V2_CHART_NAME          = var.depot_v2_chart_name
      V2_CHART_VERSION       = var.depot_v2_chart_version
      OPERATOR_CHART_NAME    = local.operator_chart_name
      OPERATOR_CHART_VERSION = var.depot_operator_chart_version
      OPERATOR_IMAGE_DIGEST  = var.depot_operator_image_digest
    }
  }

  depends_on = [
    google_artifact_registry_repository.depot_connectors,
    google_artifact_registry_repository_iam_member.publisher_writer,
  ]
}

# 2. Install Depot v2, create its BigQuery sink, deploy or update the tenant's relay, and
#    register the engine with infra-ready. Re-runs on a chart version change, which is how
#    an upgrade reaches the tenant.
resource "null_resource" "depot_v2_bootstrap" {
  triggers = {
    cluster          = google_container_cluster.depot.id
    chart_version    = var.depot_v2_chart_version
    operator_version = var.depot_operator_chart_version
    operator_digest  = var.depot_operator_image_digest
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
      IMAGE_REPO   = local.repo_url # the operator and worker images
      # The server and control-plane images: empty pulls the chart's defaults from their public registry.
      ENGINE_IMAGE_REPO = var.depot_v2_engine_image_repo
      SQL_PRIVATE_IP    = google_sql_database_instance.depot.private_ip_address
      SQL_ROOT_SECRET   = google_secret_manager_secret.depot_sql_root.secret_id
      SECRET_PREFIX     = local.v2_secret_prefix
      BQ_LOCATION       = local.bq_location # the sink writes into the dataset the Platform names; this is only its location
      CHART_OCI_REF     = "oci://${local.repo_url}/${var.depot_v2_chart_name}"
      CHART_VERSION     = var.depot_v2_chart_version
      # The operator (decision 0045, option C). Empty OPERATOR_CHART_VERSION installs none.
      OPERATOR_NAMESPACE     = local.operator_namespace
      OPERATOR_CHART_OCI_REF = "oci://${local.repo_url}/${var.depot_operator_chart_name}"
      OPERATOR_CHART_VERSION = var.depot_operator_chart_version
      OPERATOR_IMAGE_DIGEST  = var.depot_operator_image_digest
      PLATFORM_URL           = var.callback_base_url # also the audience of the operator's identity token
      # The relay: deployed when missing, updated otherwise.
      RELAY_IMAGE       = "${local.repo_url}/depot-relay:latest"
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
