# igniteiq-deploy

Terraform that provisions an IgniteIQ **Depot** ingestion stack inside the
customer's **own** GCP project. IgniteIQ's onboarding runner applies it, as a
deployer identity the customer grants for the build and that steps down
afterward. **IgniteIQ never receives the customer's credentials** and keeps only
the write-only + data-plane grants this module creates, all visible in their own
IAM.

Design: igniteiq-platform `services/onboarding/CONTRACT.md` and `BUILD.md`.
Runbook this transcribes: `igniteiq-docs/docs/runbooks/depot-gke-deployment.md`.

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
- Intake's storage, events and identities, idle and free until IgniteIQ turns intake on for you (see [Intake](#intake--idle-until-turned-on))
- Two completion callbacks to IgniteIQ (connector-push pre-flight, infra-ready)

## Intake — idle until turned on

Intake keeps every file you send IgniteIQ (a Studio upload, or a file added to a drop folder)
in your own project, and checks, scans and indexes it there. No file content leaves your project
for IgniteIQ. `intake.tf` creates what intake needs, and all of it costs nothing while intake is
off, which it is until IgniteIQ turns it on for you. Until then nothing runs, no secret has a
value and no key exists. The first time it is turned on, IgniteIQ runs one more apply that adds
intake's database, under the same temporary access you grant for any apply, and you run one
command that makes the drop key ([Turning intake on](#turning-intake-on)). After that, turning it
off and on again needs neither.

| Resource | Name | What it is for |
|---|---|---|
| Storage bucket | `<project>-intake` | Where files land and stay. Prefixes under `intake/`: `inbox/` (uploads, deleted after 7 days), `drop/` (drop folders), `blobs/` (accepted files, kept), `quarantine/` (refused files, deleted after 7 days), `extracts/`. Deleted objects are not soft-deleted. Unfinished multipart uploads are cleared after a day. CORS allows a browser form `POST` from your own Studio hosts (`intake_upload_origins` overrides them) and exposes `ETag` and `x-goog-generation` to them |
| Bucket notifications | on `intake/inbox/` and `intake/drop/` | Announce each new file on the arrival topic |
| Pub/Sub topic | `intake-arrivals` | Arrival events. Keeps no messages of its own |
| Pub/Sub subscription | `intake-arrivals-worker` | The worker's queue of arrivals. Never expires. Retries with backoff; after 10 failed deliveries an arrival moves to `intake-arrivals-dead` |
| Pub/Sub topic and subscription | `intake-arrivals-dead` | Arrivals the worker kept failing on, kept 7 days. The file itself stays in the bucket |
| Grants | Pub/Sub service agent: `pubsub.publisher` on `intake-arrivals-dead`, `pubsub.subscriber` on `intake-arrivals-worker` | Lets Pub/Sub move a failing arrival to the dead-letter topic |
| APIs | Cloud Storage, Pub/Sub, Sensitive Data Protection, Vertex AI, Document AI, IAM Service Account Credentials | Enabled, unused until intake runs. Kept on destroy. The last signs upload policies |
| Service account | `intake-worker` | The worker, from the `intake` namespace of the Depot cluster (Workload Identity). Holds object admin on the intake bucket, subscriber on its subscription, `dlp.user`, `aiplatform.user` and `documentai.apiUser` on the project, and may sign upload links as itself |
| Service account | `intake-drop` | Write-only: may create objects under `intake/drop/` and nothing else. Its key is created when intake is turned on |
| Storage bucket | `<project>-intake-signatures` | The malware scanner's signatures (ClamAV's public database), and no file of yours. Empty until intake is on, then about 115 MB, refreshed every 4 hours. Deleted objects are not soft-deleted |
| Service account | `intake-scanner` | The malware scanner, from the `intake` namespace of the Depot cluster (Workload Identity). May read the signatures bucket and nothing else: it cannot reach the bucket your files are in. The worker sends it each file to scan |
| Service account | `intake-signatures` | The scheduled job that fetches new signatures from ClamAV's servers (`database.clamav.net`), from the same namespace. May write the signatures bucket and nothing else |
| Secret, no versions | `<slug>-intake-api-secret` | What IgniteIQ presents to the worker. IgniteIQ adds the value when intake is turned on, through the write-only secret path, and cannot read it back |
| Secret, no versions | `<slug>-intake-drop-key` | The drop identity's HMAC key, for S3 tools. `scripts/intake_drop_hmac.sh` creates it and writes it here when intake is turned on, running as you. Only you read it: nothing of IgniteIQ's can read it or create HMAC keys |
| Grant | GCS service agent: `pubsub.publisher` on `intake-arrivals` | Lets the bucket publish its notifications |

**What IgniteIQ is told.** At the end of an apply that changed it, `scripts/intake_register.sh` sends
IgniteIQ the names it needs to run intake here: the bucket, the arrival subscription, the worker's
service account and where its image goes, where the scanner's signatures are kept and the two service
accounts that use them and, once the store below exists, the store's connection name, its database,
and the two users and the migrations' service account. No secret, no file and no
access is in it. It uses the same short-lived token as the rest of the setup and installs nothing.
Whenever Depot's bootstrap runs, the report is sent again. While the store is off, a report that does
not get through is only a warning. With the store on it stops the apply, after everything else is
done, so that running it again reports again.

### Intake's store — only with `intake_store = true`

Intake's database, which bills from the hour it exists, is not created by the table above.
`intake_store.tf` creates it only when `intake_store` is set to `true` in `terraform.tfvars`,
which IgniteIQ asks for when it chooses you to turn intake on. Agreeing to that apply is your
consent to the cost: about $52 a month at the default tier.

| Resource | Name | What it is for |
|---|---|---|
| Cloud SQL instance | `intake-sql` | Postgres 15 (`intake_store_tier`, `db-custom-1-3840` by default), zonal, 10 GiB SSD that grows as needed. Private IP only, on the network `depot-sql` uses; every connection must use TLS. Daily backups kept 30 times, and point-in-time recovery over 7 days. Deletion protection on, in Cloud SQL as well as in Terraform. IAM database authentication on |
| Database | `intake` | The worker's catalog, labels and vectors. Its extension (pgvector), tables, roles and row-level security are created by intake's own migrations, not by Terraform |
| Service account | `intake-migrate` | The identity of intake's migrations Job, from the `intake` namespace of the Depot cluster (Workload Identity, Kubernetes service account `intake-migrate`). Exists only with the store |
| Database user | `intake-migrate@<project>.iam` | The migrations' user, signing in with IAM database authentication: a short-lived token, never a password. The apply adds it to `cloudsqlsuperuser`, the Cloud SQL role that may create extensions, through `gcloud sql users assign-roles`. It creates pgvector and owns every table |
| Database user | `intake-worker@<project>.iam` | The worker's user, also IAM database authentication. An ordinary user: it owns nothing, the migrations grant it the table privileges it needs, and row-level security applies to it |
| Kubernetes namespace | `intake`, in the Depot cluster | Where intake runs. Empty until IgniteIQ turns intake on. Stays if the Depot operator is ever removed |
| Kubernetes Role and binding | `depot-operator`, in the `intake` namespace | What the Depot operator needs to install, upgrade and remove intake there, and nothing outside it. The operator cannot widen this itself; only an apply can |
| Grants | `intake-migrate` and `intake-worker`: `cloudsql.instanceUser` and `cloudsql.client` each, conditioned on `intake-sql` | Let each sign in to and connect to this instance, and no other |

Once on, setting `intake_store` back to `false` does not delete the instance or its data: the plan
stops with an error, because the instance and its database refuse destruction. Turning intake
off is IgniteIQ's switch and needs no apply. Deleting the store is a separate, deliberate act. Have
IgniteIQ turn intake off first: an apply without `intake_store` takes away the operator's rights in
the `intake` namespace, and an intake still running there would keep running with nothing to manage it.

The apply that turns `intake_store` on also runs Depot's bootstrap again, because that is what gives
the operator its rights. Depot stays on its version and settings and its pods are not restarted. The
operator restarts, and the relay gets a new revision of the image it already runs. Then the store is
reported to IgniteIQ.

That apply needs a fresh provisioning token. With an expired one, Depot's bootstrap does all of the
above and then stops at its own registration, so the apply fails before the store is reported. The
store and everything else stay as they are; applying again with a fresh token runs the bootstrap and
the report again.

`check_provision_parity.py --intake-store` checks both identities' store grants on a tenant that
has it on; without the flag it expects none.

### Turning intake on

The first time intake is turned on for you, you run one command yourself. It creates the drop
folder's key and stores it in your own Secret Manager, in `<slug>-intake-drop-key`. You run it,
not IgniteIQ, so the key never passes through IgniteIQ: nothing of ours can create such a key or
read it.

Run it after IgniteIQ tells you intake's apply is done. Use any shell with `gcloud` signed in as an
account that may create HMAC keys and add secret versions in your project, such as a project Owner;
Cloud Shell in the Google Cloud console works. From a copy of this repository:

```bash
bash scripts/intake_drop_hmac.sh <project_id> <slug>
```

`<project_id>` is your project's ID and `<slug>` is your IgniteIQ workspace name, the first part of
your Studio address. When it works, the last lines read:

```
[intake-drop-hmac] stored HMAC key <access id> for intake-drop@<project_id>.iam.gserviceaccount.com in <slug>-intake-drop-key
[intake-drop-hmac] to give it to an S3 tool, read it with:
  gcloud secrets versions access latest --secret=<slug>-intake-drop-key --project=<project_id>
```

It is safe to run again: once the secret holds a key, it says so and changes nothing. It stops
without making a key if intake's apply has not run yet, or if the drop identity already has a key
whose secret was lost; its message says what to do. Then tell IgniteIQ, and we turn intake on.

## Nomenclature
This is a **customer-facing** artifact: everything you configure and every
resource that lands in your project is Depot/Forge/Vault-branded — no vendor
names in the variables, the commands, the tfvars, or the GCP console. (The first-generation runtime's
bootstrap, which carried a few cluster-internal upstream names, was retired on 2026-12-03.)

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

## How it is applied
IgniteIQ's onboarding runner applies this module unattended, as the deployer, with a
`terraform.tfvars` it fetches from the IgniteIQ Platform (igniteiq-platform
`services/onboarding/BUILD.md`). The state bucket already exists by then: the
onboarding service creates it, versioned, in the customer's project.

Unattended (a runner, as the deployer):
```bash
terraform init -input=false -backend-config="bucket=<project_id>-igniteiq-tfstate"
terraform plan -input=false -out=/tmp/plan
bash scripts/check_plan.sh /tmp/plan   # fails if the plan deletes or replaces anything
terraform apply -input=false /tmp/plan
```
`-input=false` makes a missing variable, such as one of IgniteIQ's five account names,
fail at once instead of waiting for someone to type it. Keep the saved plan outside the
repo: it holds generated passwords.

### Ingestion runtime — `depot_v2_enabled`

Depot v2 is the only ingestion runtime; `depot_v2_enabled` defaults to `true` and must stay on.
The first-generation runtime (`depot_v1_enabled`) was retired from every deployment on
2026-12-03. A `terraform.tfvars` that still sets `depot_v1_enabled` or `workload_k8s_sa` only
draws an "undeclared variable" warning. On a new project the v2 bootstrap deploys the relay;
on an existing one it updates the relay already there and keeps its secret.

The apply ends with the connector-push and infra-ready callbacks; IgniteIQ then finishes
the build, and the customer connects ServiceTitan in Studio.
