#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/pick.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo"
printf '#!/bin/sh\nexit 1\n' > "$work/bin/docker"
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH" NAME=org/deps KEY_PATHS="Cargo.lock rust-toolchain.toml" REGISTRY=reg EXTRA=base
cd "$work/repo"
git init -q
fail=0
is() {
  if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: want '$3', got '$2'" >&2; fail=1; fi
}
lockfile() {
  printf '[[package]]\nname = "app"\nversion = "%s"\n\n' "$1"
  printf '[[package]]\nname = "dep"\nversion = "%s"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n' "$2"
}
pick() {
  lockfile "$1" "$2" > Cargo.lock
  git add Cargo.lock
  : > "$work/out"
  GITHUB_OUTPUT="$work/out" SUFFIX=${3:-} bash "$script" >/dev/null
  sed -n "s/^$4=//p" "$work/out"
}

v1=$(pick 0.1.0 1.0.0 '' tag)
is 'a workspace version bump keeps the key' "$(pick 0.2.0 1.0.0 '' tag)" "$v1"
is 'a dependency change gets a new key' "$([ "$(pick 0.2.0 1.1.0 '' tag)" != "$v1" ] && echo yes)" yes
is 'the suffix is appended to the tag' "$(pick 0.1.0 1.0.0 x86_64-unknown-linux-gnu tag)" "$v1-x86_64-unknown-linux-gnu"
is 'the key omits the suffix' "$(pick 0.1.0 1.0.0 x86_64-unknown-linux-gnu key)" "$v1"
is 'the image is the registry reference' "$(pick 0.1.0 1.0.0 '' image)" "reg/org/deps:$v1"
is 'an absent image is missing' "$(pick 0.1.0 1.0.0 '' missing)" true

exit "$fail"
