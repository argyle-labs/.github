#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
boot="$here/../sccache-guard/checksum-bootstrap.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cd "$work"
git init -q
git config user.email t@t
git config user.name t
mkdir -p crates/a
echo 'too-many-arguments-threshold = 7' > clippy.toml
echo 'msrv = "1.80"' > crates/a/.clippy.toml
echo 'fn main() {}' > crates/a/main.rs
git add .
digest() { /bin/bash "$here/clippy-conf-digest.sh" "$work"; }
base=$(digest)
[ "$base" = "$(digest)" ] || fail "digest is not stable"

echo 'fn main() { }' > crates/a/main.rs
[ "$base" = "$(digest)" ] || fail "a non-clippy file moved the digest"
echo 'msrv = "1.81"' > crates/a/.clippy.toml
[ "$base" != "$(digest)" ] || fail "nested .clippy.toml content change kept the digest"
echo 'msrv = "1.80"' > crates/a/.clippy.toml
[ "$base" = "$(digest)" ] || fail "restored content did not restore the digest"
echo 'too-many-arguments-threshold = 8' > clippy.toml
[ "$base" != "$(digest)" ] || fail "root clippy.toml change kept the digest"
echo 'too-many-arguments-threshold = 7' > clippy.toml
mkdir -p crates/b && echo 'msrv = "1.80"' > crates/b/clippy.toml && git add crates/b
[ "$base" != "$(digest)" ] || fail "a new clippy.toml kept the digest"
git rm -q --cached crates/b/clippy.toml
git mv crates/a/.clippy.toml crates/.clippy.toml
[ "$base" != "$(digest)" ] || fail "moving a clippy config kept the digest"

probe() { env -u RUSTC_BOOTSTRAP /bin/bash "$boot" /bin/sh -c "printf %s \"\${RUSTC_BOOTSTRAP:-unset}\"" _ "$@"; }
[ "$(probe --crate-name x -Zchecksum-hash-algorithm=blake3)" = 1 ] || fail "joined -Z flag did not bootstrap"
[ "$(probe --crate-name x -Z checksum-hash-algorithm=blake3)" = 1 ] || fail "separate -Z flag did not bootstrap"
[ "$(probe --crate-name build_script_probe --emit=metadata)" = unset ] || fail "a probe without the flag was bootstrapped"
[ "$(probe -Zcrate-attr=feature)" = unset ] || fail "an unrelated -Z flag was bootstrapped"
echo "rust-setup tests passed"
