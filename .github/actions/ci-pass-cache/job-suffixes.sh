#!/usr/bin/env bash
set -euo pipefail
read -ra entries <<< "$JOB ${ALSO:-}"
sfx='[]'
for entry in "${entries[@]}"; do
  id=$JOB_ID
  [[ "$entry" != *@* ]] || id=${entry#*@}
  def=""
  [ -z "${WORKFLOW_FILE:-}" ] || def=-$(python3 "$(dirname "$0")/job-def.py" hash "$WORKFLOW_FILE" "$id")
  sfx=$(jq -c --arg k "${entry%%@*}" --arg v "$def" '. + [{kind: $k, sfx: $v}]' <<< "$sfx")
done
{
  echo "suffixes=$sfx"
  echo "job=${JOB%%@*}"
  echo "also=$(jq -r '.[1:] | map(.kind) | unique | join(" ")' <<< "$sfx")"
} >> "$GITHUB_OUTPUT"
