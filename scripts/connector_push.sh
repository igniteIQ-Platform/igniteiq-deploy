#!/usr/bin/env bash
# Connector-push pre-flight (D1/C2). Asks IgniteIQ to publish the pinned Depot
# runtime OCI artifacts — the relay, and Depot v2's chart and operator — into this
# project's depot-connectors
# repository, to which this project's Terraform has already granted the IgniteIQ
# publisher SA write access. IgniteIQ holds no read access to the customer project
# and reads only its own source artifacts — bytes flow IgniteIQ → customer,
# authorized by a grant the customer made on their own repo.
set -euo pipefail

# shellcheck source=scripts/provisioning_token.sh
source "$(dirname "$0")/provisioning_token.sh"
PROVISIONING_TOKEN="$(provisioning_token)"

RESP="$(mktemp)"
trap 'rm -f "${RESP}"' EXIT

echo "[connector-push] requesting Depot runtime artifacts → ${REGION}-docker.pkg.dev/${PROJECT_ID}/${TARGET_REPO}/"
echo "[connector-push]   relay image (always)"

# Depot v1's connector image and chart are no longer requested (ENG-1357): v1 was retired on
# 2026-12-03. The platform accepts a request without them since igniteiq-platform#372.
body="{\"orgId\":\"${ORG_ID}\",\"projectId\":\"${PROJECT_ID}\",\"region\":\"${REGION}\",\"targetRepo\":\"${TARGET_REPO}\""

# Depot v2: the engine chart, and the operator chart with the image digest it runs, into the
# same repository. Each group is sent only when set, so a tenant without v2 makes exactly the
# request it made before. The platform refuses a half-specified group.
if [[ -n "${V2_CHART_NAME:-}" ]]; then
  echo "[connector-push]   v2 chart: ${V2_CHART_NAME}:${V2_CHART_VERSION:-}"
  body="${body},\"v2ChartName\":\"${V2_CHART_NAME}\",\"v2ChartVersion\":\"${V2_CHART_VERSION:-}\""
fi
if [[ -n "${OPERATOR_CHART_NAME:-}" ]]; then
  echo "[connector-push]   operator: ${OPERATOR_CHART_NAME}:${OPERATOR_CHART_VERSION:-} image@${OPERATOR_IMAGE_DIGEST:-}"
  body="${body},\"operatorChartName\":\"${OPERATOR_CHART_NAME}\",\"operatorChartVersion\":\"${OPERATOR_CHART_VERSION:-}\",\"operatorImageDigest\":\"${OPERATOR_IMAGE_DIGEST:-}\""
fi
body="${body}}"

# Retry — the publisher copy is fast, but AR/network can hiccup.
# curl prints 000 itself when it gets no response, so no fallback is echoed.
attempts=5
for attempt in $(seq 1 "${attempts}"); do
  # The token's header comes from a pipe, so it never shows in curl's arguments.
  code="$(printf 'Authorization: Bearer %s\n' "${PROVISIONING_TOKEN}" \
    | curl -s -o "${RESP}" -w "%{http_code}" --max-time 120 \
    -X POST "${CALLBACK_BASE_URL}/api/onboarding/connector-push" \
    -H @- \
    -H "Content-Type: application/json" \
    -d "${body}" || true)"
  if [[ "${code}" == "200" ]]; then
    echo "[connector-push] runtime artifacts published into ${TARGET_REPO}."
    exit 0
  fi
  # A rejected token is rejected the same way every time: stop, and say how to get a new one.
  if [[ "${code}" == "401" ]]; then
    echo "[connector-push] FAILED: HTTP 401: $(cat "${RESP}")" >&2
    echo "[connector-push] The provisioning token was rejected; it is short-lived and single-use." >&2
    echo "[connector-push] Fetch a fresh terraform.tfvars from the IgniteIQ Platform (the onboarding runner does this on every try), or export PROVISIONING_TOKEN, then re-run terraform apply." >&2
    exit 1
  fi
  if [[ "${attempt}" -lt "${attempts}" ]]; then
    echo "[connector-push] attempt ${attempt} → HTTP ${code}; retrying..."
    sleep $((attempt * 10))
  fi
done

echo "[connector-push] FAILED after ${attempts} attempts. Last response: HTTP ${code}: $(cat "${RESP}")" >&2
echo "[connector-push] The image was not published; the ingestion runtime cannot start. Contact IgniteIQ." >&2
exit 1
