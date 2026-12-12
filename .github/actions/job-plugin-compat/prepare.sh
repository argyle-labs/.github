#!/usr/bin/env bash
# Runs as `plug` in the plugin checkout: drops local-dev [patch] tables from
# .cargo/config.toml and, with PIN=true, pins the orca crates to VERSION.
set -euo pipefail

f=.cargo/config.toml
if [ -f "$f" ]; then
  awk '/^[[:space:]]*\[[^=]*\][[:space:]]*(#.*)?\r?$/ { skip = ($0 ~ /^[[:space:]]*\[[[:space:]]*["'\'']?patch["'\'']?[[:space:]]*[].]/) } !skip' "$f" > "$f.tmp"
  mv "$f.tmp" "$f"
fi
if [ "$PIN" = true ]; then
  /bin/bash "$(dirname "$0")/../plugin-toolkit-latest/update.sh"
fi
