#!/usr/bin/env bash
set -euo pipefail
f=.cargo/config.toml
[ -f "$f" ] || exit 0
# Only real table headers toggle; array lines starting with `[` must not.
awk '/^[[:space:]]*\[[^=]*\][[:space:]]*(#.*)?\r?$/ { skip = ($0 ~ /^[[:space:]]*\[[[:space:]]*["'\'']?patch["'\'']?[[:space:]]*[].]/) } !skip' "$f" > "$f.tmp"
mv "$f.tmp" "$f"
