#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/registry-compiles.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0
is() {
  if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: want '$3', got '$2'" >&2; fail=1; fi
}
rc() { CARGO_TARGET_CACHE_WARM=$1 bash "$script" "$2" >/dev/null 2>&1 && echo 0 || echo 1; }

printf '\033[1m\033[92m   Compiling\033[0m orca v0.2.26 (/src/orca)\n   Compiling dep v1.0.0 (https://git.example/dep#abc)\n    Finished release\n' > "$work/local"
printf '   Compiling orca v0.2.26 (/src/orca)\n\033[1m\033[92m   Compiling\033[0m serde v1.0.228\n' > "$work/registry"
is 'workspace and git crates pass a warm cache' "$(rc true "$work/local")" 0
is 'a registry crate fails a warm cache' "$(rc true "$work/registry")" 1
is 'a registry crate passes without a warm cache' "$(rc '' "$work/registry")" 0

exit "$fail"
