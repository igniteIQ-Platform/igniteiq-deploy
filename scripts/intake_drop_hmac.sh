#!/usr/bin/env bash
# Gives the intake drop identity its HMAC key, for S3 tools, and stores it as the first version
# of <slug>-intake-drop-key. The customer runs it when intake is turned on (README, "Turning intake on"), never
# the rollout apply: the secret is returned only once, at creation, and goes straight to the
# customer's Secret Manager, never to Terraform state, the terminal or IgniteIQ.
#
# IgniteIQ's worker is deliberately not given Cloud Storage HMAC key admin to do this itself.
# That role is project-wide and cannot be narrowed to one account: it could mint a key for any
# service account in the project and act as it on every bucket that account can reach.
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

remove_key() {
  echo "[intake-drop-hmac] $1; removing key ${ACCESS_ID} so no unrecorded key is left" >&2
  gcloud storage hmac update "${ACCESS_ID}" --deactivate --project="${PROJECT}" >/dev/null || true
  gcloud storage hmac delete "${ACCESS_ID}" --project="${PROJECT}" --quiet || true
  exit 1
}

ACCESS_ID="" KEY_SECRET=""
read -r ACCESS_ID KEY_SECRET < <(gcloud storage hmac create "${SA}" --project="${PROJECT}" --format='value(metadata.accessId,secret)') || true
if [[ -z "${ACCESS_ID}" ]]; then
  echo "[intake-drop-hmac] HMAC key creation returned no key" >&2
  exit 1
fi
[[ -n "${KEY_SECRET}" ]] || remove_key "HMAC key creation returned no secret"

if ! printf '{"access_id":"%s","secret":"%s"}' "${ACCESS_ID}" "${KEY_SECRET}" \
  | gcloud secrets versions add "${SECRET}" --project="${PROJECT}" --data-file=- >/dev/null; then
  remove_key "could not store the key"
fi
unset KEY_SECRET

echo "[intake-drop-hmac] stored HMAC key ${ACCESS_ID} for ${SA} in ${SECRET}"
echo "[intake-drop-hmac] to give it to an S3 tool, read it with:"
echo "  gcloud secrets versions access latest --secret=${SECRET} --project=${PROJECT}"
