#!/usr/bin/env bash
# Build, test and handshake one checked-out plugin against an orca release.
# Writes build/test/handshake = pass|fail|skip to GITHUB_OUTPUT; exits 1 on any fail.
set -uo pipefail

: "${ORCA_VERSION:?}" "${ORCA_TOKEN:?}"
api=${GITHUB_API_URL:?}
target=x86_64-unknown-linux-musl
build=skip test=skip handshake=skip

phase() {
  local name=$1; shift
  echo "::group::$name"
  "$@"; local rc=$?
  echo "::endgroup::"
  return "$rc"
}

build_plugin() {
  if [ -f ui/package.json ]; then
    (cd ui && npm ci && npm run build) || return 1
  fi
  cargo build --release
}

fetch_orca() {
  local dir=$1 url
  url=$(curl -fsSL --retry 3 -H "Authorization: token $ORCA_TOKEN" \
    "$api/repos/argyle-labs/orca/releases/tags/v$ORCA_VERSION" \
    | jq -r --arg n "orca-$target" '.assets[] | select(.name == $n) | .browser_download_url') || return 1
  [ -n "$url" ] || { echo "::error::orca v$ORCA_VERSION has no orca-$target asset"; return 1; }
  curl -fsSL --retry 3 -H "Authorization: token $ORCA_TOKEN" -o "$dir/orca" "$url" || return 1
  curl -fsSL --retry 3 -H "Authorization: token $ORCA_TOKEN" -o "$dir/orca.sha256" "$url.sha256" || return 1
  [ "$(sha256sum "$dir/orca" | cut -d' ' -f1)" = "$(cut -d' ' -f1 "$dir/orca.sha256")" ] \
    || { echo "::error::orca-$target checksum mismatch"; return 1; }
  chmod +x "$dir/orca"
}

# The daemon is the only decoder of a plugin's Hello; `plugin create --action
# install --file` with no `--name` probes the binary capability-less and refuses
# with its declared name, so a refusal naming it is a handshake pass.
handshake_check() {
  local dir bins bin out pid port rc=0
  dir=$(mktemp -d)
  fetch_orca "$dir" || return 1
  bins=$(cargo metadata --no-deps --format-version 1 \
    | jq -r '.packages[] | select(.metadata.orca != null) | .targets[] | select(.kind | index("bin")) | .name')
  [ -n "$bins" ] || { echo "::error::no bin target in a package with [package.metadata.orca]"; return 1; }
  port=$((20000 + RANDOM % 20000))
  export ORCA_HOME="$dir/home" ORCA_HTTP_PORT=$port ORCA_HTTPS_PORT=$((port + 1)) ORCA_MESH_PORT=$((port + 2))
  mkdir -p "$ORCA_HOME"
  "$dir/orca" daemon > "$dir/daemon.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 60); do
    [ -s "$ORCA_HOME/secrets/loopback.token" ] && curl -s -o /dev/null "http://127.0.0.1:$ORCA_HTTP_PORT/" && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  if ! kill -0 "$pid" 2>/dev/null || [ ! -s "$ORCA_HOME/secrets/loopback.token" ]; then
    echo "::error::orca v$ORCA_VERSION daemon did not come up"
    tail -n 40 "$dir/daemon.log"
    kill "$pid" 2>/dev/null
    return 1
  fi
  for bin in $bins; do
    out=$("$dir/orca" plugin create --action install --file "$PWD/target/release/$bin" --execute 2>&1)
    echo "$out"
    if grep -q "declares name '" <<< "$out"; then
      echo "$bin: handshake accepted by orca v$ORCA_VERSION"
    else
      echo "::error title=handshake::$bin refused by orca v$ORCA_VERSION: $(grep -m1 -i error <<< "$out")"
      rc=1
    fi
  done
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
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
