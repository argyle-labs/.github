#!/usr/bin/env bash
# Usage: handshake-version.sh <binary> <expected-version>
# Accepts the plugin's ORCA_PLUGIN_SOCKET connection, reads its Hello frame and
# compares the version it reports. Exits 0 on match, 1 on mismatch or no Hello,
# 2 when the binary cannot run on this host (cross-built target).
set -euo pipefail
bin=$1 want=$2
dir=$(mktemp -d "${RUNNER_TEMP:-/tmp}/hello.XXXXXX")
trap 'rm -rf "$dir"' EXIT
sock="$dir/s"
got=$(perl "$(dirname "$0")/handshake-hello.pl" "$bin" "$sock" 2>/dev/null) || true
case "$got" in
  NOEXEC) exit 2 ;;
  "$want") echo "$bin: handshake version $got"; exit 0 ;;
  *) echo "::error title=handshake version::$(basename "$bin") reports '${got}' in its handshake, expected '${want}'"; exit 1 ;;
esac
