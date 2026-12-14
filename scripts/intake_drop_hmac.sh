#!/usr/bin/env bash
# Gives the intake drop identity its HMAC key, for S3 tools, and stores it as the first version
# of <slug>-intake-drop-key. Runs as the customer when intake is turned on, never in the rollout
# apply: the secret is returned only once, at creation, and goes straight to Secret Manager,
# never to Terraform state or the terminal.
#
# The worker is deliberately not given Cloud Storage HMAC key admin to do this itself. That role
# is project-wide and cannot be narrowed to one account: it could mint a key for any service
# account in the project and act as it on every bucket that account can reach.
#
# Idempotent: does nothing once the secret holds an enabled version.
# Usage: bash scripts/intake_drop_hmac.sh <project_id> <slug>
set -euo pipefail

PROJECT="${1:?usage: intake_drop_hmac.sh <project_id> <slug>}"
SLUG="${2:?usage: intake_drop_hmac.sh <project_id> <slug>}"
SA="intake-drop@${PROJECT}.iam.gserviceaccount.com"
SECRET="${SLUG}-intake-drop-key"

if ! gcloud secrets describe "${SECRET}" --project="${PROJECT}" --format='value(name)' >/dev/null; then
  echo "[intake-drop-hmac] ${SECRET} does not exist; apply a module version with intake.tf first" >&2
  exit 1
fi

if [[ -n "$(gcloud secrets versions list "${SECRET}" --project="${PROJECT}" --filter='state=ENABLED' --limit=1 --format='value(name)')" ]]; then
  echo "[intake-drop-hmac] ${SECRET} already holds a key; nothing to do"
  exit 0
fi

ORPHANS="$(gcloud storage hmac list --project="${PROJECT}" --service-account="${SA}" --format='value(accessId)')"
if [[ -n "${ORPHANS}" ]]; then
  printf '[intake-drop-hmac] %s has HMAC keys but %s holds none, so their secrets are lost:\n%s\n' "${SA}" "${SECRET}" "${ORPHANS}" >&2
  echo "[intake-drop-hmac] deactivate and delete them (gcloud storage hmac update --deactivate, then delete), then re-run" >&2
  exit 1
fi

read -r ACCESS_ID KEY_SECRET < <(gcloud storage hmac create "${SA}" --project="${PROJECT}" --format='value(metadata.accessId,secret)')
if [[ -z "${ACCESS_ID:-}" || -z "${KEY_SECRET:-}" ]]; then
  echo "[intake-drop-hmac] HMAC key creation returned no key" >&2
  exit 1
fi

if ! printf '{"access_id":"%s","secret":"%s"}' "${ACCESS_ID}" "${KEY_SECRET}" \
  | gcloud secrets versions add "${SECRET}" --project="${PROJECT}" --data-file=- >/dev/null; then
  echo "[intake-drop-hmac] could not store the key; removing it so no unrecorded key is left" >&2
  gcloud storage hmac update "${ACCESS_ID}" --deactivate --project="${PROJECT}" >/dev/null || true
  gcloud storage hmac delete "${ACCESS_ID}" --project="${PROJECT}" --quiet || true
  exit 1
fi
unset KEY_SECRET

echo "[intake-drop-hmac] stored HMAC key ${ACCESS_ID} for ${SA} in ${SECRET}"
