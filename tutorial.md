# Deploy IgniteIQ into your Google Cloud project

This Cloud Shell tutorial provisions the IgniteIQ **Depot** data stack inside
**your own** GCP project. You run every step as yourself — IgniteIQ never
receives your Google credentials.

## Before you start
- Your business has a **Google Cloud Organization** (via Google Workspace or free
  [Cloud Identity](https://cloud.google.com/identity/docs/set-up-cloud-identity-admin)),
  and the target project lives **under that org**. A standalone project owned by a
  personal `@gmail.com` account will not work — Google blocks the admin operations
  this deploy needs. Cloud Identity is free and does not affect your existing email.
- You are an **Owner** (or Editor + Project IAM Admin) of the target project, signed
  in as an **organization account** (e.g. `you@yourcompany.com`, not a personal Gmail).
- **Billing is enabled** on the project.
- If your org enforces **Domain restricted sharing** (`iam.allowedPolicyMemberDomains`),
  allowlist IgniteIQ's customer ID **`C0178jm4f`** on this project (Console → IAM &
  Admin → Organization Policies), or the deploy can't grant IgniteIQ's service
  accounts access. The pre-flight check (Step 2) detects this and tells you.
- The Studio onboarding wizard gave you a **one-time setup code**.

## Step 1 — Fetch your settings
Paste the one-time code the wizard showed you:
```bash
bash scripts/fetch_config.sh <your-code>
```
This securely downloads your `terraform.tfvars` (project ID + a short-lived
provisioning token) over HTTPS. Then confirm it:
```bash
cat terraform.tfvars
```
Check `project_id`. Everything else was filled in by the wizard.

## Step 2 — Pre-flight check
Confirms your project is under a Google Cloud **Organization** and billing is on —
before you spend 15–20 minutes deploying:
```bash
bash scripts/preflight.sh
```
If this fails with "not under a Google Cloud Organization," stop and set up
[Cloud Identity](https://cloud.google.com/identity/docs/set-up-cloud-identity-admin)
first (it's free and doesn't affect your email), then create the project under
that org and re-run signed in as an organization account.

## Step 3 — Prepare Terraform state
```bash
bash scripts/bootstrap_state.sh
```
This creates a small storage bucket in **your** project to hold Terraform state,
then wires it up. (It re-runs the pre-flight check too.)

## Step 4 — Make sure Terraform is installed
Cloud Shell usually includes Terraform, but not always. This checks and installs
it if needed (takes ~30 seconds the first time, instant otherwise):
```bash
bash scripts/ensure_terraform.sh
```

## Step 5 — Initialize
```bash
terraform init
```

## Step 6 — Review
```bash
terraform plan
```
You'll see the resources that will be created in your project.

## Step 7 — Deploy
```bash
terraform apply
```
Type `yes` to confirm. This takes **15–20 minutes** (most of it is the cluster
coming up). When it finishes, return to the IgniteIQ Studio tab — it will detect
completion automatically and walk you through connecting ServiceTitan.

## Later — when IgniteIQ turns on intake for you
Intake ships turned off and costs nothing until then. When IgniteIQ chooses you for it,
first add intake's database. The apply tells IgniteIQ that the database is ready, with a token that
lasts about an hour, so ask IgniteIQ for a new one. Paste it here and press Enter (nothing is shown):
```bash
read -rs PROVISIONING_TOKEN && export PROVISIONING_TOKEN
```
Then add this line to `terraform.tfvars` and run the apply again.
```bash
echo 'intake_store = true' >> terraform.tfvars && terraform apply
```
If it stops at `intake_registration`, the database is made but IgniteIQ was not told. Run
`terraform apply` again, with a new token if the message says it was refused.

It creates one Cloud SQL Postgres instance, which bills about $52 a month from the hour it
exists, and the `intake-migrate` service account that sets up its tables; running this apply
is your consent to that cost. Turning intake off later keeps the
database and its data, and setting `intake_store` back to `false` will not delete it: the
apply stops with an error instead.

Once intake is on, Studio's
drop settings ask you to make the key that S3 tools use to add files to your drop
folders. From this folder in Cloud Shell, run (Studio shows it with your values filled in):
```bash
bash scripts/intake_drop_hmac.sh YOUR_PROJECT_ID YOUR_SLUG
```
It creates the key as yourself and stores it only in your project's Secret Manager, as
`YOUR_SLUG-intake-drop-key`; IgniteIQ never sees it. It prints the command that reads it
back when you set up a drop tool. Running it again does nothing once the key exists.
Tools that sign in with your own Google service account need no key.

## If something fails
Re-run `terraform apply` — it's safe to retry; it continues where it left off.
Still stuck? Copy the error and contact IgniteIQ support.
