locals {
  # IgniteIQ copies every runtime artifact into this repository (connector-push), and the
  # cluster pulls from it. No public Helm repo, no cross-project pull.
  connector_repo = "depot-connectors"
  repo_url       = "${var.region}-docker.pkg.dev/${var.project_id}/${local.connector_repo}"

  # BigQuery location for every dataset in this project. BigQuery's multi-region is "US",
  # not the compute region, so us-central1 maps across; anything else is taken literally.
  bq_location = var.region == "us-central1" ? "US" : var.region

  # BigQuery datasets the pipeline reads/writes.
  bq_datasets = [
    "depot_raw",      # landed source data
    "depot_internal", # destination working set
    "forge_staging",  # dbt staging
    "forge_intermediate",
    "ontology", # published marts/facts (Vault reads these)
    # dbt/elementary's run log. Forge's first run used to create it, so a Vault grant on it
    # could not be declared and the Data Freshness dataset (meta_pipeline_runs) was denied on
    # every tenant from the 08-25 cutover to 11-16 (ENG-975). Declared here so it exists, and
    # carries its grant, before the first Forge run. Live tenants IMPORT it, never recreate.
    "armory_monitor",
  ]

  labels = {
    managed-by = "igniteiq-deploy"
    tenant     = var.slug
  }

  # ── Depot v2 ──
  v2_namespace       = "depot-v2"
  v2_ksa             = "depot-v2-server" # the chart's ONE Kubernetes ServiceAccount, for every component
  operator           = var.depot_operator_chart_version != "" ? 1 : 0
  operator_namespace = "depot-operator"
  operator_ksa       = "depot-operator" # charts/depot-operator serviceAccount.name
  # connector-push sends the operator group only when this is set.
  operator_chart_name = local.operator == 1 ? var.depot_operator_chart_name : ""
  v2_secret_prefix    = "depot-v2-${var.slug}" # SECRETS_PREFIX: the engine names its secrets <prefix>-<sha256>

  # The engine creates REGIONAL secrets, whose resource name carries a location segment; a
  # condition on the global form alone matches nothing it creates. resource.name carries the
  # project NUMBER, not the id.
  v2_secret_condition = join(" || ", [
    "resource.name.startsWith(\"projects/${data.google_project.this.number}/secrets/${local.v2_secret_prefix}-\")",
    "resource.name.startsWith(\"projects/${data.google_project.this.number}/locations/${var.region}/secrets/${local.v2_secret_prefix}-\")",
  ])

  # Install-time credentials, generated ONCE here and never by a script: the
  # engine creates its admin and sets the IdP password on first boot only, so a
  # regenerated value locks the deployment out.
  # No relay secret here: the tenant's one relay keeps the RELAY_SECRET it already has.
  v2_secrets = ["client-secret", "admin-password", "idp-admin-password", "auth-client-secret"]
}
