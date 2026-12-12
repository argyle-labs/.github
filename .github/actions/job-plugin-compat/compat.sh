#!/usr/bin/env bash
# Trusted harness, run as root: pin, build, test and handshake the plugin
# checked out at $1, with all plugin code sandboxed as `plug` (sandbox.sh).
# Writes build/test/handshake = pass|fail|skip to GITHUB_OUTPUT; exits 1 on any fail.
set -euo pipefail

: "${ORCA_VERSION:?}" "${ORCA_BIN:?}" "${ORCA_SHA256:?}" "${PIN:?}" "${GITHUB_OUTPUT:?}"
plugin=$1
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=sandbox.sh
. "$here/sandbox.sh"

jq() { /usr/bin/jq "$@"; }
curl() { /usr/bin/curl "$@"; }
output=$GITHUB_OUTPUT
build=skip test=skip handshake=skip
daemon_dir="" query_home=""

cleanup() {
  reap || true
  rm -rf "$query_home"
}
trap cleanup EXIT

phase() {
  local name=$1 rc=0; shift
  echo "::group::$name"
  "$@" || rc=$?
  echo "::endgroup::"
  return "$rc"
}

orca_unchanged() {
  [ "$(sha256sum "$ORCA_BIN" | cut -d' ' -f1)" = "$ORCA_SHA256" ] \
    || { echo "::error::orca binary changed since its checksum was verified"; return 1; }
}

in_plugin() { (cd "$plugin" && sandbox "$@" < /dev/null); }

build_plugin() {
  in_plugin /bin/bash -c 'set -e; if [ -f ui/package.json ]; then (cd ui && npm ci && npm run build); fi; cargo build --release'
}

# orca as `plug` against the throwaway daemon; the binary is checked first.
plug_orca() {
  orca_unchanged || return 1
  in_plugin ORCA_HOME="$daemon_dir/home" ORCA_HTTP_PORT="$port" ORCA_HTTPS_PORT=$((port + 1)) \
    ORCA_MESH_PORT=$((port + 2)) /usr/bin/timeout -k 5 180 "$ORCA_BIN" "$@"
}

# orca as root, from a root-owned home holding only the daemon's loopback
# token (read as `plug`, so a planted symlink yields nothing root-only).
trusted_orca() {
  orca_unchanged || return 1
  ORCA_HOME="$query_home" ORCA_HTTP_PORT="$port" ORCA_HTTPS_PORT=$((port + 1)) ORCA_MESH_PORT=$((port + 2)) \
    timeout -k 5 60 "$ORCA_BIN" "$@" < /dev/null
}

# The probe (`--file` without `--name`) refuses to install and reports the
# declared name; the pass is the real sideload under that name, then the
# daemon reporting it loaded to the trusted binary.
install_and_verify() {
  local bin=$1 want=$2 out declared detail status tools listed
  echo "probing $bin"
  out=$(plug_orca plugin create --action install --file "$plugin/target/release/$bin" --execute 2>&1) || true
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
  if ! plug_orca plugin create --action install --file "$plugin/target/release/$bin" --name "$declared" --execute; then
    echo "::error title=handshake::$bin: orca v$ORCA_VERSION refused to install it as '$declared'"
    return 1
  fi
  detail=$(trusted_orca plugin detail "$declared" 2> /dev/null) \
    || { echo "::error title=handshake::$declared: plugin detail failed after install"; return 1; }
  status=$(jq -r '.status // empty' <<< "$detail")
  tools=$(jq -r '.tools | length' <<< "$detail")
  listed=$(trusted_orca plugin list 2> /dev/null \
    | jq -r --arg n "$declared" '.plugins[] | select(.name == $n) | "\(.status) \(.toolCount)"') \
    || { echo "::error title=handshake::$declared: plugin list failed after install"; return 1; }
  if [ "$status" != loaded ] || [ "$listed" != "loaded $tools" ]; then
    echo "::error title=handshake::$declared not loaded by orca v$ORCA_VERSION (detail: status=$status tools=$tools; list: ${listed:-absent})"
    return 1
  fi
  echo "$declared: installed and loaded by orca v$ORCA_VERSION with $tools tools"
}

handshake_check() {
  local metadata bins entry token rc=0 ready=false
  metadata=$(in_plugin /usr/bin/timeout -k 5 300 cargo metadata --no-deps --format-version 1) \
    || { echo "::error::cargo metadata failed"; return 1; }
  mapfile -t bins < <(jq -r '.packages[] | select(.metadata.orca != null) | .name as $p | .targets[] | select(.kind | index("bin")) | "\(.name) \($p)"' <<< "$metadata")
  [ "${#bins[@]}" -gt 0 ] || { echo "::error::no bin target in a package with [package.metadata.orca]"; return 1; }
  daemon_dir=$PLUG_HOME/daemon
  rm -rf "$daemon_dir"
  install -d -m 0700 -o "$PLUG" -g "$PLUG" "$daemon_dir" "$daemon_dir/home"
  port=$((20000 + RANDOM % 20000))
  orca_unchanged || return 1
  in_plugin ORCA_HOME="$daemon_dir/home" ORCA_HTTP_PORT="$port" ORCA_HTTPS_PORT=$((port + 1)) \
    ORCA_MESH_PORT=$((port + 2)) "$ORCA_BIN" daemon < /dev/null > "$query_home/daemon.log" 2>&1 &
  echo "orca v$ORCA_VERSION daemon starting as $PLUG on port $port"
  for _ in $(seq 1 60); do
    if in_plugin /usr/bin/test -s "$daemon_dir/home/secrets/loopback.token" \
      && curl -fs --max-time 2 -o /dev/null "http://127.0.0.1:$port/api/health"; then
      ready=true
      break
    fi
    pgrep -u "$PLUG" -x orca > /dev/null || break
    sleep 1
  done
  if [ "$ready" != true ]; then
    echo "::error::orca v$ORCA_VERSION daemon did not come up"
    tail -n 40 "$query_home/daemon.log"
    return 1
  fi
  token=$(in_plugin /bin/cat "$daemon_dir/home/secrets/loopback.token") \
    || { echo "::error::cannot read the daemon's loopback token"; return 1; }
  install -d -m 0700 "$query_home/secrets"
  (umask 077 && printf '%s' "$token" > "$query_home/secrets/loopback.token")
  for entry in "${bins[@]}"; do
    install_and_verify "${entry% *}" "${entry#* }" || rc=1
  done
  return "$rc"
}

query_home=$(mktemp -d)
plug_user
chown -R "$PLUG:$PLUG" "$plugin"
harden "$plugin"
orca_unchanged

if phase pin in_plugin PIN="$PIN" VERSION="$ORCA_VERSION" /bin/bash "$here/prepare.sh" \
  && phase build build_plugin; then
  build=pass
  if phase test in_plugin cargo test; then test=pass; else test=fail; fi
  if phase handshake handshake_check; then handshake=pass; else handshake=fail; fi
else
  build=fail
fi

reap
printf 'build=%s\ntest=%s\nhandshake=%s\n' "$build" "$test" "$handshake" >> "$output"
[ "$build" = pass ] && [ "$test" = pass ] && [ "$handshake" = pass ]
