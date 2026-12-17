#!/usr/bin/env bash
set -euo pipefail

here=$(realpath "$(dirname "$0")")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1" >&2; fail=1; }
expect() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

crate() {
  mkdir -p "$1/src"
  : > "$1/src/lib.rs"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "2024"\n%s' "$2" "${3:-}" > "$1/Cargo.toml"
}

crate "$tmp/single" single $'\n[lints.clippy]\nlet_underscore_must_use = "deny"\n# kept: describes profile\n\n[profile.release]\nlto = true\n'
if bash "$here/sync.sh" --check "$tmp/single" >/dev/null 2>&1; then bad "drifted crate passed --check"; else ok "drift detected"; fi
bash "$here/sync.sh" "$tmp/single" >/dev/null
if bash "$here/sync.sh" --check "$tmp/single" >/dev/null; then ok "synced crate passes --check"; else bad "synced crate drifts"; fi
expect "single crate uses [lints]" grep -q '^\[lints.clippy\]$' "$tmp/single/Cargo.toml"
expect "trailing comment kept" grep -q '^# kept: describes profile$' "$tmp/single/Cargo.toml"
expect "other tables kept" grep -q '^lto = true$' "$tmp/single/Cargo.toml"
before=$(cat "$tmp/single/Cargo.toml")
bash "$here/sync.sh" "$tmp/single" >/dev/null
expect "sync is idempotent" [ "$before" = "$(cat "$tmp/single/Cargo.toml")" ]

crate "$tmp/ws" root $'\n[workspace]\nmembers = ["member"]\n'
crate "$tmp/ws/member" member $'\n[lints.rust]\nunsafe_code = "allow"\n'
bash "$here/sync.sh" "$tmp/ws" >/dev/null
expect "workspace uses [workspace.lints]" grep -q '^\[workspace.lints.rust\]$' "$tmp/ws/Cargo.toml"
for m in "$tmp/ws/Cargo.toml" "$tmp/ws/member/Cargo.toml"; do
  expect "$(basename "$(dirname "$m")") inherits workspace lints" grep -qx 'workspace = true' "$m"
done
if grep -q 'unsafe_code = "allow"' "$tmp/ws/member/Cargo.toml"; then bad "member override kept"; else ok "member override removed"; fi
if bash "$here/sync.sh" --check "$tmp/ws" >/dev/null; then ok "synced workspace passes --check"; else bad "synced workspace drifts"; fi

exit "$fail"
