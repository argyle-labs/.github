#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/complete.sh"
. "$here/../../lib/test-helpers.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
rc() { CARGO_TARGET_CACHE_WARM=$1 bash "$script" "$2" "${3:-}" >/dev/null 2>&1 && echo 0 || echo 1; }

printf '\033[1m\033[92m   Compiling\033[0m orca v0.2.26 (/src/orca)\n   Compiling dep v1.0.0 (https://git.example/dep#abc)\n    Finished release\n' > "$work/local"
printf '   Compiling orca v0.2.26 (/src/orca)\n\033[1m\033[92m   Compiling\033[0m serde v1.0.228\n' > "$work/registry"
printf '%s\n' "   Compiling toolkit v0.3.0 (registry \`gitea\`)" > "$work/alt"
is 'workspace and git crates pass a warm cache' "$(rc true "$work/local")" 0
is 'a registry crate fails a warm cache' "$(rc true "$work/registry")" 1
is 'an alternate-registry crate fails a warm cache' "$(rc true "$work/alt")" 1
is 'a registry crate passes without a warm cache' "$(rc '' "$work/registry")" 0
is 'a registry crate only warns for musl' "$(rc true "$work/registry" x86_64-unknown-linux-musl)" 0
is 'a registry crate passes when enforcement is off' "$(CARGO_TARGET_CACHE_ENFORCE=false rc true "$work/registry")" 0
mkdir -p "$work/target/org/1.0-key/s0"
CARGO_TARGET_CACHE_SLOT="$work/target/org/1.0-key/s0" bash "$script" "$work/local" >/dev/null
is 'a finished build marks its slot complete with the key' "$(cat "$work/target/org/1.0-key/s0/.complete")" 1.0-key

exit "$fail"
