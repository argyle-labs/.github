#!/usr/bin/env bash
# Trusted harness, run as root in the build job: pin, build and test the
# plugin checked out at $1 as `plug` (sandbox.sh), reaping and auditing after
# every phase, then copy its orca bin targets into the root-owned dir $2 with
# a bins.json manifest. Writes build/test = pass|fail|skip to GITHUB_OUTPUT;
# exits 1 on any fail.
set -euo pipefail
umask 022

: "${ORCA_VERSION:?}" "${PIN:?}" "${GITHUB_OUTPUT:?}"
plugin=$1 out=$2 mode=${3:-build}
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=sandbox.sh
. "$here/sandbox.sh"

jq() { /usr/bin/jq "$@"; }
build=skip test=skip
max_bin=$((512 * 1024 * 1024))
jobs=${BUILD_JOBS:-2}
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || { echo "::error::BUILD_JOBS is not a positive integer: $(quoted "$jobs")"; exit 1; }

plug_log=$(/usr/bin/mktemp -d)/plug.log

trap 'reap || true' EXIT

# Runs one sandboxed phase, then reaps and audits; a phase that leaves plug
# able to write or read anything new fails however it exited.
phase() {
  local name=$1 rc=0; shift
  echo "::group::$name"
  "$@" > "$plug_log" 2>&1 || rc=$?
  reap || rc=1
  plug_output < "$plug_log"
  audit "$plugin" || rc=1
  echo "::endgroup::"
  return "$rc"
}

in_plugin() { (cd "$plugin" && sandbox "$@" < /dev/null); }

cargo_phase() {
  (cd "$plugin" && cache_sandbox JOBS="$jobs" /bin/bash -c \
    "rc=0; $1 || rc=\$?; [ -z \"\$RUSTC_WRAPPER\" ] || sccache --show-stats; exit \$rc" < /dev/null)
}

build_plugin() {
  cargo_phase "(set -e; if [ -f ui/package.json ]; then (cd ui && npm ci && npm run build); fi; cargo build --release -j \"\$JOBS\")"
}

test_plugin() { cargo_phase "cargo test --release -j \"\$JOBS\""; }

sccache_errors() {
  local log=$PLUG_HOME/tmp/sccache-error.log text n
  [ -e "$log" ] || [ -L "$log" ] || return 0
  text=$(safe_read "$log" 1048576) || { echo "::warning title=sccache errors::the sccache error log is not a regular file under 1 MiB"; return 0; }
  /usr/bin/rm -f -- "$log"
  n=$(LC_ALL=C /usr/bin/grep -Eic 'at (read|stat|list)|InvalidAccessKeyId|SignatureDoesNotMatch|NoSuchBucket|Unauthorized|connect|dns|timed? ?out|unreachable' <<< "$text") || true
  [ "${n:-0}" -gt 0 ] || return 0
  echo "::warning title=sccache errors::$n read, auth or endpoint error lines in the sccache error log of the $1 phase"
  /usr/bin/tail -n 20 <<< "$text" | plug_output
}

metadata() {
  in_plugin /usr/bin/timeout -k 5 300 cargo metadata --no-deps --format-version 1 > "$out/metadata.json"
}

# plug is reaped, so nothing moves under root while it copies; a bin that
# resolves anywhere but its own target path is refused.
collect() {
  local release real entry bin pkg size sum manifest='[]'
  release=$(/usr/bin/realpath -e "$plugin")/target/release
  mapfile -t entries < <(jq -r '.packages[] | select(.metadata.orca != null) | .name as $p | .targets[] | select(.kind | index("bin")) | "\(.name) \($p)"' "$out/metadata.json")
  [ "${#entries[@]}" -gt 0 ] || { echo "::error::no bin target in a package with [package.metadata.orca]"; return 1; }
  for entry in "${entries[@]}"; do
    bin=${entry% *} pkg=${entry#* }
    if ! [[ "$bin" =~ ^[A-Za-z0-9_-]+$ && "$pkg" =~ ^[A-Za-z0-9_-]+$ ]]; then
      echo "::error::bad bin or package name $(quoted "$entry")"
      return 1
    fi
    real=$(/usr/bin/realpath -e "$release/$bin" 2> /dev/null) || { echo "::error::$bin was not built"; return 1; }
    if [ "$real" != "$release/$bin" ] || [ ! -f "$real" ] || [ -L "$release/$bin" ]; then
      echo "::error::$bin resolves to $(quoted "$real"), not a regular file at $(quoted "$release/$bin"); refused"
      return 1
    fi
    size=$(/usr/bin/stat -c %s -- "$real")
    [ "$size" -le "$max_bin" ] || { echo "::error::$bin is $size bytes, over $max_bin"; return 1; }
    /usr/bin/install -m 0444 -o root -g root -- "$real" "$out/$bin"
    sum=$(/usr/bin/sha256sum "$out/$bin" | /usr/bin/cut -d' ' -f1)
    manifest=$(jq -c --arg b "$bin" --arg p "$pkg" --arg s "$sum" '. + [{bin: $b, package: $p, sha256: $s}]' <<< "$manifest")
    echo "$bin ($pkg): $sum"
  done
  /usr/bin/rm -f "$out/metadata.json"
  printf '%s\n' "$manifest" > "$out/bins.json"
}

plug_user
seed_cargo_home
reap
/usr/bin/chown -RhP "$PLUG:$PLUG" "$plugin"
harden "$plugin"

if [ "$mode" = pin ]; then
  if phase pin in_plugin PIN="$PIN" VERSION="$ORCA_VERSION" /bin/bash "$here/prepare.sh"; then pin=pass; else pin=fail; fi
  printf 'pin=%s\n' "$pin" >> "$GITHUB_OUTPUT"
  [ "$pin" = pass ]
  exit
fi

: "${PINNED:?}"
if [ "$PINNED" = pass ] \
  && { phase build build_plugin; rc=$?; sccache_errors build; [ "$rc" = 0 ]; } \
  && phase metadata metadata \
  && collect; then
  build=pass
  if phase test test_plugin; then test=pass; else test=fail; fi
  sccache_errors test
else
  build=fail
  /usr/bin/rm -f "$out"/*
fi

printf 'build=%s\ntest=%s\n' "$build" "$test" >> "$GITHUB_OUTPUT"
[ "$build" = pass ] && [ "$test" = pass ]
