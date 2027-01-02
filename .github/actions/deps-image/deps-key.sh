#!/bin/bash
set -euo pipefail
third_party() {
  cargo tree --locked --prefix none -f '{p} {f}' "$@" | sed -e '/ (\//d' -e 's/ (\*)$//' | LC_ALL=C sort -u
}
third_party --workspace --all-features -e normal,build,dev --target all
for selection; do
  read -r -a args <<< "$selection"
  printf '[%s]\n' "$selection"
  third_party -e normal,build "${args[@]}"
done
python3 - <<'PY'
import json
import tomllib

with open("Cargo.toml", "rb") as manifest:
    root = tomllib.load(manifest)
tables = {name: root.get(name, {}) for name in ("profile", "patch", "replace")}
print(json.dumps(tables, indent=1, sort_keys=True))
PY
