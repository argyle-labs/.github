#!/bin/bash
set -euo pipefail
log=${1:?}
crates=$(tr -d '\033' < "$log" | sed -E 's/\[[0-9;]*m//g' | awk '$1 == "Compiling" && NF == 3 { print $2 " " $3 }')
n=$(printf '%s' "$crates" | grep -c . || true)
if [ "${CARGO_TARGET_CACHE_WARM:-}" != true ]; then
  echo "registry crates compiled: $n (no warm dependency cache; not enforced)"
  exit 0
fi
if [ "$n" -gt 0 ]; then
  echo "::error title=warm dependency cache missed::$n registry crates compiled despite a warm image or slot: $(printf '%s' "$crates" | head -n 20 | tr '\n' ',')"
  exit 1
fi
echo "registry crates compiled: 0"
