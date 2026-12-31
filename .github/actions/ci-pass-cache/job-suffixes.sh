#!/usr/bin/env bash
set -euo pipefail
here=$(dirname "$0")
source "$here/../path-utils/actions-hash.sh"
job_inputs() {
  local queue=("$1@$2")
  local visited=" " item file kind ref
  local uses=() top
  top=$(git rev-parse --show-toplevel)
  while ((${#queue[@]})); do
    item=${queue[0]}
    queue=("${queue[@]:1}")
    case "$visited" in *" $item "*) continue ;; esac
    visited+="$item "
    file=${item%@*}
    python3 "$here/job-def.py" hash "$file" "${item##*@}"
    while read -r kind ref; do
      case "$kind" in
        action) uses+=("$ref") ;;
        workflow) queue+=("$(cd "$here/../../workflows" && pwd)/$ref@*") ;;
        local) echo "$ref"; (cd "$top" && behaviour_files "$ref" | LC_ALL=C sort -z | xargs -0 sha256sum) ;;
      esac
    done < <(python3 "$here/job-def.py" uses "$file" "${item##*@}")
  done
  [ "${#uses[@]}" -eq 0 ] || actions_hash "$here/../.." "${uses[@]}"
}
read -ra entries <<< "$JOB ${ALSO:-}"
sfx='[]'
for entry in "${entries[@]}"; do
  id=$JOB_ID
  [[ "$entry" != *@* ]] || id=${entry#*@}
  def=""
  if [ -n "${WORKFLOW_FILE:-}" ]; then
    def=-$(job_inputs "$WORKFLOW_FILE" "$id" | sha256sum | cut -d' ' -f1)
  fi
  sfx=$(jq -c --arg k "${entry%%@*}" --arg v "$def" '. + [{kind: $k, sfx: $v}]' <<< "$sfx")
done
{
  echo "suffixes=$sfx"
  echo "job=${JOB%%@*}"
  echo "also=$(jq -r '.[1:] | map(.kind) | unique | join(" ")' <<< "$sfx")"
} >> "$GITHUB_OUTPUT"
