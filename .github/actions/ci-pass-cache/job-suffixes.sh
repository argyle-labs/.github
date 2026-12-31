#!/usr/bin/env bash
set -euo pipefail
read -ra entries <<< "$JOB ${ALSO:-}"
sfx='{}'
for entry in "${entries[@]}"; do
  id=$JOB_ID
  [[ "$entry" != *@* ]] || id=${entry#*@}
  def=""
  if [ -n "${WORKFLOW_FILE:-}" ] && ! def=-$(python3 "$(dirname "$0")/job-def.py" hash "$WORKFLOW_FILE" "$id"); then
    echo "::error title=ci-pass cache::cannot hash job '$id' in '$WORKFLOW_FILE'" >&2
    exit 1
  fi
  sfx=$(jq -c --arg k "${entry%%@*}" --arg v "$def" '.[$k] = $v' <<< "$sfx")
done
{
  echo "suffixes=$sfx"
  echo "job=${JOB%%@*}"
  echo "also=$(jq -r --arg j "${JOB%%@*}" 'keys_unsorted - [$j] | join(" ")' <<< "$sfx")"
} >> "$GITHUB_OUTPUT"
