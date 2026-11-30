#!/bin/bash
set -uo pipefail
# Starts an sccache server on a free port in 4400-4499, never the shared
# default, and prints the port. A port taken between probe and start is retried.
to=$(command -v timeout || command -v gtimeout || true)
busy() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
for ((try = 0; try < 5; try++)); do
  port=$((4400 + RANDOM % 100))
  for ((n = 0; n < 100; n++)); do
    busy "$port" || break
    port=$((4400 + (port - 4399) % 100))
  done
  busy "$port" && exit 1
  if SCCACHE_SERVER_PORT=$port ${to:+$to 60} sccache --start-server >&2; then
    echo "$port"
    exit 0
  fi
  busy "$port" || exit 1
done
exit 1
