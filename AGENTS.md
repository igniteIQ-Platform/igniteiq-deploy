# igniteiq-deploy — Agent Notes

> `CLAUDE.md` in this repo is a symlink to this file. Checked in — shared with cloud sessions, CI agents, and teammates.

## ⚠️ Read first: you may not be alone in this checkout

This repo is often cloned beside its siblings, and several agent sessions may run against them at
once, so the checkout you find may not be yours. This has gone wrong twice — a commit pushed onto
another session's branch, and a foreign uncommitted change carried for a working day — and **both
times it looked like success.**

**Prefer your own worktree** if you are writing code. In a shared checkout: **stage explicit
paths, never `git add -A`**, and **verify a push by reading `origin/<branch>`, never the local
log.** IgniteIQ staff: run the shared-checkout isolation check before you commit; it ships in our
internal docs repo.

Worktrees live at `.claude/worktrees/<name>` inside the repo and are gitignored.

## Overview

Terraform provisioning an IgniteIQ **Depot** ingestion stack inside the **customer's own** GCP project. IgniteIQ's onboarding runner applies it unattended, as a deployer identity the customer grants for the build and that steps down afterward (igniteiq-platform `services/onboarding/BUILD.md`). **IgniteIQ never receives the customer's credentials** and keeps only the write-only and data-plane grants this module creates, visible in their own IAM.

Design: igniteiq-platform `services/onboarding/CONTRACT.md` and `BUILD.md`; the runbook it transcribes: `igniteiq-docs` `docs/runbooks/depot-gke-deployment.md`. The Cloud Shell path that once launched it is retired.

## ⚠️ Read first: three things that make this repo unlike the others

**1. This repo is PUBLIC — deliberately, for now.** Org policy is that no IgniteIQ repo is public; this is the one exception. It was public so a customer's Cloud Shell could clone it; that path is retired, but the onboarding runner's image still clones it without a credential. Making it private first needs that clone to carry one. Do not change the visibility on its own.

Everything committed here is world-readable and permanent. No customer identifiers, project ids, SA emails, internal hostnames or quoted internal decisions. Check every commit against that; `parity-exceptions.json` already carries more than it should — ENG-589, and see Housekeeping.

**2. The default branch is `master`, not `main`.** Anything assuming `main` silently targets nothing here.

**3. It runs in someone else's project.** You cannot reproduce a customer failure locally, and access to the project is temporary and granted by the customer. The runner's toolchain (a Linux image) is not your laptop's — see the portability trap.

## Layout

Flat Terraform at the root — `network.tf`, `cloudsql.tf`, `gke.tf`, `iam.tf`, `secrets.tf`, `bigquery.tf`, `artifactregistry.tf`, `bootstrap.tf`. Imperative steps in `scripts/`, run from the Terraform or by the runner.

## Common commands

```bash
# What the runner does (terraform.tfvars comes from the platform API):
terraform init -input=false -backend-config="bucket=<project_id>-igniteiq-tfstate"
terraform plan -input=false -out=/tmp/plan
bash scripts/check_plan.sh /tmp/plan   # fails if the plan deletes or replaces anything
terraform apply -input=false /tmp/plan # ~15-20 min
python3 tests/test_operator_intake.py  # real applies, mocked provider, no cloud
python3 tests/test_intake_registration.py  # the same, for intake's report to IgniteIQ
python3 tests/test_intake_signatures.py  # the same, for what the malware scanner may reach
python3 scripts/check_provision_parity.py --self-test
python3 scripts/check_provision_parity.py --project <proj> --slug <slug> --tfvars <path>
```

## 🔴 The three ordering traps

All three are encoded in `depends_on` or script sequence, surfaced in the ENG-258 sandbox apply. If you refactor, preserve them — each fails without naming its cause.

1. **PSA range + peering before the SQL instance**, or the instance never gets a private IP. `network.tf` states it; the `depends_on` is on the instance in `cloudsql.tf`.
2. **Workload Identity binding after the cluster.** The `<project>.svc.id.goog` pool that `local.wi_member` references does not exist until a WI-enabled cluster does. `iam.tf` `depot_wi` depends on `google_container_cluster.depot`.
3. **Auth off → register the connector → auth on.** The chart installs with auth disabled, the connector is registered over a port-forward, then auth comes on for the relay. Reordering leaves an unregistered connector or unreachable relay.

## The Depot operator's pin and its rights

`depot_operator_chart_version` and `depot_operator_image_digest` move together, and both must be published before they are pinned here. Changing either, or `intake_store`, re-runs `depot_v2_bootstrap`: Depot stays on its running version and values, and the operator and the relay are each replaced.

- **`intake_store` is what gives the operator rights in the `intake` namespace** (chart 0.2.0 and later). The operator cannot widen its own Role, so only an apply can.
- 🔴 **An apply with chart 0.1.0, or without `intake_store`, takes those rights away and leaves a running intake unmanaged.** The store's `prevent_destroy` refuses a plan without `intake_store`. Nothing refuses the older chart, so never apply an old checkout to a project with the store on.

## Traps where the tooling lies

- **`backend.tf` names no bucket.** State belongs in the customer's project (D3), so the bucket is passed at init with `-backend-config="bucket=<project_id>-igniteiq-tfstate"`. The onboarding service creates that bucket, versioned, before the first build. CI, and local `validate`, init with `-backend=false`.
- **`\s` is a GNU extension.** `grep -E '^\s*project_id'` once matched nothing on a non-GNU shell, so a since-retired preflight script read an empty project id and reported **"no Organization"** — a confident, wrong diagnosis of the very blocker it existed to catch. Scripts here may run on any shell: assume POSIX, prefer character classes.
- ~~**There is no CI here.**~~ Fixed 2026-08-30: `checks.yml` runs `terraform fmt -check` + `validate` (with `-backend=false`, required — see below), `shellcheck -S error` over `scripts/`, the parity-check self-test, and the bare-hostname rule. `master` is protected: no direct pushes, and a merge needs a code-owner review. Whether the checks are *required* is a repo setting — confirm it there, and read the run either way (SOC 2 CM-05).

## The parity check is the model to copy

`scripts/check_provision_parity.py` (ENG-433) answers "does this project look provisioned?" — read it before writing any other guard here. Two deliberate choices:

- **It compares against the Terraform, not a reference tenant.** A tenant inherits its own mistakes: that is how a grant wider than this module declares propagated, copied from a "known-good" tenant. The Terraform is the specification; a tenant is a copy of one.
- **Expectations are parsed from the `.tf` files, not a hand-written list.** Add a `google_project_iam_member` to `iam.tf` and the next run covers it with no edit here. A hand list shares the blind spot of the thing it checks.

It has `--self-test`. Run it before trusting a green result.

## `parity-exceptions.json`

An entry does **not** hide a finding — the check still prints it, marked ACCEPTED with its reason, and only stops it failing the run. Every entry needs a reason, a date and an owner; an exception with no reason is indistinguishable from a bug someone gave up on. Standing rule from Ryan: **additive only, no IAM revokes without approval.**

## Do not

- Don't commit customer identifiers, project ids or SA emails — this repo is public.
- Don't introduce vendor names into anything a customer configures or sees. The only exception is cluster-internal, kubectl-only names fixed by the upstream chart in `depot_bootstrap.sh`.
- Don't commit `terraform.tfvars` (gitignored) or any state file.
- Don't make the runtime pull from a public registry — the connector-push callback copies every runtime OCI artifact (and with Depot v2, its chart and operator) into the customer's own `depot-connectors` repo.
- Don't revoke an IAM binding to satisfy the parity check. Add the correct grant; record the wider one as an exception.

## Housekeeping

- `parity-exceptions.json` publishes six customer project ids, SA emails and quoted internal decisions. A disclosure question, not a style one — raise it rather than adding to it.
