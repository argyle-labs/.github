#!/bin/bash
# Locks a persistent CARGO_TARGET_DIR slot for the rest of the job and prints
# its path; prints nothing when there is no cache root or no free slot.
# Layout is orca disk guard's ci-cache class: <root>/target/<scope>/<key>/s<k>.
# A background holder keeps <slot>/.lock flocked until HOLD (the job's
# RUNNER_TEMP) disappears, the container exits, or MAX_HOLD_SECS passes.
# Must stay bash 3.2 + BSD userland safe: macOS host runners run it.
set -euo pipefail

BUDGET_GB=${BUDGET_GB:-${CI_TARGET_CACHE_BUDGET_GB:-160}}
MIN_FREE_GB=${MIN_FREE_GB:-${CI_TARGET_CACHE_MIN_FREE_GB:-40}}
: "${REPO:?}" "${PROFILE:?}" "${HOLD:?}"
slots=${SLOTS:-2}
gid=${CACHE_GID:-}
max_hold=${MAX_HOLD_SECS:-21600}
poll=${HOLD_POLL_SECS:-10}
root=${ROOT:-}

if [ -z "$root" ]; then
  if [ -d /ci-target-cache ]; then
    root=/ci-target-cache
  elif [ "$(uname -s)" = Darwin ]; then
    root="$HOME/Library/Caches/orca-ci"
    mkdir -p "$root"
  else
    exit 0
  fi
fi
[ -d "$root" ] || exit 0

for v in "$slots" "$BUDGET_GB" "$MIN_FREE_GB" "$max_hold" "$poll" "${BUDGET_KB:-0}"; do
  case "$v" in ''|*[!0-9]*) echo "::error::cargo-target-cache: expected a number, got '$v'" >&2; exit 1 ;; esac
done
case "$gid" in *[!0-9]*) echo "::error::cargo-target-cache: cache-gid must be numeric, got '$gid'" >&2; exit 1 ;; esac

if command -v flock >/dev/null 2>&1; then
  trylock() { flock -n "$@"; }
  waitlock() { flock -w 600 "$@"; }
elif command -v lockf >/dev/null 2>&1; then
  trylock() { lockf -s -t 0 "$@"; }
  waitlock() { lockf -s -t 600 "$@"; }
else
  echo "::warning title=cargo target cache::neither flock nor lockf found; using the job's own target/" >&2
  exit 0
fi

here=$(cd "$(dirname "$0")" && pwd)
. "$here/../crate-hashes/manifest-inputs.sh"
. "$here/lib.sh"
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

shared_dir() {
  mkdir -p "$1"
  if [ -n "$gid" ]; then
    chgrp "$gid" "$1"
    chmod 2775 "$1"
  fi
}

shared_file() {
  [ -e "$1" ] || : > "$1"
  if [ -n "$gid" ]; then
    chgrp "$gid" "$1"
    chmod 664 "$1"
  fi
}

free_kb() {
  df -Pk "$root/target" | awk 'NR == 2 {print $4}'
}

prune() {
  local max_kb min_free_kb total n t d kb trash
  max_kb=${BUDGET_KB:-$((BUDGET_GB * 1048576))}
  min_free_kb=$((MIN_FREE_GB * 1048576))
  find "$root/target" -mindepth 1 -maxdepth 1 -name '.trash.*' -exec rm -rf {} + 2>/dev/null || true
  total=$(du -sk "$root/target" | awk '{print $1}')
  [ "$total" -gt "$max_kb" ] || [ "$(free_kb)" -lt "$min_free_kb" ] || return 0
  n=0
  for d in "$root"/target/*/[0-9]*-*/s*; do
    [ -d "$d" ] || continue
    if [ -e "$d/.last-used" ]; then t=$(mtime "$d/.last-used"); else t=$(mtime "$d"); fi
    echo "$t $d"
  done | sort -n | while read -r t d; do
    [ "$total" -gt "$max_kb" ] || [ "$(free_kb)" -lt "$min_free_kb" ] || break
    kb=$(du -sk "$d" | awk '{print $1}')
    n=$((n + 1))
    trash="$root/target/.trash.$$.$n"
    if trylock "$d/.lock" mv "$d" "$trash" 2>/dev/null && [ -d "$trash" ]; then
      rm -rf "$trash"
      total=$((total - kb))
      echo "pruned (cache over ${BUDGET_GB}G or under ${MIN_FREE_GB}G free): ${d#"$root"/}" >&2
    fi
  done
}

toolchain=$(rustc -V | awk '{print $2}')
triple=${TRIPLE:-$(rustc -vV | sed -n 's/^host: //p')}
scope=$(slug "$REPO")
tvar=$(printf '%s' "$triple" | tr 'a-z-' 'A-Z_')
lvar="CARGO_TARGET_${tvar}_LINKER" rvar="CARGO_TARGET_${tvar}_RUSTFLAGS"
# Linker, rustflags and debuginfo get their own slot so flipping one never reuses artifacts built under another.
flags="${RUSTFLAGS:-}${CARGO_ENCODED_RUSTFLAGS:-}${!lvar:-}${!rvar:-}${CARGO_PROFILE_DEV_DEBUG:-}${CARGO_PROFILE_TEST_DEBUG:-}"
[ -z "$flags" ] || flags=-$(printf '%s\n' "${RUSTFLAGS:-}" "${CARGO_ENCODED_RUSTFLAGS:-}" "${!lvar:-}" "${!rvar:-}" \
  "${CARGO_PROFILE_DEV_DEBUG:-}" "${CARGO_PROFILE_TEST_DEBUG:-}" | cksum | awk '{print $1}')
prefix=$(slug "$toolchain-$triple-$PROFILE$flags")
zig_versions() {
  case "$triple" in x86_64-unknown-linux-gnu | *-apple-darwin) return 0 ;; esac
  command -v cargo-zigbuild >/dev/null 2>&1 || return 0
  cargo-zigbuild --version 2>/dev/null || true
  zig version 2>/dev/null || true
}
inputs=$(
  [ ! -f Cargo.lock ] || strip_versions Cargo.lock < ./Cargo.lock
  { git ls-files -s -- Cargo.toml '*/Cargo.toml' .cargo/config.toml 2>/dev/null || true; } | manifest_inputs
  env | grep -E '^(CARGO_PROFILE_[A-Z0-9_]+|RELEASE_FEATURES|RELEASE_NO_DEFAULT_FEATURES)=' | sort || true
  zig_versions
)
lock=""
[ -z "$inputs" ] || lock=-lock$(printf '%s\n' "$inputs" | cksum | awk '{print $1}')
key="$prefix$lock"
base="$root/target/$scope/$key"
branch=${BRANCH:-}
default_branch=${DEFAULT_BRANCH:-main}

if [ "${1:-}" = __prune ]; then
  prune
  exit 0
fi

empty() {
  find "$1" -mindepth 1 -maxdepth 1 ! -name .lock ! -name .last-used ! -name .branch -exec rm -rf {} +
}

copy_into() {
  cp -a "$1/." "$2/" && return 0
  empty "$2"
  echo "copy from ${1#"$root"/} failed; emptied ${2#"$root"/}" >&2
  return 3
}

if [ "${1:-}" = __copy ]; then
  copy_into "$2" "$3"
  exit $?
fi

shared_dir "$root/target"
shared_dir "$root/target/$scope"
shared_dir "$base"
shared_file "$base/.orca-quota-ok"
shared_file "$root/target/.prune.lock"
waitlock "$root/target/.prune.lock" /bin/bash "$0" __prune >&2 \
  || echo "::warning title=cargo target cache::prune under $root failed; continuing" >&2

rank() {
  local last
  last=$(cat "$base/s$1/.branch" 2>/dev/null || true)
  if [ -n "$branch" ] && [ "$last" = "$branch" ]; then
    echo 0
  elif [ "$last" = "$default_branch" ]; then
    echo 1
  else
    echo 2
  fi
}

built() {
  local d
  for d in "$1"/*; do
    [ ! -e "$d" ] || return 0
  done
  return 1
}

seed() {
  local slot=$1 t d rc prebuilt
  for d in "$root/target/$scope/$prefix"/s* "$root/target/$scope/$prefix"-lock*/s*; do
    built "$d" || continue
    case "$d" in "$base"/*) continue ;; esac
    t=$(mtime "$d/.last-used" 2>/dev/null || mtime "$d")
    [ "$(cat "$d/.branch" 2>/dev/null || true)" = "$default_branch" ] && t=$((t + 1000000000))
    echo "$t $d"
  done | sort -rn | while read -r t d; do
    rc=0
    trylock "$d/.lock" /bin/bash "$0" __copy "$d" "$slot" || rc=$?
    case "$rc" in
      0) echo "seeded from ${d#"$root"/}" >&2; break ;;
      3) ;;
      *) echo "donor ${d#"$root"/} busy" >&2 ;;
    esac
  done
  built "$slot" && return 0
  prebuilt=${CI_PREBUILT_TARGET:-}
  [ -n "$prebuilt" ] && [ -d "$prebuilt" ] || return 0
  copy_into "$prebuilt" "$slot" || return 0
  echo "seeded from the prebuilt dependencies at $prebuilt" >&2
  if prebuilt_warm "$prebuilt"; then : > "$warm"; fi
}

take() {
  local slot=$1
  if [ "$(cat "$slot/.complete" 2>/dev/null || true)" = "$key" ]; then
    : > "$warm"
  elif ! built "$slot"; then
    seed "$slot"
  fi
  rm -f "$slot/.complete"
}

warm="$HOLD/.cargo-target-cache.warm"
rm -f "$warm"
ready="$HOLD/.cargo-target-cache.ready.$$"
busy="$HOLD/.cargo-target-cache.busy.$$"
order=$(k=0; while [ "$k" -lt "$slots" ]; do echo "$(rank "$k") $k"; k=$((k + 1)); done | sort -n -k1,1 -k2,2 | awk '{print $2}')
for k in $order; do
  slot="$base/s$k"
  shared_dir "$slot"
  shared_file "$slot/.lock"
  rm -f "$ready" "$busy"
  (
    trylock "$slot/.lock" /bin/sh "$here/hold.sh" "$ready" "$HOLD" "$max_hold" "$poll" || : > "$busy"
  ) </dev/null >/dev/null 2>&1 &
  i=0
  while [ ! -e "$ready" ] && [ ! -e "$busy" ] && [ "$i" -lt 300 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if [ -e "$ready" ]; then
    rm -f "$ready"
    take "$slot"
    touch "$slot/.last-used"
    [ -z "$branch" ] || printf '%s\n' "$branch" > "$slot/.branch"
    echo "slot s$k of ${base#"$root"/}" >&2
    echo "$slot"
    exit 0
  fi
  echo "slot s$k busy" >&2
done
echo "::notice title=cargo target cache::all $slots slots of ${base#"$root"/} are in use; using the job's own target/" >&2
