#!/usr/bin/env bash
# Runs plugin code as the unprivileged user `plug`. Sourced by build.sh and
# handshake.sh; `sandbox.sh reap` kills every `plug` process and fails if any
# survive.
set -euo pipefail

PLUG=plug
PLUG_HOME=/home/plug
# Image files extracted from tarballs keep their uid (often 1000), so `plug`
# takes one no image layer uses.
PLUG_UID=59123

plug_user() {
  /usr/bin/id -u "$PLUG" > /dev/null 2>&1 || /usr/sbin/useradd -m -U -u "$PLUG_UID" -d "$PLUG_HOME" -s /usr/sbin/nologin "$PLUG"
  /usr/bin/install -d -m 0700 -o "$PLUG" -g "$PLUG" "$PLUG_HOME" "$PLUG_HOME/tmp" "$PLUG_HOME/.cargo"
}

seed_cargo_home() {
  [ -d "$PLUG_HOME/.cargo/registry" ] || /usr/bin/cp -a /usr/local/cargo/registry "$PLUG_HOME/.cargo/registry"
  /usr/bin/chown -RhP "$PLUG:$PLUG" "$PLUG_HOME/.cargo"
}

cache_sandbox() {
  if [ -n "${SCCACHE_ENDPOINT:-}" ] && [ -n "${SCCACHE_KEY:-}" ]; then
    set -- RUSTC_WRAPPER=/usr/local/bin/sccache SCCACHE_BUCKET=sccache-plugin-compat SCCACHE_ENDPOINT="$SCCACHE_ENDPOINT" \
      SCCACHE_S3_USE_SSL="$(case "$SCCACHE_ENDPOINT" in https://*) echo true ;; *) echo false ;; esac)" SCCACHE_REGION="${SCCACHE_REGION:-garage}" SCCACHE_SERVER_PORT=4227 \
      SCCACHE_IDLE_TIMEOUT=0 SCCACHE_IGNORE_SERVER_IO_ERROR=1 SCCACHE_ERROR_LOG="$PLUG_HOME/tmp/sccache-error.log" \
      AWS_ACCESS_KEY_ID="$SCCACHE_KEY" AWS_SECRET_ACCESS_KEY="${SCCACHE_SECRET:-}" "$@"
  fi
  sandbox "$@"
}

# Plugin code runs with only these variables: no secrets, no GITHUB_*, no
# RUNNER_TEMP. The caller's fast-linker vars and leading KEY=VALUE arguments
# are added to them.
sandbox() {
  local v
  local -a extra=()
  for v in $(compgen -e); do
    case "$v" in CARGO_TARGET_*_LINKER | CARGO_TARGET_*_RUSTFLAGS) extra+=("$v=${!v}") ;; esac
  done
  while [ "$#" -gt 0 ] && [[ "$1" =~ ^[A-Z_][A-Z0-9_]*= ]]; do extra+=("$1"); shift; done
  /usr/bin/setpriv --reuid="$PLUG" --regid="$PLUG" --init-groups --no-new-privs \
    --inh-caps=-all --bounding-set=-all \
    /usr/bin/env -i \
      HOME="$PLUG_HOME" USER="$PLUG" LOGNAME="$PLUG" TMPDIR="$PLUG_HOME/tmp" LANG=C.UTF-8 \
      PATH="/usr/local/cargo/bin:/usr/local/bin:/usr/bin:/bin" \
      RUSTUP_HOME="${RUSTUP_HOME:-/usr/local/rustup}" CARGO_HOME="$PLUG_HOME/.cargo" \
      CARGO_REGISTRIES_GITEA_INDEX="${CARGO_REGISTRIES_GITEA_INDEX:-sparse+https://gitea.scottkey.me/api/packages/argyle-labs/cargo/}" \
      CARGO_TERM_COLOR=always CARGO_INCREMENTAL=0 CARGO_NET_RETRY=10 CARGO_NET_GIT_FETCH_WITH_CLI=true \
      CARGO_HTTP_MULTIPLEXING=false CARGO_HTTP_TIMEOUT=60 \
      CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0 RUSTC_WRAPPER= \
      CARGO_PROFILE_RELEASE_PANIC=unwind CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
      CARGO_PROFILE_RELEASE_OPT_LEVEL=1 CARGO_PROFILE_RELEASE_DEBUG=0 CARGO_PROFILE_RELEASE_STRIP=none \
      CARGO_PROFILE_RELEASE_DEBUG_ASSERTIONS=true CARGO_PROFILE_RELEASE_OVERFLOW_CHECKS=true RUST_TEST_THREADS=2 \
      ${extra[@]+"${extra[@]}"} "$@"
}

# Plugin bytes reach the runner log only through here, fenced by a
# stop-commands token plug never sees. Each line is also prefixed, as the
# reporter registers ##[add-mask] before honouring the fence, and stripped of
# ANSI escapes and control bytes.
plug_output() {
  local token
  token=$(/usr/bin/od -An -N16 -tx1 /dev/urandom | /usr/bin/tr -d ' \n')
  printf '::stop-commands::%s\n' "$token"
  LC_ALL=C /usr/bin/sed -e 's#\x1b\[[0-9;?]*[ -/]*[@-~]##g' -e 's/\t/  /g' -e 's/[[:cntrl:]]//g' \
    | LC_ALL=C /usr/bin/awk '{ print "| " $0 }'
  printf '::%s::\n' "$token"
}

quoted() { printf '%q' "$1"; }

# Everything `plug` may write outside its home and its work dir (the plugin
# checkout or the daemon dir), including /tmp (the runner's RUNNER_TEMP) and
# the IPC mounts under /dev.
writable_by_plug() {
  local plugin=$1
  sandbox /usr/bin/find / \( -path /proc -o -path /sys -o -path /dev -o -path "$PLUG_HOME" -o -path "$plugin" \) -prune \
    -o ! -type l -writable -print 2> /dev/null || true
  sandbox /usr/bin/find /dev/shm /dev/mqueue -writable -print 2> /dev/null || true
}

# Credential-looking files outside package-managed trees: the toolchains and
# their sources name files `*key*` and `*token*` that hold no secret.
credential_files() {
  local plugin=$1
  /usr/bin/find / \( -path /proc -o -path /sys -o -path /dev -o -path /usr/share -o -path /usr/include \
      -o -path /usr/lib -o -path /usr/bin -o -path /usr/sbin -o -path /usr/local/rustup -o -path /usr/local/lib/node_modules \
      -o -path /usr/local/cargo/registry -o -path /var/lib/dpkg -o -path '/opt/zig-*' -o -path "$PLUG_HOME" -o -path "$plugin" \) -prune \
    -o ! -type d \( -iname '*token*' -o -iname '*secret*' -o -iname '*key*' -o -iname '*credential*' -o -iname '*npmrc' -o -iname '.netrc' \) \
    -print 2> /dev/null || true
}

# Paths whose content would hand plug a credential, plus every other user's
# process environment (the runner's node steps hold ACTIONS_RUNTIME_TOKEN).
credential_paths() {
  local plugin=$1 pid
  printf '%s\n' /root /etc/npmrc /usr/etc/npmrc /usr/local/etc/npmrc /etc/sccache /var/run/act \
    /usr/local/cargo/credentials /usr/local/cargo/credentials.toml /usr/local/cargo/config /usr/local/cargo/config.toml
  /usr/bin/find /var/run/act -maxdepth 2 2> /dev/null || true
  credential_files "$plugin"
  for pid in /proc/[0-9]*; do
    [ "$(/usr/bin/awk '/^Uid:/ { print $2 }' "$pid/status" 2> /dev/null)" = "$PLUG_UID" ] || printf '%s\n' "$pid/environ"
  done
}

readable_by_plug() {
  local p
  while IFS= read -r p; do
    [ -e "$p" ] || continue
    if sandbox /usr/bin/test -r "$p" < /dev/null 2> /dev/null; then echo "$p"; fi
  done
}

# Revokes every write and credential read `plug` holds outside its own dirs,
# then fails closed if any remain. /dev/shm and /dev/mqueue stop taking new
# entries from plug and must hold none of its.
harden() {
  local plugin=$1 p
  /usr/bin/chmod 0755 /dev/shm /dev/mqueue 2> /dev/null || true
  writable_by_plug "$plugin" | while IFS= read -r p; do /usr/bin/chmod go-w -- "$p" 2> /dev/null || true; done
  credential_paths "$plugin" | readable_by_plug | while IFS= read -r p; do
    case "$p" in /proc/*) ;; *) /usr/bin/chmod o-rwx -- "$p" 2> /dev/null || true ;; esac
  done
  /usr/bin/chmod 0700 "$HOME"
  audit "$plugin"
}

audit() {
  local plugin=$1 left
  left=$(writable_by_plug "$plugin")
  if [ -n "$left" ]; then
    echo "::error title=sandbox::plug can write:"
    printf '%s\n' "$left" | /usr/bin/head -n 50 | plug_output
    return 1
  fi
  left=$(/usr/bin/find /dev/shm /dev/mqueue -mindepth 1 -user "$PLUG" -print 2> /dev/null || true)
  if [ -n "$left" ]; then
    echo "::error title=sandbox::plug left IPC objects:"
    printf '%s\n' "$left" | /usr/bin/head -n 50 | plug_output
    return 1
  fi
  left=$(credential_paths "$plugin" | readable_by_plug)
  if [ -n "$left" ]; then
    echo "::error title=sandbox::plug can read credential paths:"
    printf '%s\n' "$left" | /usr/bin/head -n 50 | plug_output
    return 1
  fi
  if sandbox /usr/bin/test -r "$HOME"/.; then
    echo "::error title=sandbox::plug can read $HOME"
    return 1
  fi
}

# A repo file root may read: a regular file, not a link or device, under the cap.
safe_read() {
  local p=$1 cap=${2:-65536}
  [ -f "$p" ] && [ ! -L "$p" ] || return 1
  [ "$(/usr/bin/stat -c %s -- "$p")" -le "$cap" ] || { echo "::error::$(quoted "$p") is over $cap bytes" >&2; return 1; }
  /usr/bin/head -c "$cap" -- "$p"
}

# Zombies are already dead; with no reaping init in the container they stay.
live_plug_processes() { { /usr/bin/ps -o stat=,pid=,args= -u "$PLUG" 2> /dev/null || true; } | /usr/bin/awk '$1 !~ /^Z/'; }

reap() {
  local n live
  live=$(live_plug_processes)
  [ -z "$live" ] || { echo "reaping $PLUG processes:"; printf '%s\n' "$live" | /usr/bin/cut -c1-200 | plug_output; }
  for n in $(/usr/bin/seq 1 50); do
    /usr/bin/pkill -KILL -u "$PLUG" 2> /dev/null || true
    if [ -z "$(live_plug_processes)" ]; then
      [ -z "$live" ] || echo "reaped every $PLUG process (after $n)"
      return 0
    fi
    /usr/bin/sleep 0.2
  done
  echo "::error title=sandbox::$PLUG processes survive:"
  live_plug_processes | plug_output
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    reap) /usr/bin/id -u "$PLUG" > /dev/null 2>&1 || exit 0; reap ;;
    *) echo "usage: sandbox.sh reap" >&2; exit 2 ;;
  esac
fi
