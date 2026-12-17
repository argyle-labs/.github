#!/usr/bin/env bash
set -uo pipefail
PUT_BODY=""

all=$(jq -ce 'if type == "object" and length > 0 then keys else error end' <<< "${HASHES:-}" 2>/dev/null) || {
  if [ "$MODE" = record-batch ]; then
    echo "::warning title=ci-pass record skipped::hashes input is empty or not a non-empty JSON object"
    exit 0
  fi
  echo "::error title=ci-pass cache::hashes input is empty or not a non-empty JSON object"
  exit 1
}
emit() {
  echo "missing=$(jq -c . <<< "$1")" >> "$GITHUB_OUTPUT"
  echo "packages=$(jq -r 'map("-p " + .) | join(" ")' <<< "$1")" >> "$GITHUB_OUTPUT"
}

if [ -z "$ENDPOINT" ] || [ -z "$S3_ACCESS_KEY" ]; then
  echo "::warning title=ci-pass cache unavailable::no endpoint/credentials; running every crate"
  [ "$MODE" = check-batch ] && emit "$all"
  exit 0
fi
case "$ENDPOINT" in *://*) base="$ENDPOINT" ;; *) base="http://$ENDPOINT" ;; esac
# shellcheck source=s3.sh
. "$(dirname "$0")/s3.sh"
markers() {
  jq -r --arg base "$base/$BUCKET/ci-pass/$GITHUB_REPOSITORY/crate" --argjson h "$HASHES" '
    .[] | "\(.) \($base)/\(.)/\($h[.])"' <<< "$1"
}
s3_each() {
  export PUT_BODY
  # shellcheck disable=SC2016 # expanded by the inner bash
  xargs -P 16 -L 1 bash -c '
    put=()
    [ -z "${PUT_BODY:-}" ] || put=(-X PUT --data-binary "$PUT_BODY")
    code=$(s3 -o /dev/null -w "%{http_code}" ${put[@]+"${put[@]}"} "$2" 2>/dev/null) || code=err
    echo "$1 $code"' _
}

if [ "$MODE" = record-batch ]; then
  [ "$(jq length <<< "$CRATES")" -gt 0 ] || exit 0
  results=$(markers "$CRATES" | PUT_BODY=$GITHUB_SHA s3_each)
  echo "recorded passes for $(awk '$2 == 200' <<< "$results" | wc -l | tr -d ' ') crate(s)"
  failed=$(awk '$2 != 200 {printf "%s ", $1}' <<< "$results")
  [ -z "$failed" ] || echo "::warning title=ci-pass record failed::markers not written for: $failed"
  exit 0
fi

if [ "$FORCE" = true ]; then
  echo "forced full run"
  emit "$all"
  exit 0
fi
expected=$(markers "$all" | wc -l)
results=$(markers "$all" | s3_each)
if [ "$(grep -c . <<< "$results")" -ne "$expected" ] || awk '$2 != 200 && $2 != 404 {bad=1} END {exit !bad}' <<< "$results"; then
  echo "::warning title=ci-pass cache error::marker lookup failed; running every crate"
  emit "$all"
  exit 0
fi
missing=$(awk '$2 == 404 {print $1}' <<< "$results" | jq -Rn '[inputs] | unique')
emit "$missing"
echo "$(jq length <<< "$missing") of $(jq length <<< "$all") crate(s) need a build and test: $(jq -r 'join(" ")' <<< "$missing")"
