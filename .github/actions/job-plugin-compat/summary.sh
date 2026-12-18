#!/usr/bin/env bash
# plugin-compat summary, in a job that never runs plugin code: one row per
# roster leg from the rows the build and handshake jobs' trusted steps wrote
# under artifact names carrying this run's nonce. A plugin is good only when
# build, test and handshake are all `pass` or all `cached` and its pass key
# re-derives here. Records pass markers for fresh passes; exits 1 on anything
# else.
set -euo pipefail

: "${VERSION?}" "${LEGS?}" "${NONCE?}" "${DISCOVER?}" "${BUILD_RESULT?}" "${HANDSHAKE_RESULT?}"
: "${ORCA_SHA256?}" "${ORCA_SHA256_INPUT?}" "${PIN?}"
here=$(cd "$(dirname "$0")" && pwd)
bucket=ci-pass-plugin-compat

fatal() { echo "::error title=plugin compat::$1" | tee -a "$GITHUB_STEP_SUMMARY"; exit 1; }

[ "$DISCOVER" = success ] || fatal "discover ended $DISCOVER"
jq -e 'type == "array" and length > 0 and all(.[]; (.entry | type) == "string" and (.id | test("^[0-9a-f]{16}$")))' <<< "$LEGS" > /dev/null 2>&1 \
  || fatal "no roster: discover produced '${LEGS}'"
for r in "$BUILD_RESULT" "$HANDSHAKE_RESULT"; do
  case "$r" in success|failure) ;; *) fatal "a matrix job ended $r" ;; esac
done
[ -n "$VERSION" ] || fatal "no orca version"
[[ "$NONCE" =~ ^[0-9a-f]{32}$ ]] || fatal "no run nonce from discover"
[[ "$ORCA_SHA256" =~ ^[0-9a-f]{64}$ ]] || fatal "no orca sha256 from discover"
[ -z "$ORCA_SHA256_INPUT" ] || [ "$ORCA_SHA256_INPUT" = "$ORCA_SHA256" ] || fatal "discover resolved orca $ORCA_SHA256, the input is $ORCA_SHA256_INPUT"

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

# The one row.json an artifact holds, as compact JSON for this leg, or nothing.
row() {
  local dir="status/pc-$NONCE-$1-$2" files
  [ -d "$dir" ] || return 0
  mapfile -t files < <(find "$dir" -mindepth 1)
  [ "${#files[@]}" = 1 ] && [ "${files[0]}" = "$dir/row.json" ] && [ -f "$dir/row.json" ] && [ ! -L "$dir/row.json" ] || return 0
  jq -c --arg e "$3" --arg i "$2" 'select(type == "object" and .entry == $e and .id == $i)' "$dir/row.json" 2> /dev/null || true
}

{
  echo "### Plugin compat against orca $VERSION"
  if [ -z "$ORCA_SHA256_INPUT" ]; then
    echo
    echo "> [!WARNING]"
    echo "> **No orca-sha256 input.** The orca binary was checked only against the release's own .sha256 asset, which comes from the same channel as the binary."
    echo
  fi
  echo "| plugin | ref | build | test | handshake |"
  echo "|---|---|---|---|---|"
} | tee -a "$GITHUB_STEP_SUMMARY"
[ -n "$ORCA_SHA256_INPUT" ] || echo "::warning title=orca checksum unpinned::no orca-sha256 input; the binary was checked only against its own release .sha256"

broken=()
record=()
mapfile -t legs < <(jq -r '.[] | "\(.id) \(.entry)"' <<< "$LEGS")
for leg in "${legs[@]}"; do
  id=${leg%% *} entry=${leg#* }
  repo=${entry%%@*}
  ref=main
  [ "$repo" = "$entry" ] || ref=${entry#*@}
  b=$(row build "$id" "$entry")
  h=$(row handshake "$id" "$entry")
  if [ -z "$b" ] || [ -z "$h" ]; then
    missing=""
    [ -n "$b" ] || missing="no build row"
    [ -n "$h" ] || missing="${missing:+$missing, }no handshake row"
    echo "| $repo | $ref | $missing | | |" | tee -a "$GITHUB_STEP_SUMMARY"
    broken+=("$entry")
    continue
  fi
  IFS=$'\x1f' read -r sha toolchain api closure hash orca build test < <(jq -r \
    '[.sha, .toolchain, .api, .closure, .hash, .orca_sha256, .build, .test] | map(tostring | gsub("[^A-Za-z0-9]"; "?")) | join("\u001f")' <<< "$b")
  handshake=$(jq -r '.handshake | tostring | gsub("[^A-Za-z0-9]"; "?")' <<< "$h")
  echo "| $repo | $ref \`${sha:0:8}\` | $build | $test | $handshake |" | tee -a "$GITHUB_STEP_SUMMARY"
  if [ "$build/$test/$handshake" = pass/pass/pass ]; then
    state=pass
  elif [ "$build/$test/$handshake" = cached/cached/cached ]; then
    state=cached
  else
    broken+=("$entry"); continue
  fi
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::$entry reports no commit sha"; broken+=("$entry"); continue; }
  [ "$orca" = "$ORCA_SHA256" ] || { echo "::error::$entry ran against orca $orca, not $ORCA_SHA256"; broken+=("$entry"); continue; }
  want=$(printf '%s|%s|%s|%s|%s|%s|%s' "$sha" "$api" "$closure" "$ORCA_SHA256" "$PIN" "$actions" "$toolchain" | sha256sum | cut -d' ' -f1)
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
if [ "$BUILD_RESULT" != success ] || [ "$HANDSHAKE_RESULT" != success ]; then
  fatal "build ended $BUILD_RESULT and handshake $HANDSHAKE_RESULT with every row good"
fi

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
