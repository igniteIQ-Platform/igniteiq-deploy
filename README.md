# igniteiq-deploy

Customer-run Terraform that provisions an IgniteIQ **Depot** ingestion stack
inside the customer's **own** GCP project. Launched from the IgniteIQ Studio
onboarding wizard via "Deploy to Google Cloud" (Cloud Shell). The customer runs
it as themselves — **IgniteIQ never receives their credentials** and holds only
the write-only + data-plane grants this module creates, all visible in their own
IAM.

Design: `igniteiq-docs/docs/engineering/self-serve-onboarding.md`. Runbook this
transcribes: `igniteiq-docs/docs/runbooks/depot-gke-deployment.md`.
Tracked as **ENG-252** (self-serve onboarding project).

## What it provisions (all in the customer project)
- Depot ingestion cluster (GKE Autopilot) + `depot-sa` + Workload Identity
- Depot config database (Cloud SQL Postgres, private IP) — preserves cursor state
- `depot-connectors` Artifact Registry repo (IgniteIQ pushes the pinned image in)
- BigQuery datasets: `depot_raw`, `depot_internal`, `forge_staging`, `forge_intermediate`, `ontology`, `armory_monitor`
- ServiceTitan credential **secret shells** (values written later, self-serve, in Studio)
- IgniteIQ's standing access to your project:
  - `forge-runner` (transform): BigQuery `dataEditor` and `jobUser` on the **project**, so it can read and change every dataset in it. Project-wide because the transform creates datasets as it runs, which a dataset-scoped grant cannot do.
  - `vault-sa` (query): read-only on the `ontology` and `armory_monitor` datasets, plus permission to run query jobs in the project.
  - The IgniteIQ Platform (Studio's data explorer): read-only BigQuery on the **project**, and the write-only secret path below, which is also project-wide.
  - The publisher: write access to the `depot-connectors` repository, and nothing else.
  - A posture auditor: reads IAM bindings, org-policy settings and the names of secrets, service accounts and enabled APIs. Never data or secret values.
- Write-only secret path for Studio credential vaulting (`secretVersionAdder`)
- Depot ingestion runtime + connector registration + BigQuery destination + relay
- Two completion callbacks to IgniteIQ (connector-push pre-flight, infra-ready)

## Nomenclature
This is a **customer-facing** artifact: everything you configure and every
resource that lands in your project is Depot/Forge/Vault-branded — no vendor
names in the variables, the commands, the tfvars, or the GCP console. The one
exception is a handful of **cluster-internal, kubectl-only names** inside
`scripts/depot_bootstrap.sh` (the ingestion runtime's workload service account
`airbyte-admin` and the chart-generated `airbyte-auth-secrets`) — these are
fixed by the upstream chart and never surface in anything you set or see in the
console. See the "boundary P" note in the design doc.

## Prerequisites (IgniteIQ-hosted — referenced by the module/callbacks)
> IgniteIQ-side artifacts the module + callbacks rely on. Nothing for you to set up.
- **Depot ingestion runtime** (connector image, Helm chart, and relay image) is
  delivered as **in-project OCI artifacts**: the `connector-push` callback copies
  all three into your own `depot-connectors` repo (nothing pulled from a public
  registry). The bootstrap installs the chart via `oci://<project>/depot-connectors/depot-ingest`.
- **IgniteIQ's connector-publisher account** (`igniteiq_publisher_sa` in terraform.tfvars), which the connector-push callback uses
  to write those artifacts into your `depot-connectors` repo (write-only).
- Platform callbacks `POST /api/onboarding/connector-push` and
  `POST /api/onboarding/infra-ready`, then `onboarding-finalize` (ENG-259 / 254 / 255).

## Status
`terraform validate` clean and **applied end-to-end on a real project** — the
full chain (module → connector-push → GKE + Cloud SQL bootstrap → infra-ready)
passed in the ENG-258 sandbox validation (2026-07-13). The three ordering traps
(PSA→SQL, WI-binding→cluster, auth-off→register→auth-on) are handled.

## Launch it (normally the Studio wizard drives this)
The wizard shows a **"Deploy to Google Cloud"** button — a Cloud Shell deep link
that clones this repo in the customer's account and opens the tutorial:
```
https://shell.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/igniteIQ-Platform/igniteiq-deploy&cloudshell_tutorial=tutorial.md
```
The tutorial is one command, which is also the manual path:
```bash
bash scripts/deploy.sh <one-time-code>   # settings → checks → state bucket → init → apply, ~15–20 min
bash scripts/deploy.sh                   # re-run after a failure, safe to repeat
# → connector-push + infra-ready callbacks fire → Studio detects completion
```
It runs these in order, and each still works by itself (from a clone with
`terraform.tfvars` in place):
```bash
bash scripts/bootstrap_state.sh    # pre-flight checks, then the customer-owned state bucket (D3)
bash scripts/ensure_terraform.sh   # install Terraform if Cloud Shell lacks it
terraform init -backend-config="bucket=<project>-igniteiq-tfstate"
terraform apply
```

### Ingestion runtimes — `depot_v1_enabled`, `depot_v2_enabled`

| Shape | `depot_v1_enabled` | `depot_v2_enabled` | Use |
|---|---|---|---|
| v1 only | `true` (default) | `false` (default) | every existing deployment |
| both | `true` | `true` | Depot v2 installed beside the running Depot |
| v2 only | `false` | `true` | a new project that runs Depot v2 alone |

With both on, the v2 bootstrap points the existing relay at Depot v2 and registers it;
the running Depot keeps serving until IgniteIQ switches the tenant over. With v2 only,
nothing of the first-generation runtime is installed, the v2 bootstrap deploys the relay,
and the tenant is registered on Depot v2 directly. Turning `depot_v1_enabled` off where
it is already installed is **not** a supported teardown.

### Deploy mode — `IGNITEIQ_DEPLOY_MODE`

`preflight.sh` (and `bootstrap_state.sh` and `deploy.sh`, which run it) takes
`IGNITEIQ_DEPLOY_MODE=self-serve` (default) or `white-glove`.

The **organization** check is self-serve-only, because what it really tests is the
**caller's** identity, not the project's parent: the failure it prevents is
`Regional Access Boundary ... 'Gaia id not found for email <user>@gmail.com'`. When the
customer runs the deploy as themselves, a personal-Gmail caller cannot perform admin
writes. When an IgniteIQ operator runs it, the caller is a service account in an
org-backed project whose Gaia id resolves, so an org-less target project deploys fine.

The **billing**, **domain-restricted-sharing**, **default-network** and **access** checks
apply to both modes and are never skipped.

```bash
IGNITEIQ_DEPLOY_MODE=white-glove bash scripts/preflight.sh
IGNITEIQ_DEPLOY_MODE=white-glove bash scripts/deploy.sh --auto-approve
```
