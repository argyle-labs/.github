#!/bin/bash
set -euo pipefail
log=${1:?}
target=${2:-}
slot=${CARGO_TARGET_CACHE_SLOT:-}
if [ -n "$slot" ] && [ -d "$slot" ]; then
  key=${slot%/s*}
  printf '%s\n' "${key##*/}" > "$slot/.complete"
fi
crates=$(tr -d '\033' < "$log" | sed -E 's/\[[0-9;]*m//g' \
  | awk '$1 == "Compiling" && (NF == 3 || $4 ~ /^\(registry/) { print $2 " " $3 }')
n=$(printf '%s' "$crates" | grep -c . || true)
if [ "${CARGO_TARGET_CACHE_WARM:-}" != true ] || [ "${CARGO_TARGET_CACHE_ENFORCE:-true}" != true ]; then
  echo "registry crates compiled: $n (not enforced: no warm dependency cache)"
  exit 0
fi
if [ "$n" -eq 0 ]; then
  echo "registry crates compiled: 0"
  exit 0
fi
msg="$n registry crates compiled despite a warm image or slot: $(printf '%s' "$crates" | head -n 20 | tr '\n' ',')"
case "$target" in
  *-musl)
    echo "::warning title=warm dependency cache missed::$msg (musl: warn-only until a green release proves the fingerprints)"
    ;;
  *)
    echo "::error title=warm dependency cache missed::$msg"
    exit 1
    ;;
esac
