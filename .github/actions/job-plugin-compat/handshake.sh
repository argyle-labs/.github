#!/usr/bin/env bash
# Trusted harness, run as root in a fresh handshake container: sideload each
# bin in the root-owned dir $1 (bins.json lists them) into a throwaway orca
# daemon run as `plug`, and confirm through the trusted binary that the daemon
# loaded it. Every query is bracketed by checks that the port is still held by
# the sockets the daemon root started listened on. Writes handshake = pass|fail to GITHUB_OUTPUT;
# exits 1 on fail.
set -euo pipefail
umask 022

: "${ORCA_VERSION:?}" "${ORCA_BIN:?}" "${ORCA_SHA256:?}" "${GITHUB_OUTPUT:?}"
bins=$1
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=sandbox.sh
. "$here/sandbox.sh"

jq() { /usr/bin/jq "$@"; }
curl() { /usr/bin/curl "$@"; }
handshake=fail
base=/run/plugin-compat
daemon_pid="" daemon_inodes="" daemon_started="" port=""

trap 'reap || true' EXIT

orca_unchanged() {
  [ "$(/usr/bin/sha256sum "$ORCA_BIN" | /usr/bin/cut -d' ' -f1)" = "$ORCA_SHA256" ] \
    || { echo "::error::orca binary changed since its checksum was verified"; return 1; }
}

# Inodes of the sockets listening on $port, from this namespace's tables.
listener_inodes() {
  /usr/bin/awk -v p=":$(printf '%04X' "$port")" 'NR > 1 && $4 == "0A" && substr($2, length($2) - 4) == p { print $10 }' \
    /proc/net/tcp /proc/net/tcp6 2> /dev/null | /usr/bin/sort -u | /usr/bin/tr '\n' ' '
}

uid_of() { /usr/bin/awk '/^Uid:/ { print $2 }' "/proc/$1/status" 2> /dev/null; }
started() { /usr/bin/awk '{ print $22 }' "/proc/$1/stat" 2> /dev/null; }
argv() { /usr/bin/tr '\0' ' ' < "/proc/$1/cmdline" 2> /dev/null; }

# Root here lacks CAP_SYS_PTRACE, so another uid's /proc/<pid>/fd and exe are
# unreadable. Instead the port must still be held by exactly the sockets the
# daemon listened on when it was the only plug process, and the daemon must be
# the same process: a rebind after killing it makes a new socket.
daemon_holds_port() {
  local now p
  now=$(listener_inodes)
  if [ "$now" != "$daemon_inodes" ] || [ "$(started "$daemon_pid")" != "$daemon_started" ] \
    || [ "$(uid_of "$daemon_pid")" != "$PLUG_UID" ] || [ "$(argv "$daemon_pid")" != "$ORCA_BIN daemon " ]; then
    echo "::error title=handshake::port $port is not held by the daemon root started (pid $daemon_pid, sockets $daemon_inodes; now ${now:-none})"
    for p in /proc/[0-9]*; do
      [ "$(uid_of "${p#/proc/}")" = "$PLUG_UID" ] && echo "  plug pid ${p#/proc/}: $(quoted "$(argv "${p#/proc/}")")"
    done
    return 1
  fi
}

plug_orca() {
  local rc=0
  orca_unchanged || return 1
  (cd "$daemon_dir" && sandbox ORCA_HOME="$daemon_dir/home" ORCA_HTTP_PORT="$port" ORCA_HTTPS_PORT=$((port + 1)) \
    ORCA_MESH_PORT=$((port + 2)) /usr/bin/timeout -k 5 180 "$ORCA_BIN" "$@" < /dev/null) > "$plug_log" 2>&1 || rc=$?
  plug_output < "$plug_log"
  return "$rc"
}

# orca as root, from a root-owned home holding only the daemon's loopback
# token, against a port the daemon is checked to hold before and after.
trusted_orca() {
  local out rc=0
  orca_unchanged && daemon_holds_port || return 1
  out=$(ORCA_HOME="$query_home" ORCA_HTTP_PORT="$port" ORCA_HTTPS_PORT=$((port + 1)) ORCA_MESH_PORT=$((port + 2)) \
    /usr/bin/timeout -k 5 60 "$ORCA_BIN" "$@" < /dev/null 2> /dev/null) || rc=$?
  daemon_holds_port || return 1
  printf '%s' "$out"
  return "$rc"
}

# The probe (`--file` without `--name`) refuses to install and reports the
# declared name; the pass is the real sideload under that name, then the
# daemon reporting it loaded to the trusted binary.
install_and_verify() {
  local bin=$1 want=$2 declared detail status tools listed
  echo "probing $bin"
  plug_orca plugin create --action install --file "$bins/$bin" --execute || true
  declared=$(/usr/bin/sed -n "s/.*declares name '\([^']*\)'.*/\1/p" "$plug_log" | /usr/bin/head -n1)
  if [ -z "$declared" ]; then
    echo "::error title=handshake::$bin: orca v$ORCA_VERSION could not read its declared name"
    return 1
  fi
  if [ "$declared" != "$want" ]; then
    echo "::error title=handshake::$bin declares $(quoted "$declared") but its package is '$want'"
    return 1
  fi
  if ! plug_orca plugin create --action install --file "$bins/$bin" --name "$declared" --execute; then
    echo "::error title=handshake::$bin: orca v$ORCA_VERSION refused to install it as '$declared'"
    return 1
  fi
  detail=$(trusted_orca plugin detail "$declared") \
    || { echo "::error title=handshake::$declared: plugin detail failed after install"; return 1; }
  status=$(jq -r '.status // empty' <<< "$detail")
  tools=$(jq -r '.tools | length' <<< "$detail")
  listed=$(trusted_orca plugin list | jq -r --arg n "$declared" '.plugins[] | select(.name == $n) | "\(.status) \(.toolCount)"') \
    || { echo "::error title=handshake::$declared: plugin list failed after install"; return 1; }
  if [ "$status" != loaded ] || [ "$listed" != "loaded $tools" ]; then
    echo "::error title=handshake::$declared not loaded by orca v$ORCA_VERSION (detail: status=$(quoted "$status") tools=$(quoted "$tools"); list: $(quoted "${listed:-absent}"))"
    return 1
  fi
  echo "$declared: installed and loaded by orca v$ORCA_VERSION with $tools tools"
}

# No plug process exists before this, so the one plug process running the
# trusted orca binary as `daemon` is the daemon.
start_daemon() {
  local pids others ready=false token
  [ -z "$(live_plug_processes)" ] || { echo "::error::plug processes exist before the daemon"; return 1; }
  (cd "$daemon_dir" && sandbox /usr/bin/mkdir -m 0700 "$daemon_dir/home")
  port=$((20000 + RANDOM % 20000))
  orca_unchanged || return 1
  (cd "$daemon_dir" && sandbox ORCA_HOME="$daemon_dir/home" ORCA_HTTP_PORT="$port" ORCA_HTTPS_PORT=$((port + 1)) \
    ORCA_MESH_PORT=$((port + 2)) "$ORCA_BIN" daemon < /dev/null > "$query_home/daemon.log" 2>&1) &
  echo "orca v$ORCA_VERSION daemon starting as $PLUG on port $port"
  for _ in $(/usr/bin/seq 1 60); do
    /usr/bin/sleep 1
    pids=$(for p in /proc/[0-9]*; do
      [ "$(uid_of "${p#/proc/}")" = "$PLUG_UID" ] && [ "$(argv "${p#/proc/}")" = "$ORCA_BIN daemon " ] && echo "${p#/proc/}"
    done | /usr/bin/tr '\n' ' ')
    pids=${pids% }
    [ -n "$pids" ] || break
    [[ "$pids" =~ ^[0-9]+$ ]] || { echo "::error::more than one plug orca daemon: $pids"; return 1; }
    daemon_pid=$pids
    if (cd "$daemon_dir" && sandbox /usr/bin/test -s "$daemon_dir/home/secrets/loopback.token") \
      && [ -n "$(listener_inodes)" ] \
      && curl -fs --max-time 2 -o /dev/null "http://127.0.0.1:$port/api/health"; then
      others=$(for p in /proc/[0-9]*; do
        [ "$(uid_of "${p#/proc/}")" = "$PLUG_UID" ] && [ "${p#/proc/}" != "$daemon_pid" ] && echo "${p#/proc/}"
      done | /usr/bin/tr '\n' ' ')
      [ -z "$others" ] || { echo "::error::plug processes besides the daemon at startup: $others"; return 1; }
      daemon_inodes=$(listener_inodes)
      daemon_started=$(started "$daemon_pid")
      ready=true
      break
    fi
  done
  if [ "$ready" != true ]; then
    echo "::error::orca v$ORCA_VERSION daemon did not come up"
    for p in /proc/[0-9]*; do
      [ "$(uid_of "${p#/proc/}")" = "$PLUG_UID" ] && echo "  plug pid ${p#/proc/}: $(quoted "$(argv "${p#/proc/}")")"
    done
    /usr/bin/tail -n 40 "$query_home/daemon.log" | plug_output
    return 1
  fi
  echo "daemon is pid $daemon_pid, listening on sockets $daemon_inodes"
  token=$(cd "$daemon_dir" && sandbox /usr/bin/cat "$daemon_dir/home/secrets/loopback.token" < /dev/null) \
    || { echo "::error::cannot read the daemon's loopback token"; return 1; }
  /usr/bin/install -d -m 0700 "$query_home/secrets"
  (umask 077 && printf '%s' "$token" > "$query_home/secrets/loopback.token")
}

handshake_check() {
  local entries entry rc=0
  mapfile -t entries < <(jq -r '.[] | "\(.bin) \(.package)"' "$bins/bins.json")
  [ "${#entries[@]}" -gt 0 ] || { echo "::error::no bins to handshake"; return 1; }
  start_daemon || return 1
  for entry in "${entries[@]}"; do
    install_and_verify "${entry% *}" "${entry#* }" || rc=1
  done
  echo "final check: the daemon still holds port $port"
  daemon_holds_port || rc=1
  return "$rc"
}

plug_user
reap
/usr/bin/install -d -m 0755 -o root -g root "$base"
daemon_dir=$(/usr/bin/mktemp -d "$base/daemon.XXXXXX")
query_home=$(/usr/bin/mktemp -d "$base/query.XXXXXX")
plug_log=$query_home/plug.log
/usr/bin/chown --no-dereference "$PLUG:$PLUG" "$daemon_dir"
harden "$daemon_dir"
orca_unchanged

rc=0
echo "::group::handshake"
handshake_check || rc=$?
echo "::endgroup::"
reap || rc=1
audit "$daemon_dir" || rc=1
echo "::group::daemon log"
plug_output < "$query_home/daemon.log"
echo "::endgroup::"
[ "$rc" = 0 ] && handshake=pass
printf 'handshake=%s\n' "$handshake" >> "$GITHUB_OUTPUT"
[ "$handshake" = pass ]
