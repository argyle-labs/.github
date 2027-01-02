#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/pick.sh"
. "$here/../../lib/test-helpers.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/home" "$work/repo/app/src" "$work/repo/lib/src" "$work/repo/.cargo"
cat > "$work/bin/docker" <<'STUB'
#!/bin/bash
case "$2 $*" in
  build*)
    for arg; do
      case "$arg" in
        type=local,dest=*) dest=${arg#type=local,dest=} ;;
        deps-image-action=*) action=${arg#deps-image-action=} ;;
      esac
    done
    selections=()
    [ -z "${SELECTION:-}" ] || selections=("$SELECTION")
    exec bash "$action/deps-key.sh" ${selections[@]+"${selections[@]}"} > "$dest/deps-key.txt" ;;
  *--format*) echo "${DIGEST:-sha256:base}"; exit 0 ;;
esac
[ -n "${SEEDED:-}" ] && case "$4" in *:"$SEEDED") exit 0 ;; esac
exit 1
STUB
chmod +x "$work/bin/docker"
crate() {
  local dir="$work/vendor/$1-$2"
  mkdir -p "$dir/src"
  printf '[package]\nname = "%s"\nversion = "%s"\nedition = "2021"\n\n[features]\nextra = []\n' "$1" "$2" > "$dir/Cargo.toml"
  : > "$dir/src/lib.rs"
  echo '{"files":{}}' > "$dir/.cargo-checksum.json"
}
crate alpha 1.0.0
crate alpha 1.1.0
crate beta 1.0.0
printf '[source.crates-io]\nreplace-with = "vendor"\n\n[source.vendor]\ndirectory = "%s"\n' "$work/vendor" > "$work/home/config.toml"
export PATH="$work/bin:$PATH" NAME=org/deps KEY_PATHS="rust-toolchain.toml .cargo/config.toml" \
  REGISTRY=reg BASE=reg/ci-rust:1 FILE=Dockerfile KEY_TARGET=deps-key CARGO_NET_OFFLINE=true CARGO_HOME="$work/home"
cd "$work/repo"
git init -q
workspace() {
  printf '[workspace]\nmembers = ["app", "lib"]\nresolver = "2"\n%s\n' "${1:-}" > Cargo.toml
}
manifest() {
  printf '[package]\nname = "%s"\nversion = "%s"\nedition = "2021"\n\n[dependencies]\n%s\n' "$1" "$2" "$3" > "$1/Cargo.toml"
}
workspace
manifest app 0.1.0 'alpha = "=1.0.0"'
manifest lib 0.1.0 ''
echo 'pub fn a() {}' > app/src/lib.rs
: > lib/src/lib.rs
printf '[toolchain]\nchannel = "1.95.0"\n' > rust-toolchain.toml
printf '[env]\nX = "1"\n' > .cargo/config.toml
git add -A
pick() {
  : > "$work/out"
  cargo generate-lockfile --quiet
  GITHUB_OUTPUT="$work/out" SUFFIXES=${2:-} bash "$script" >/dev/null
  sed -n "s/^$1=//p" "$work/out"
}
differs() { [ "$1" != "$2" ] && echo yes || echo no; }

k1=$(pick tag)
echo 'pub fn b() {}' > app/src/lib.rs
is 'a member code-only change keeps the key' "$(pick tag)" "$k1"
manifest app 0.2.0 'alpha = "=1.0.0"'
is 'a member version-only change keeps the key' "$(pick tag)" "$k1"
manifest app 0.2.0 "$(printf 'alpha = "=1.0.0"\nlib = { path = "../lib" }')"
is 'adding an internal path dependency keeps the key' "$(pick tag)" "$k1"
manifest app 0.2.0 'alpha = { version = "=1.0.0", features = ["extra"] }'
k2=$(pick tag)
is 'adding a feature changes the key' "$(differs "$k2" "$k1")" yes
manifest app 0.2.0 "$(printf 'alpha = { version = "=1.0.0", features = ["extra"] }\nbeta = "1"')"
k3=$(pick tag)
is 'adding a third-party dependency changes the key' "$(differs "$k3" "$k2")" yes
manifest app 0.2.0 "$(printf 'alpha = { version = "=1.1.0", features = ["extra"] }\nbeta = "1"')"
k4=$(pick tag)
is 'changing a third-party version changes the key' "$(differs "$k4" "$k3")" yes
workspace "$(printf '[profile.dev]\ndebug = 0')"
k5=$(pick tag)
is 'a profile change changes the key' "$(differs "$k5" "$k4")" yes
workspace "$(printf '# note\n[profile]\ndev = { debug = 0 }')"
is 'a reformatted profile keeps the key' "$(pick tag)" "$k5"
printf '[env]\nX = "2"\n' > .cargo/config.toml
git add -A
k6=$(pick tag)
is 'a cargo config change changes the key' "$(differs "$k6" "$k5")" yes
is 'a base digest change changes the key' "$(differs "$(DIGEST=sha256:other pick tag)" "$k6")" yes

export SELECTION="-p app --target x86_64-unknown-linux-gnu"
manifest app 0.2.0 'alpha = "=1.0.0"'
manifest lib 0.1.0 'beta = "1"'
s1=$(pick tag)
is 'a selection changes the key' "$(differs "$s1" "$(SELECTION='' pick tag)")" yes
manifest app 0.2.0 "$(printf 'alpha = "=1.0.0"\nlib = { path = "../lib" }')"
is 'an internal edge bringing a present crate into the selection changes the key' "$(differs "$(pick tag)" "$s1")" yes
is 'without the selection that edge keeps the key' "$(SELECTION='' pick tag)" "$(manifest app 0.2.0 'alpha = "=1.0.0"'; SELECTION='' pick tag)"
manifest lib 0.1.0 'alpha = "=1.0.0"'
manifest app 0.2.0 'alpha = "=1.0.0"'
s2=$(pick tag)
manifest app 0.2.0 "$(printf 'alpha = "=1.0.0"\nlib = { path = "../lib" }')"
is 'an internal edge adding nothing third-party to the selection keeps the key' "$(pick tag)" "$s2"
features() {
  manifest app 0.2.0 "$(printf 'alpha = "=1.0.0"\nbeta = { version = "1", optional = true }\n\n[features]\ndefault = [%s]\nfull = ["dep:beta"]' "$1")"
}
features ''
s3=$(pick tag)
features '"full"'
is 'a default-features change altering the selection changes the key' "$(differs "$(pick tag)" "$s3")" yes
unset SELECTION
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
