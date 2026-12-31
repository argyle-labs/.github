#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/pick.sh"
. "$here/../../lib/test-helpers.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo"
printf '#!/bin/sh\nexit 1\n' > "$work/bin/docker"
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH" NAME=org/deps KEY_PATHS="Cargo.lock Cargo.toml */Cargo.toml .cargo/config.toml" \
  REGISTRY=reg EXTRA=base
cd "$work/repo"
git init -q
pick() {
  lockfile "$1" "$2" > Cargo.lock
  git add Cargo.lock
  : > "$work/out"
  GITHUB_OUTPUT="$work/out" SUFFIXES=${3:-} bash "$script" >/dev/null
  sed -n "s/^$4=//p" "$work/out"
}

v1=$(pick 0.1.0 1.0.0 '' tag)
is 'a workspace version bump keeps the key' "$(pick 0.2.0 1.0.0 '' tag)" "$v1"
is 'a dependency change gets a new key' "$([ "$(pick 0.2.0 1.1.0 '' tag)" != "$v1" ] && echo yes)" yes
is 'the suffix is appended to the tag' "$(pick 0.1.0 1.0.0 x86_64-unknown-linux-gnu tag)" "$v1-x86_64-unknown-linux-gnu"
is 'the key omits the suffix' "$(pick 0.1.0 1.0.0 x86_64-unknown-linux-gnu key)" "$v1"
is 'the image is the registry reference' "$(pick 0.1.0 1.0.0 '' image)" "reg/org/deps:$v1"
is 'an absent image is missing' "$(pick 0.1.0 1.0.0 '' missing)" true
is 'each suffix maps to its image, empty when absent' "$(pick 0.1.0 1.0.0 'a b' images)" '{"a":"","b":""}'
mkdir -p .cargo app
printf '[package]\nname = "app"\nversion = "0.1.0"\n' > app/Cargo.toml
git add app/Cargo.toml
m1=$(pick 0.1.0 1.0.0 '' tag)
printf '[package]\nname = "app"\nversion = "0.2.0"\n' > app/Cargo.toml
git add app/Cargo.toml
is 'a member version bump keeps the key' "$(pick 0.1.0 1.0.0 '' tag)" "$m1"
printf '[profile.release]\nlto = true\n' > Cargo.toml
git add Cargo.toml
m2=$(pick 0.1.0 1.0.0 '' tag)
is 'a profile change gets a new key' "$([ "$m2" != "$m1" ] && echo yes)" yes
printf '[env]\nX = "1"\n' > .cargo/config.toml
git add .cargo/config.toml
is 'a cargo config change gets a new key' "$([ "$(pick 0.1.0 1.0.0 '' tag)" != "$m2" ] && echo yes)" yes

exit "$fail"
