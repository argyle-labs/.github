#!/usr/bin/env bash
# Build, test and handshake one checked-out plugin against an orca release.
# Writes build/test/handshake = pass|fail|skip to GITHUB_OUTPUT; exits 1 on any fail.
set -euo pipefail

: "${ORCA_VERSION:?}" "${ORCA_BIN:?}" "${ORCA_SHA256:?}"
build=skip test=skip handshake=skip

phase() {
  local name=$1 rc=0; shift
  echo "::group::$name"
  "$@" || rc=$?
  echo "::endgroup::"
  return "$rc"
}

build_plugin() {
  if [ -f ui/package.json ]; then
    (cd ui && npm ci && npm run build) || return 1
  fi
  cargo build --release
}

# The probe (`--file` without `--name`) only reports the declared name; the
# pass is the real sideload under that name, then the daemon listing it loaded.
install_and_verify() {
  local bin=$1 want=$2 out declared detail status tools listed
  out=$("$ORCA_BIN" plugin create --action install --file "$PWD/target/release/$bin" --execute 2>&1) || true
  declared=$(sed -n "s/.*declares name '\([^']*\)'.*/\1/p" <<< "$out" | head -n1)
  if [ -z "$declared" ]; then
    echo "$out"
    echo "::error title=handshake::$bin: orca v$ORCA_VERSION could not read its declared name"
    return 1
  fi
  if [ "$declared" != "$want" ]; then
    echo "::error title=handshake::$bin declares '$declared' but its package is '$want'"
    return 1
  fi
  if ! "$ORCA_BIN" plugin create --action install --file "$PWD/target/release/$bin" --name "$declared" --execute; then
    echo "::error title=handshake::$bin: orca v$ORCA_VERSION refused to install it as '$declared'"
    return 1
  fi
  detail=$("$ORCA_BIN" plugin detail "$declared" 2>/dev/null) \
    || { echo "::error title=handshake::$declared: plugin detail failed after install"; return 1; }
  status=$(jq -r '.status // empty' <<< "$detail")
  tools=$(jq -r '.tools | length' <<< "$detail")
  listed=$("$ORCA_BIN" plugin list 2>/dev/null \
    | jq -r --arg n "$declared" '.plugins[] | select(.name == $n and .sideloaded == true) | "\(.status) \(.toolCount)"') \
    || { echo "::error title=handshake::$declared: plugin list failed after install"; return 1; }
  if [ "$status" != loaded ] || [ "$tools" -lt 1 ] || [ "$listed" != "loaded $tools" ]; then
    echo "::error title=handshake::$declared not loaded by orca v$ORCA_VERSION (detail: status=$status tools=$tools; list: ${listed:-absent})"
    return 1
  fi
  echo "$declared: installed and loaded by orca v$ORCA_VERSION with $tools tools"
}

handshake_check() {
  local dir metadata bins entry pid port rc=0 ready=false
  [ "$(sha256sum "$ORCA_BIN" | cut -d' ' -f1)" = "$ORCA_SHA256" ] \
    || { echo "::error::orca binary changed since its checksum was verified"; return 1; }
  metadata=$(cargo metadata --no-deps --format-version 1) \
    || { echo "::error::cargo metadata failed"; return 1; }
  mapfile -t bins < <(jq -r '.packages[] | select(.metadata.orca != null) | .name as $p | .targets[] | select(.kind | index("bin")) | "\(.name) \($p)"' <<< "$metadata")
  [ "${#bins[@]}" -gt 0 ] || { echo "::error::no bin target in a package with [package.metadata.orca]"; return 1; }
  dir=$(mktemp -d)
  port=$((20000 + RANDOM % 20000))
  export ORCA_HOME="$dir/home" ORCA_HTTP_PORT=$port ORCA_HTTPS_PORT=$((port + 1)) ORCA_MESH_PORT=$((port + 2))
  mkdir -p "$ORCA_HOME"
  "$ORCA_BIN" daemon > "$dir/daemon.log" 2>&1 &
  pid=$!
  # shellcheck disable=SC2064
  trap "kill $pid 2>/dev/null; wait $pid 2>/dev/null; rm -rf '$dir'" EXIT
  for _ in $(seq 1 60); do
    if [ -s "$ORCA_HOME/secrets/loopback.token" ] && curl -fs -o /dev/null "http://127.0.0.1:$ORCA_HTTP_PORT/api/health"; then
      ready=true
      break
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  if [ "$ready" != true ]; then
    echo "::error::orca v$ORCA_VERSION daemon did not come up"
    tail -n 40 "$dir/daemon.log"
    return 1
  fi
  for entry in "${bins[@]}"; do
    install_and_verify "${entry% *}" "${entry#* }" || rc=1
  done
  return "$rc"
}

if phase build build_plugin; then
  build=pass
  if phase test cargo test; then test=pass; else test=fail; fi
  if phase handshake handshake_check; then handshake=pass; else handshake=fail; fi
else
  build=fail
fi

printf 'build=%s\ntest=%s\nhandshake=%s\n' "$build" "$test" "$handshake" >> "${GITHUB_OUTPUT:-/dev/null}"
[ "$build" = pass ] && [ "$test" = pass ] && [ "$handshake" = pass ]
