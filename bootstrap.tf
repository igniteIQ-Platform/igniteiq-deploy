# ── Imperative sequence (the steps Terraform can't model declaratively) ──────
# Three ordered local-execs. Everything above is declarative GCP infra; these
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

# ── 3. Intake's registration (ENG-1407) ──────────────────────────────────────
# Reports what intake.tf created, and intake_store.tf once intake_store is on, so that IgniteIQ
# knows whether intake can be turned on here. Names and identifiers only. It installs nothing:
# the release and every secret value wait until IgniteIQ turns intake on.
#
# Its own step, not part of Depot's bootstrap, because the two wait on different things. The report
# has to wait for the store and its grants, or "registered" would not mean usable; Depot's bootstrap
# deliberately does not wait for the store, so that a store that fails to create cannot hold Depot
# back. Its failure rule differs too (scripts/intake_register.sh).
#
# It runs after Depot's bootstrap, and whenever that runs (replace_triggered_by), which also repairs
# a report that did not get through. Turning intake_store on runs both: Depot's bootstrap for the
# operator's rights, then this, once. With an expired provisioning token, Depot's bootstrap does its
# work and then fails at its own registration, so this does not run; applying again with a fresh
# token runs both again.
locals {
  intake_report = {
    orgId  = var.igniteiq_org_id
    engine = "INTAKE"
    intake = {
      bucket                = google_storage_bucket.intake.name
      subscription          = google_pubsub_subscription.intake_arrivals_worker.id
      workerServiceAccount  = google_service_account.intake_worker.email
      workerImageRepository = "${var.region}-docker.pkg.dev/${var.project_id}/${local.connector_repo}/intake-worker"
      signatures = {
        mirrorPath            = local.intake_signatures_mirror
        scannerServiceAccount = google_service_account.intake_scanner.email
        refreshServiceAccount = google_service_account.intake_signatures.email
      }
      store = one([for instance in google_sql_database_instance.intake_store : {
        connectionName        = instance.connection_name
        database              = google_sql_database.intake_store[0].name
        workerUser            = google_sql_user.intake_worker[0].name
        migrateUser           = google_sql_user.intake_migrate[0].name
        migrateServiceAccount = google_service_account.intake_migrate[0].email
      }])
    }
  }
}

resource "null_resource" "intake_registration" {
  triggers = {
    report = jsonencode(local.intake_report)
  }

  lifecycle {
    replace_triggered_by = [null_resource.depot_v2_bootstrap]
  }

  provisioner "local-exec" {
    command     = "${path.module}/scripts/intake_register.sh"
    interpreter = ["bash", "-c"]
    environment = {
      CALLBACK_BASE_URL = var.callback_base_url
      TFVARS_FILE       = "${path.module}/terraform.tfvars"
      INTAKE_REPORT     = jsonencode(local.intake_report)
      STORE_ON          = tostring(local.intake_store)
    }
  }

  # "Registered" has to mean usable, so this waits for the grants too, not only for what the report
  # names. After Depot's bootstrap, so a failure here can never come before Depot's registration;
  # replace_triggered_by already orders it so, and the entry says it outright.
  depends_on = [
    null_resource.depot_v2_bootstrap,
    google_storage_notification.intake_arrivals,
    google_service_account_iam_member.intake_worker_wi,
    google_service_account_iam_member.intake_worker_signer,
    google_storage_bucket_iam_member.intake_worker_objects,
    google_pubsub_subscription_iam_member.intake_worker_subscriber,
    google_project_iam_member.intake_worker_dlp_user,
    google_project_iam_member.intake_worker_aiplatform_user,
    google_project_iam_member.intake_worker_documentai_user,
    google_secret_manager_secret_iam_member.intake_api_worker_reader,
    google_storage_bucket_iam_member.intake_scanner_reader,
    google_storage_bucket_iam_member.intake_signatures_writer,
    google_service_account_iam_member.intake_scanner_wi,
    google_service_account_iam_member.intake_signatures_wi,
    google_service_account_iam_member.intake_migrate_wi,
    null_resource.intake_store_migrate_roles,
    google_project_iam_member.intake_worker_store_user,
    google_project_iam_member.intake_worker_store_client,
    google_project_iam_member.intake_migrate_store_user,
    google_project_iam_member.intake_migrate_store_client,
  ]
}
