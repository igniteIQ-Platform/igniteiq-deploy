# ── Customer inputs (IgniteIQ fills terraform.tfvars) ────────────────────────────

variable "project_id" {
  type        = string
  description = "The customer's GCP project ID — where the entire Depot stack is provisioned."
}

variable "region" {
  type        = string
  default     = "us-central1"
  description = "GCP region for all regional resources."
}

variable "slug" {
  type        = string
  description = "Short lowercase tenant identifier (matches the Studio subdomain). Used to name secrets and resources."
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,38}$", var.slug))
    error_message = "slug must be lowercase alphanumeric/hyphen, starting with a letter."
  }
}

# VESTIGIAL — declared for compatibility, consumed by nothing in this module.
#
# 🔴 It is NOT known at apply time and must not be presented as a required input.
# The ServiceTitan tenant id is a required ServiceTitan *credential*, so it only
# becomes known when the customer connects ServiceTitan in Studio — which happens
# AFTER this deploy completes. The platform captures it at that point onto the
# org's default division, and that division row is what the query engine's tenant
# registry and the transform layer's `servicetitan_tenant_id` var actually read.
#
# Leaving this variable required meant a greenfield deploy appeared blocked on an
# input that cannot exist yet. Defaulted to empty so it never gates an apply;
# grep shows no other reference in this module, so a real value changes nothing.
# Safe to delete outright once no caller passes it.
variable "servicetitan_tenant_id" {
  type        = string
  default     = ""
  description = "Deprecated/unused. The ServiceTitan tenant id is captured when the customer connects ServiceTitan in Studio, after this deploy. Do not treat as a prerequisite."
}

variable "igniteiq_org_id" {
  type        = string
  description = "The IgniteIQ organization ID this deployment belongs to (used by the completion callbacks)."
}

variable "provisioning_token" {
  type        = string
  sensitive   = true
  description = "Short-lived, single-use, org-scoped token minted by the IgniteIQ Platform. The only credential in tfvars; authorizes the two completion callbacks and grants nothing else. The bootstrap scripts read it straight from terraform.tfvars (scripts/provisioning_token.sh), not through Terraform, so keep this declaration even where no resource references it."
}

# ── IgniteIQ endpoints + identities (IgniteIQ supplies; sane defaults) ───────

variable "callback_base_url" {
  type = string
  # IgniteIQ supplies the real value per tenant; this default is the public entry point
  # a customer would use. Paired with ONBOARDING_CALLBACK_BASE in igniteiq-platform,
  # which IS tracked there as a real tier-scoped violation.
  default     = "https://api.igniteiq.com" # bare-host-ok: customer-facing public endpoint
  description = "IgniteIQ Platform base URL for the connector-push and infra-ready callbacks."
}

# ── IgniteIQ's accounts in this project ──────────────────────────────────────
# 🔑 None of the five below has a default. IgniteIQ supplies them in terraform.tfvars:
# the IgniteIQ Platform's tfvars for the onboarding runner, or the operator for a
# re-apply on a live tenant. Two reasons:
#   1. This repo is public, so it names no IgniteIQ account.
#   2. A default can only be wrong silently. Until 2026-11-30 these defaulted to dev and
#      core accounts, so every project provisioned from this module granted IgniteIQ's
#      dev tier access to customer data. A missing value now fails the plan, loudly.
variable "igniteiq_platform_sa" {
  type        = string
  description = "IgniteIQ Platform runtime SA. Granted WRITE-ONLY secret access (secretVersionAdder) so Studio can vault ServiceTitan credentials into this project, plus BigQuery read. Cannot read secrets back. Required, never defaulted: IgniteIQ supplies it in terraform.tfvars (the IgniteIQ Platform's tfvars for the onboarding runner, or the operator for a re-apply). This repo is public, so it names no IgniteIQ account."
  validation {
    condition     = can(regex("^[a-z0-9-]+@[a-z0-9-]+\\.iam\\.gserviceaccount\\.com$", var.igniteiq_platform_sa))
    error_message = "igniteiq_platform_sa must be an IgniteIQ service account email, supplied in terraform.tfvars."
  }
}

# ⚠️ SETS, not strings. There is one Forge and one Vault per ENVIRONMENT, and
# each is a distinct service account. Typed as a single string the declaration
# can only ever name one of them, so every additional environment has to be
# granted by hand outside this module — which puts a privileged command in the
# hands of whoever owns the project instead of in the apply. The environment
# set belongs in the declaration: adding one is then a value change this module
# carries on its own.
variable "igniteiq_forge_sas" {
  type        = set(string)
  description = "IgniteIQ Forge (transform) SAs. Granted BigQuery transform access on this project. Required, never defaulted: IgniteIQ supplies it in terraform.tfvars (the IgniteIQ Platform's tfvars for the onboarding runner, or the operator for a re-apply). This repo is public, so it names no IgniteIQ account."
  validation {
    condition     = length(var.igniteiq_forge_sas) > 0 && alltrue([for e in var.igniteiq_forge_sas : can(regex("^[a-z0-9-]+@[a-z0-9-]+\\.iam\\.gserviceaccount\\.com$", e))])
    error_message = "igniteiq_forge_sas must hold at least one IgniteIQ service account email, supplied in terraform.tfvars."
  }
}

variable "igniteiq_vault_sas" {
  type        = set(string)
  description = "IgniteIQ Vault (query engine) SAs. Granted read-only BigQuery access to the ontology and armory_monitor datasets. Required, never defaulted: IgniteIQ supplies it in terraform.tfvars (the IgniteIQ Platform's tfvars for the onboarding runner, or the operator for a re-apply). This repo is public, so it names no IgniteIQ account."
  validation {
    condition     = length(var.igniteiq_vault_sas) > 0 && alltrue([for e in var.igniteiq_vault_sas : can(regex("^[a-z0-9-]+@[a-z0-9-]+\\.iam\\.gserviceaccount\\.com$", e))])
    error_message = "igniteiq_vault_sas must hold at least one IgniteIQ service account email, supplied in terraform.tfvars."
  }
}

variable "igniteiq_publisher_sa" {
  type        = string
  description = "IgniteIQ SA that pushes the Depot runtime artifacts (the relay image and Depot v2's charts and operator) into this project's depot-connectors repository (write-only on that repo). See the connector-push callback. Required, never defaulted: IgniteIQ supplies it in terraform.tfvars (the IgniteIQ Platform's tfvars for the onboarding runner, or the operator for a re-apply). This repo is public, so it names no IgniteIQ account."
  validation {
    condition     = can(regex("^[a-z0-9-]+@[a-z0-9-]+\\.iam\\.gserviceaccount\\.com$", var.igniteiq_publisher_sa))
    error_message = "igniteiq_publisher_sa must be an IgniteIQ service account email, supplied in terraform.tfvars."
  }
}

# ── Depot runtime artifacts (IgniteIQ-published, in-project) ─────────────────
# Depot v2's charts, its operator and the relay image are OCI artifacts IgniteIQ publishes
# into THIS project's depot-connectors repository (via the connector-push callback). The
# cluster pulls them from in-project — no public Helm repo, no cross-project pull. Depot v1's
# connector image and chart (connector_image_*, depot_chart_*) were retired with v1 (ENG-1357);
# a tfvars that still sets them only draws an "undeclared variable" warning.

# ── Ingestion runtime: Depot v2, ENG-1021 ────────────────────────────────────────
# Depot v1 (depot_v1_enabled) was retired on 2026-12-03 (ENG-1333, ENG-1355). A tfvars that
# still sets depot_v1_enabled or workload_k8s_sa only draws an "undeclared variable" warning.
variable "depot_v2_enabled" {
  type        = bool
  default     = true
  description = "Stand up the Depot ingestion runtime (v2, the only runtime since Depot v1 was retired on 2026-12-03, ENG-1355). Must be true: gke.tf refuses a cluster with nothing to run."
}

variable "depot_v2_chart_name" {
  type        = string
  default     = "depot-ingest-v2"
  description = "Depot v2 ingestion chart artifact name inside this project's depot-connectors repository."
}

variable "depot_v2_chart_version" {
  type        = string
  default     = "0.11.0"
  description = "Depot v2 ingestion chart version the bootstrap installs. After install the operator applies the version the IgniteIQ platform holds for this tenant, without an apply. A re-apply never moves the chart back: when the running version is newer than this value, the bootstrap keeps it. Raise this only for a release that needs an apply. This default is the FLOOR a brand-new tenant installs at, so it must not sit on an engine with a known defect: 0.3.0 carried Filament 0.26.0, which writes ServiceTitan money, rate and hour columns as STRING and account objects as JSON (ENG-1223). 0.5.0 carries Filament 0.34.0, where those land as NUMERIC and STRING and match what Depot v1 wrote. 0.8.0 is a release that needs an apply: it is the first chart to run IgniteIQ's worker image from this project's depot-connectors repository, a path only the bootstrap can set; every later worker then arrives as a chart roll. 0.11.0 carries engine 0.60.0 and the refreshed ServiceTitan spec (112 resources). It is the floor because every running tenant is on it, and because an engine older than 0.53.0 silently drops a pipeline's worker resources and pod annotations, so a new tenant on 0.8.0 would run without the protection that keeps a run's pod from being evicted mid-run."
}

variable "depot_v2_engine_image_repo" {
  type        = string
  default     = ""
  description = "Registry path holding depot-v2-server and depot-v2-control-plane, to pull them from instead of their public registry. Empty (the default) uses the chart's own image paths. Set only where those images have been mirrored; nothing publishes them into depot-connectors. Not the worker: from chart 0.8.0 IgniteIQ copies its own worker into depot-connectors and the bootstrap points the chart there."
}

variable "depot_operator_chart_name" {
  type        = string
  default     = "depot-operator"
  description = "Depot operator chart artifact name inside this project's depot-connectors repository."
}

variable "depot_operator_chart_version" {
  type        = string
  default     = "0.2.0"
  description = "Depot operator chart version to install beside Depot v2. Empty installs no operator: the engine runs, and nothing in this project can change its version until one is set. 0.2.0 is the first that can manage intake: with intake_store on it gives the operator rights in intake's namespace, and with intake_store off it gives it none. Never go below 0.2.0 with intake_store on: 0.1.0 takes those rights away and leaves a running intake unmanaged."
}

variable "depot_operator_image_digest" {
  type        = string
  default     = "sha256:3f00470d67b8c9171b6824a2cbc149245f0d74c38494dd31afa12a3af5dd9cbe"
  description = "sha256 digest of the operator image in this project's depot-connectors repository, pinned so the running operator is exactly the one IgniteIQ published. Required when depot_operator_chart_version is set."
}

# ── Sizing (sensible defaults; overridable) ──────────────────────────────────

variable "sql_tier" {
  type        = string
  default     = "db-custom-1-3840"
  description = "Cloud SQL machine tier for the Depot config database."
}

variable "igniteiq_auditor_sa" {
  type        = string
  description = "IgniteIQ read-only posture auditor. Granted a project-level custom role that can read IAM bindings, org-policy settings and secret NAMES — and cannot read this project's data, cannot read secret payloads, and cannot modify anything (ENG-433). Deliberately a separate identity from every other grant here so that claim stays true. Required, never defaulted: IgniteIQ supplies it in terraform.tfvars (the IgniteIQ Platform's tfvars for the onboarding runner, or the operator for a re-apply). This repo is public, so it names no IgniteIQ account."
  validation {
    condition     = can(regex("^[a-z0-9-]+@[a-z0-9-]+\\.iam\\.gserviceaccount\\.com$", var.igniteiq_auditor_sa))
    error_message = "igniteiq_auditor_sa must be an IgniteIQ service account email, supplied in terraform.tfvars."
  }
}

# ── Generated-password shape ─────────────────────────────────────────────────
# 🔴 THESE EXIST FOR IMPORTS, NOT FOR PREFERENCE. `length` and `special` are force-new on
# random_password, so a tenant whose live secret was generated with a different shape plans
# as a REPLACEMENT -- which rotates the password on a running database, or writes a secret
# version nothing has read.
#
# Measured 2026-10-22 on the first tenant imported rather than built: both its SQL root
# password and its relay secret had been made by hand, longer than the defaults and WITH
# specials (the defaults are special = false). Overriding these two in that tenant's tfvars took its plan from
# "4 to destroy" to "0 to destroy" without touching the live credentials.
#
# ⚠️ DEFAULTS ARE THE FLEET'S CURRENT SHAPE AND MUST NOT DRIFT TO SUIT ONE TENANT. Several
# tenants had theirs generated to exactly these values; changing a default here would
# propose rotating every one of them on its next apply.
#
# 🔴 A plan that replaces random_password.depot_sql_root is a STOP, not a diff: it changes
# the live root password, nothing reads it back, and deletion_protection now rules out
# recreating the instance to recover.

variable "sql_root_password_length" {
  type        = number
  default     = 24
  description = "Length of the generated Cloud SQL root password. Override only to match a tenant whose secret predates this harness."
}

variable "sql_root_password_special" {
  type        = bool
  default     = false
  description = "Whether the generated Cloud SQL root password may contain special characters. Override only to match an imported tenant."
}

variable "relay_secret_length" {
  type        = number
  default     = 48
  description = "Length of the generated relay shared secret. Override only to match a tenant whose secret predates this harness."
}

variable "relay_secret_special" {
  type        = bool
  default     = false
  description = "Whether the generated relay shared secret may contain special characters. Override only to match an imported tenant."
}

# ── QuickBooks Desktop — off by default (quickbooks_desktop.tf) ─────────────────────────
variable "quickbooks_desktop_enabled" {
  type        = bool
  default     = false
  description = "Stand up the QuickBooks Desktop Web Connector service, the read API that serves its records to the ingestion runtime, the landing bucket and their two secrets. Additive; false creates nothing."
}

variable "quickbooks_desktop_qbwc_image_digest" {
  type        = string
  default     = ""
  description = "sha256 digest of the qbwc image in this project's depot-connectors repository. Required when quickbooks_desktop_enabled is true."
}

variable "quickbooks_desktop_read_api_image_digest" {
  type        = string
  default     = ""
  description = "sha256 digest of the read-api image in this project's depot-connectors repository. Required when quickbooks_desktop_enabled is true."
}

variable "quickbooks_desktop_username" {
  type        = string
  default     = "igniteiq-sync"
  description = "The user name the .QWC file sends to the Web Connector service. Not a secret; the password is generated into Secret Manager."
}

variable "quickbooks_desktop_timezone" {
  type        = string
  default     = "America/Chicago"
  description = "IANA time zone of the server QuickBooks runs on. Run windows are read in it, and QuickBooks' modification times are its wall-clock time."
}

variable "quickbooks_desktop_run_windows" {
  type = list(object({
    start = string
    end   = string
  }))
  default     = []
  description = "When a sync may run, as HH:MM start and end in quickbooks_desktop_timezone. The customer chooses these. Empty (the default) means no sync runs: the service answers the Web Connector with nothing to do."
}

variable "quickbooks_desktop_history_start" {
  type        = string
  default     = ""
  description = "First date (YYYY-MM-DD) of the company file's history, so the General Ledger backfill does not walk empty years. Empty uses the service's default."
}

variable "quickbooks_desktop_qbwc_settings" {
  type        = any
  default     = {}
  description = "Further Web Connector service settings, merged over the ones above (for example request_budget). The service rejects any key it does not know, at start-up."
}

variable "quickbooks_desktop_promoted" {
  type        = list(string)
  default     = []
  description = "The streams the read API serves, and so the only ones the ingestion runtime can load into BigQuery. Everything the Web Connector service lands stays in the bucket whether listed or not. Empty serves nothing."
}

# ── Intake (intake.tf) — idle until IgniteIQ turns intake on for this customer ─────────
variable "intake_upload_origins" {
  type        = list(string)
  default     = null
  description = "The Studio origins (https://host, no path) whose browsers may upload straight into the intake bucket. Unset means this customer's own Studio hosts, derived from slug. An empty list sets no CORS rule, so browser uploads are refused."
  validation {
    condition     = alltrue([for o in(var.intake_upload_origins == null ? [] : var.intake_upload_origins) : can(regex("^https://[a-z0-9.-]+(:[0-9]+)?$", o))])
    error_message = "intake_upload_origins must be https origins with no path, such as https://studio.example.com."
  }
}

# ── Intake's store (intake_store.tf) — on only when IgniteIQ chooses this customer for intake ──
variable "intake_store" {
  type        = bool
  default     = false
  description = "Create intake's own Postgres instance, its database and the intake worker's database user. Off until IgniteIQ chooses this customer to turn intake on. The instance bills from the hour it exists, about $52 a month at the default tier, so turning this on is your consent to that cost. It also gives the Depot operator rights in intake's namespace of the cluster, so the apply that turns it on runs Depot's bootstrap again. Once on, turning it off does not delete the instance or its data: the plan stops with an error instead."
}

variable "intake_store_tier" {
  type        = string
  default     = "db-custom-1-3840"
  description = "Cloud SQL machine tier for intake's store (1 vCPU, 3.75 GB by default). Used only when intake_store is on."
}
