#!/usr/bin/env bash
set -euo pipefail
here=$(dirname "$0")
source "$here/../path-utils/actions-hash.sh"
read -ra entries <<< "$JOB ${ALSO:-}"
sfx='[]'
for entry in "${entries[@]}"; do
  id=$JOB_ID
  [[ "$entry" != *@* ]] || id=${entry#*@}
  def=""
  if [ -n "${WORKFLOW_FILE:-}" ]; then
    uses=()
    while IFS= read -r a; do
      if [ -n "$a" ] && [ -d "$here/../$a" ]; then uses+=("$a"); fi
    done < <(python3 "$here/job-def.py" uses "$WORKFLOW_FILE" "$id")
    def=-$(
      {
        python3 "$here/job-def.py" hash "$WORKFLOW_FILE" "$id"
        [ "${#uses[@]}" -eq 0 ] || actions_hash "$here/../.." "${uses[@]}"
      } | sha256sum | cut -d' ' -f1
    )
  fi
  sfx=$(jq -c --arg k "${entry%%@*}" --arg v "$def" '. + [{kind: $k, sfx: $v}]' <<< "$sfx")
done
{
  echo "suffixes=$sfx"
  echo "job=${JOB%%@*}"
  echo "also=$(jq -r '.[1:] | map(.kind) | unique | join(" ")' <<< "$sfx")"
} >> "$GITHUB_OUTPUT"
