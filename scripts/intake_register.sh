#!/usr/bin/env bash
# Tells IgniteIQ what this apply created for intake: names and identifiers, never a secret. It
# installs nothing and turns nothing on. bootstrap.tf runs it after Depot's bootstrap; it talks
# only to the IgniteIQ API, so it cannot change anything running in this project.
#
# Same callback (infra-ready) and provisioning token as Depot's registration, as a request of its
# own, so nothing here can change that registration.
#
# INTAKE_REPORT is the report as JSON, built by Terraform. STORE_ON is 1 once intake_store is on.
#
# When the report does not get through:
#   - with the store off, it warns and the apply passes. Intake cannot be turned on yet anyway, and
#     a routine apply often runs with an expired token. The next run of Depot's bootstrap, and the
#     apply that adds the store, report again.
#   - with the store on, the apply fails, so that applying again reports again. Everything else in
#     the apply is already done by then.
#   - a platform older than intake answers 400. That never fails the apply.
set -euo pipefail

log() { echo "[intake-register] $*"; }
missed() { # missed <why>
  if [[ "${STORE_ON:-0}" == "1" ]]; then
    echo "[intake-register] FAILED: $1" >&2
    echo "[intake-register] The database exists, but IgniteIQ does not know it yet and cannot turn intake on." >&2
    echo "[intake-register] Run terraform apply again; only this step runs. If the token was refused or is missing," >&2
    echo "[intake-register] ask IgniteIQ for a new one and export it as PROVISIONING_TOKEN first." >&2
    exit 1
  fi
  log "not reported: $1"
  log "Nothing is wrong with this apply. Intake is off, and a later apply reports it."
  exit 0
}

# shellcheck source=scripts/provisioning_token.sh
source "$(dirname "$0")/provisioning_token.sh"
PROVISIONING_TOKEN="$(provisioning_token)" || missed "no provisioning token"

RESP="$(mktemp)"
trap 'rm -f "${RESP}"' EXIT

attempts=3
for attempt in $(seq 1 "${attempts}"); do
  # The token's header comes from a pipe, so it never shows in curl's arguments.
  code="$(printf 'Authorization: Bearer %s\n' "${PROVISIONING_TOKEN}" \
    | curl -s -o "${RESP}" -w '%{http_code}' --max-time 60 \
        -X POST "${CALLBACK_BASE_URL}/api/onboarding/infra-ready" \
        -H @- -H 'Content-Type: application/json' -d "${INTAKE_REPORT}" || true)"
  case "${code}" in
    200)
      log "registered with IgniteIQ: $(cat "${RESP}")"
      exit 0
      ;;
    400)
      log "IgniteIQ's platform does not accept intake registrations yet; nothing was reported."
      if [[ "${STORE_ON:-0}" == "1" ]]; then
        log "Once IgniteIQ says it does, run: terraform apply -replace=null_resource.intake_registration"
      fi
      exit 0
      ;;
    # No answer, too busy, or failing: worth another try. Anything else is refused the same way every time.
    000 | 429 | 5??) ;;
    *) break ;;
  esac
  if [[ "${attempt}" -lt "${attempts}" ]]; then
    log "attempt ${attempt}: HTTP ${code}; retrying..."
    sleep $((attempt * ${RETRY_WAIT_S:-5}))
  fi
done
missed "infra-ready returned HTTP ${code}: $(head -c 500 "${RESP}")"
