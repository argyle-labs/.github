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

[[ "${ACTIONS_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || fatal "no actions sha from discover"
actions=$(git -C "$here" rev-parse HEAD)
[ "$actions" = "$ACTIONS_SHA" ] || fatal "actions checkout is $actions, discover resolved $ACTIONS_SHA"

base=""
if [ -n "${ENDPOINT:-}" ] && [ -n "${S3_ACCESS_KEY:-}" ]; then
  case "$ENDPOINT" in *://*) base="$ENDPOINT" ;; *) base="http://$ENDPOINT" ;; esac
  # shellcheck source=../ci-pass-cache/s3.sh
  . "$here/../ci-pass-cache/s3.sh"
fi
marker() { echo "$base/$bucket/ci-pass/$GITHUB_REPOSITORY/plugin-compat-v2-$1/$2"; }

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
  repo=${entry%%@*}
  ref=main
  [ "$repo" = "$entry" ] || ref=${entry#*@}
  slug=$(printf '%s' "$entry" | tr -c 'A-Za-z0-9._-' '_')
  dir="status/compat-status-$slug"
  files=()
  [ ! -d "$dir" ] || mapfile -t files < <(find "$dir" -type f)
  if [ "${#files[@]}" != 1 ] || [ "${files[0]}" != "$dir/$slug.json" ]; then
    echo "| $repo | $ref | ${#files[@]} results | | |" | tee -a "$GITHUB_STEP_SUMMARY"
    broken+=("$entry")
    continue
  fi
  row=$(jq -c 'select(type == "object")' "$dir/$slug.json" 2> /dev/null) || row=""
  if [ -z "$row" ] || [ "$(jq -r '.entry' <<< "$row")" != "$entry" ]; then
    echo "| $repo | $ref | row is not for $entry | | |" | tee -a "$GITHUB_STEP_SUMMARY"
    broken+=("$entry")
    continue
  fi
  IFS=$'\x1f' read -r sha toolchain hash orca build test handshake < <(jq -r \
    '[.sha, .toolchain, .hash, .orca_sha256, .build, .test, .handshake] | map(tostring | gsub("[^A-Za-z0-9]"; "?")) | join("\u001f")' <<< "$row")
  echo "| $repo | $ref \`${sha:0:8}\` | $build | $test | $handshake |" | tee -a "$GITHUB_STEP_SUMMARY"
  if [ "$build/$test/$handshake" = pass/pass/pass ]; then
    state=pass
  elif [ "$build/$test/$handshake" = cached/cached/cached ]; then
    state=cached
  else
    broken+=("$entry"); continue
  fi
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::$entry reports no commit sha"; broken+=("$entry"); continue; }
  if [ -n "$ORCA_SHA256" ] && [ "$orca" != "$ORCA_SHA256" ]; then
    echo "::error::$entry ran against orca $orca, not $ORCA_SHA256"; broken+=("$entry"); continue
  fi
  if [ -n "$orca_seen" ] && [ "$orca" != "$orca_seen" ]; then
    echo "::error::$entry ran against orca $orca, other plugins against $orca_seen"; broken+=("$entry"); continue
  fi
  orca_seen=$orca
  want=$(printf '%s|%s|%s|%s|%s|%s' "$sha" "$VERSION" "$PIN" "$orca" "$actions" "$toolchain" | sha256sum | cut -d' ' -f1)
  [ "$hash" = "$want" ] || { echo "::error::$entry pass key does not re-derive"; broken+=("$entry"); continue; }
  if [ "$state" = cached ]; then
    [ -n "$base" ] || { echo "::error::$entry reports cached but there are no pass-marker credentials to confirm it"; broken+=("$entry"); continue; }
    body=$(mktemp)
    code=$(s3 -o "$body" -w '%{http_code}' "$(marker "$repo" "$want")") || code=err
    got=$(head -c 41 "$body"); rm -f "$body"
    if [ "$code" != 200 ] || [ "$got" != "$sha" ]; then
      echo "::error::$entry reports cached but no pass marker for $sha exists at its key (HTTP $code)"; broken+=("$entry"); continue
    fi
  else
    record+=("$repo $want $sha")
  fi
done

if [ "${#broken[@]}" -gt 0 ]; then
  fatal "orca $VERSION breaks: ${broken[*]}"
fi
[ "$COMPAT" = success ] || fatal "compat ended failure with every row good"

if [ -z "$base" ]; then
  echo "::warning title=ci-pass record skipped::no pass-marker endpoint or credentials"
  exit 0
fi
for r in ${record[@]+"${record[@]}"}; do
  read -r repo hash sha <<< "$r"
  code=$(s3 -o /dev/null -w '%{http_code}' -X PUT --data-binary "$sha" "$(marker "$repo" "$hash")") || code=err
  if [ "$code" = 200 ]; then
    echo "recorded plugin-compat-v2-$repo pass for $hash"
  else
    echo "::warning title=ci-pass record failed::plugin-compat-v2-$repo marker not written (HTTP $code)"
  fi
done
