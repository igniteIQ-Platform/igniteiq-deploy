#!/usr/bin/env bash
# Fails when a saved plan deletes or replaces a managed resource, so an unattended
# apply stops for a person. Forgetting (removed blocks) passes. null_resource is
# exempt: a version bump replaces the bootstrap steps on purpose.
# Usage: bash scripts/check_plan.sh <saved plan>
set -euo pipefail

PLAN="${1:?usage: check_plan.sh <saved plan>}"

DESTROYS="$(terraform show -json "${PLAN}" | python3 -c '
import json, sys
for r in json.load(sys.stdin).get("resource_changes", []):
    if r["mode"] == "managed" and r["type"] != "null_resource" and "delete" in r["change"]["actions"]:
        print("  " + r["address"])
')"

if [[ -n "${DESTROYS}" ]]; then
  printf '[check-plan] this plan deletes or replaces:\n%s\n' "${DESTROYS}" >&2
  exit 1
fi
echo "[check-plan] the plan deletes nothing"
