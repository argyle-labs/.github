#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/pick.sh"
. "$here/../../lib/test-helpers.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo/app/src" "$work/repo/.cargo"
cat > "$work/bin/docker" <<'STUB'
#!/bin/bash
case "$2 $*" in
  build*)
    for arg; do case "$arg" in type=local,dest=*) dest=${arg#type=local,dest=} ;; esac; done
    exec cargo chef prepare --recipe-path "$dest/recipe.json" >/dev/null 2>&1 ;;
  *--format*) echo sha256:base; exit 0 ;;
esac
[ -n "${SEEDED:-}" ] && case "$4" in *:"$SEEDED") exit 0 ;; esac
exit 1
STUB
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH" NAME=org/deps KEY_PATHS="rust-toolchain.toml .cargo/config.toml" \
  REGISTRY=reg BASE=reg/ci-rust:1 FILE=Dockerfile RECIPE_TARGET=recipe-json CARGO_NET_OFFLINE=true
cd "$work/repo"
git init -q
printf '[workspace]\nmembers = ["app"]\nresolver = "2"\n' > Cargo.toml
manifest() {
  printf '[package]\nname = "app"\nversion = "%s"\nedition = "2021"\n\n[dependencies]\n%s\n' "$1" "$2" > app/Cargo.toml
}
manifest 0.1.0 'serde = "1"'
echo 'pub fn a() {}' > app/src/lib.rs
printf '[toolchain]\nchannel = "1.95.0"\n' > rust-toolchain.toml
printf '[env]\nX = "1"\n' > .cargo/config.toml
git add -A
pick() {
  : > "$work/out"
  GITHUB_OUTPUT="$work/out" SUFFIXES=${2:-} bash "$script" >/dev/null
  sed -n "s/^$1=//p" "$work/out"
}
differs() { [ "$1" != "$2" ] && echo yes || echo no; }

k1=$(pick tag)
echo 'pub fn b() {}' > app/src/lib.rs
is 'a member code-only change keeps the key' "$(pick tag)" "$k1"
manifest 0.2.0 'serde = "1"'
is 'a member version-only change keeps the key' "$(pick tag)" "$k1"
manifest 0.2.0 'serde = { version = "1", features = ["derive"] }'
k2=$(pick tag)
is 'adding a feature changes the key' "$(differs "$k2" "$k1")" yes
manifest 0.2.0 "$(printf 'serde = { version = "1", features = ["derive"] }\nlibc = "0.2"')"
k3=$(pick tag)
is 'adding a dependency changes the key' "$(differs "$k3" "$k2")" yes
printf '[env]\nX = "2"\n' > .cargo/config.toml
git add -A
is 'a cargo config change changes the key' "$(differs "$(pick tag)" "$k3")" yes
is 'the base is pinned by digest' "$(pick base)" reg/ci-rust:1@sha256:base
is 'the suffix is appended to the tag' "$(pick tag x86_64-unknown-linux-gnu)" "$(pick key)-x86_64-unknown-linux-gnu"
is 'the image is the registry reference' "$(pick image)" "reg/org/deps:$(pick key)"
is 'an absent image is missing' "$(pick missing)" true
is 'each suffix maps to its image, empty when absent' "$(pick images 'a b')" '{"a":"","b":""}'
is 'the seed tag is the moving tag of the suffix' "$(pick seed-tag 'a b')" seed-a
is 'the bare seed tag has no suffix' "$(pick seed-tag)" seed
is 'an absent seed builds from scratch' "$(pick seed a)" ""
export SEEDED=seed-a
is 'a published seed is passed as the full reference' "$(pick seed a)" reg/org/deps:seed-a
is 'a seed does not mark the image present' "$(pick missing a)" true
SEEDED=$(pick tag a)
is 'a published image is not missing' "$(pick missing a)" false

exit "$fail"
