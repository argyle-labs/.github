#!/usr/bin/env bash
# plugin-compat summary: one row per expected roster entry; a plugin is good
# only when build, test and handshake are all `pass` or all `cached` and its
# pass key re-derives here. Records pass markers for fresh passes; exits 1 on
# anything else.
set -euo pipefail

: "${VERSION?}" "${EXPECTED?}" "${DISCOVER?}" "${COMPAT?}" "${ORCA_SHA256?}" "${PIN?}"
here=$(cd "$(dirname "$0")" && pwd)
bucket=ci-pass-plugin-compat

fatal() { echo "::error title=plugin compat::$1" | tee -a "$GITHUB_STEP_SUMMARY"; exit 1; }

[ "$DISCOVER" = success ] || fatal "discover ended $DISCOVER"
jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' <<< "$EXPECTED" > /dev/null 2>&1 \
  || fatal "no roster: discover produced '${EXPECTED}'"
case "$COMPAT" in success|failure) ;; *) fatal "compat ended $COMPAT" ;; esac
[ -n "$VERSION" ] || fatal "no orca version"

actions=$(git -C "$here" rev-parse HEAD)
files=()
mapfile -t files < <(find status -name '*.json' -type f 2>/dev/null)
if [ "${#files[@]}" -gt 0 ]; then
  rows=$(jq -s 'sort_by(.entry)' "${files[@]}")
else
  rows='[]'
fi

{
  echo "### Plugin compat against orca $VERSION"
  if [ -z "$ORCA_SHA256" ]; then
    echo
    echo "> [!WARNING]"
    echo "> **No orca-sha256 input.** The orca binary was checked only against the release's own .sha256 asset, which comes from the same channel as the binary."
    echo
  fi
  echo "| plugin | ref | build | test | handshake |"
  echo "|---|---|---|---|---|"
} | tee -a "$GITHUB_STEP_SUMMARY"
[ -n "$ORCA_SHA256" ] || echo "::warning title=orca checksum unpinned::no orca-sha256 input; the binary was checked only against its own release .sha256"

broken=()
record=()
orca_seen=""
mapfile -t expected < <(jq -r '.[]' <<< "$EXPECTED")
for entry in "${expected[@]}"; do
  matches=$(jq -c --arg e "$entry" '[.[] | select(.entry == $e)]' <<< "$rows")
  if [ "$(jq length <<< "$matches")" != 1 ]; then
    echo "| $entry | | $(jq length <<< "$matches") results | | |" | tee -a "$GITHUB_STEP_SUMMARY"
    broken+=("$entry")
    continue
  fi
  row=$(jq -c '.[0]' <<< "$matches")
  jq -r '"| \(.repo) | \(.ref) `\(.sha[:8])` | \(.build) | \(.test) | \(.handshake) |"' <<< "$row" | tee -a "$GITHUB_STEP_SUMMARY"
  state=$(jq -r 'if .build == "pass" and .test == "pass" and .handshake == "pass" then "pass"
                 elif .build == "cached" and .test == "cached" and .handshake == "cached" then "cached"
                 else "broken" end' <<< "$row")
  [ "$state" != broken ] || { broken+=("$entry"); continue; }
  IFS=$'\t' read -r repo sha toolchain hash orca < <(jq -r '[.repo, .sha, .toolchain, .hash, .orca_sha256] | @tsv' <<< "$row")
  if [ -n "$ORCA_SHA256" ] && [ "$orca" != "$ORCA_SHA256" ]; then
    echo "::error::$entry ran against orca $orca, not $ORCA_SHA256"; broken+=("$entry"); continue
  fi
  if [ -n "$orca_seen" ] && [ "$orca" != "$orca_seen" ]; then
    echo "::error::$entry ran against orca $orca, other plugins against $orca_seen"; broken+=("$entry"); continue
  fi
  orca_seen=$orca
  want=$(printf '%s|%s|%s|%s|%s|%s' "$sha" "$VERSION" "$PIN" "$orca" "$actions" "$toolchain" | sha256sum | cut -d' ' -f1)
  [ "$hash" = "$want" ] || { echo "::error::$entry pass key does not re-derive"; broken+=("$entry"); continue; }
  [ "$state" != pass ] || record+=("$repo $hash $sha")
done

if [ "${#broken[@]}" -gt 0 ]; then
  fatal "orca $VERSION breaks: ${broken[*]}"
fi
[ "$COMPAT" = success ] || fatal "compat ended failure with every row good"

if [ -z "${ENDPOINT:-}" ] || [ -z "${S3_ACCESS_KEY:-}" ]; then
  echo "::warning title=ci-pass record skipped::no pass-marker endpoint or credentials"
  exit 0
fi
case "$ENDPOINT" in *://*) base="$ENDPOINT" ;; *) base="http://$ENDPOINT" ;; esac
# shellcheck source=../ci-pass-cache/s3.sh
. "$here/../ci-pass-cache/s3.sh"
for r in ${record[@]+"${record[@]}"}; do
  read -r repo hash sha <<< "$r"
  code=$(s3 -o /dev/null -w '%{http_code}' -X PUT --data-binary "$sha" \
    "$base/$bucket/ci-pass/$GITHUB_REPOSITORY/plugin-compat-v2-$repo/$hash") || code=err
  if [ "$code" = 200 ]; then
    echo "recorded plugin-compat-v2-$repo pass for $hash"
  else
    echo "::warning title=ci-pass record failed::plugin-compat-v2-$repo marker not written (HTTP $code)"
  fi
done
