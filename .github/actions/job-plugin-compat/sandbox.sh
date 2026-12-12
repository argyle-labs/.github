#!/usr/bin/env bash
# Runs plugin code as the unprivileged user `plug`. Sourced by compat.sh;
# `sandbox.sh reap` kills every `plug` process and fails if any survive.
set -euo pipefail

PLUG=plug
PLUG_HOME=/home/plug

plug_user() {
  id -u "$PLUG" > /dev/null 2>&1 || useradd -m -U -d "$PLUG_HOME" -s /usr/sbin/nologin "$PLUG"
  install -d -m 0700 -o "$PLUG" -g "$PLUG" "$PLUG_HOME" "$PLUG_HOME/tmp" "$PLUG_HOME/.cargo"
}

# Plugin code runs with only these variables: no secrets, no GITHUB_*, no
# RUNNER_TEMP. Leading KEY=VALUE arguments are added to them.
sandbox() {
  local -a extra=()
  while [ "$#" -gt 0 ] && [[ "$1" =~ ^[A-Z_][A-Z0-9_]*= ]]; do extra+=("$1"); shift; done
  setpriv --reuid="$PLUG" --regid="$PLUG" --init-groups --no-new-privs \
    --inh-caps=-all --bounding-set=-all \
    /usr/bin/env -i \
      HOME="$PLUG_HOME" USER="$PLUG" LOGNAME="$PLUG" TMPDIR="$PLUG_HOME/tmp" LANG=C.UTF-8 \
      PATH="/usr/local/cargo/bin:/usr/local/bin:/usr/bin:/bin" \
      RUSTUP_HOME="${RUSTUP_HOME:-/usr/local/rustup}" CARGO_HOME="$PLUG_HOME/.cargo" \
      CARGO_REGISTRIES_GITEA_INDEX="${CARGO_REGISTRIES_GITEA_INDEX:-sparse+https://gitea.scottkey.me/api/packages/argyle-labs/cargo/}" \
      CARGO_TERM_COLOR=always CARGO_INCREMENTAL=0 CARGO_NET_RETRY=10 CARGO_NET_GIT_FETCH_WITH_CLI=true \
      CARGO_HTTP_MULTIPLEXING=false CARGO_HTTP_TIMEOUT=60 \
      CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0 RUSTC_WRAPPER= \
      ${extra[@]+"${extra[@]}"} "$@"
}

# Everything `plug` may write. The temp dirs are sticky, so it cannot touch
# files the harness creates there.
writable_by_plug() {
  local plugin=$1
  sandbox /usr/bin/find / \( -path /proc -o -path /sys -o -path /dev -o -path "$PLUG_HOME" -o -path "$plugin" \
    -o -path /tmp -o -path /var/tmp -o -path /dev/shm -o -path /run/lock -o -path /var/lock \) -prune \
    -o -writable -print 2> /dev/null || true
}

# Revokes every write `plug` holds outside its own dirs, then fails closed
# if any remain or a sticky temp dir is the runner's temp.
harden() {
  local plugin=$1 left p
  for p in "${RUNNER_TEMP:-}" "${GITHUB_ENV:-}" "${GITHUB_OUTPUT:-}" "${GITHUB_PATH:-}" "${GITHUB_STATE:-}" "${GITHUB_STEP_SUMMARY:-}"; do
    [ -n "$p" ] || continue
    case "$(realpath -m "$p")" in
      /tmp|/var/tmp|/dev/shm) echo "::error::$p is a world-writable temp dir"; return 1 ;;
    esac
  done
  writable_by_plug "$plugin" | while IFS= read -r p; do chmod go-w -- "$p" 2> /dev/null || true; done
  chmod 0700 "$HOME"
  left=$(writable_by_plug "$plugin")
  if [ -n "$left" ]; then
    echo "::error title=sandbox::plug can still write:"
    printf '%s\n' "$left" | head -n 50
    return 1
  fi
  if sandbox /usr/bin/test -r "$HOME"/.; then
    echo "::error title=sandbox::plug can read $HOME"
    return 1
  fi
}

reap() {
  local n
  for n in $(seq 1 50); do
    pkill -KILL -u "$PLUG" 2> /dev/null || true
    if ! pgrep -u "$PLUG" > /dev/null 2>&1; then
      [ "$n" = 1 ] || echo "reaped every $PLUG process"
      return 0
    fi
    sleep 0.2
  done
  echo "::error title=sandbox::$PLUG processes survive:"
  ps -o pid,user,args -u "$PLUG" || true
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    reap) id -u "$PLUG" > /dev/null 2>&1 || exit 0; reap ;;
    *) echo "usage: sandbox.sh reap" >&2; exit 2 ;;
  esac
fi
