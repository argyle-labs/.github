#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/update.sh"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
fail=0
is() {
  if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: want '$3', got '$2'" >&2; fail=1; fi
}
mkdir -p "$root/bin"
cat > "$root/bin/cargo" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CARGO_LOG"
[ -z "${CARGO_FAIL:-}" ] || { echo "$CARGO_FAIL" >&2; exit 101; }
if [ "$1 $2" = "update -p" ] && [ "${4:-}" = --precise ] && [[ "$5" =~ ^[0-9a-f]{40}$ ]]; then
  [ -z "${CARGO_DROP:-}" ] || D=$CARGO_DROP perl -0pi -e 's/\n\[\[package\]\]\nname = "\Q$ENV{D}\E"\n[^[]*//' Cargo.lock
  [ -z "${CARGO_NOOP_GIT:-}" ] || exit 0
  sed -i.bak "s|^\(source = \"git+https://github.com/argyle-labs/orca?branch=main#\)[0-9a-f]*\"|\1$5\"|" Cargo.lock
elif [ "$1 $2" = "update -p" ] && [ "${4:-}" = --precise ]; then
  awk -v p="$3" -v v="$5" '/^name = /{n=$3; gsub(/"/,"",n)} /^version = / && n==p {$0="version = \"" v "\""} {print}' Cargo.lock > Cargo.lock.new
  mv Cargo.lock.new Cargo.lock
fi
STUB
chmod +x "$root/bin/cargo"
cp "$root/bin/cargo" "$root/cargo.stub"
export PATH="$root/bin:$PATH" CARGO_LOG="$root/cargo.log"

index="$root/index"
mkdir -p "$index/or/ca"
publish() {
  local crate=$1; shift
  : > "$index/or/ca/$crate"
  for v in "$@"; do
    y=false; case "$v" in *!) y=true; v=${v%!} ;; esac
    printf '{"name":"%s","vers":"%s","yanked":%s}\n' "$crate" "$v" "$y" >> "$index/or/ca/$crate"
  done
}
inline='[dependencies]
plugin-toolkit = { version = ">=0.2.1-rc.47", registry = "gitea", package = "orca-plugin-toolkit", default-features = false }

[build-dependencies]
plugin-toolkit-build = { version = ">=0.2.1-rc.47", registry = "gitea", package = "orca-plugin-toolkit-build" }'
fixture() {
  local dir="$root/$1" deps=${2:-$inline} src=${3:-sparse+file://$index/}
  mkdir -p "$dir"
  printf '[package]\nname = "my-plugin"\nversion = "0.1.0"\n\n%s\n' "$deps" > "$dir/Cargo.toml"
  printf '[[package]]\nname = "my-plugin"\nversion = "0.1.0"\n' > "$dir/Cargo.lock"
  for p in orca-plugin-toolkit orca-plugin-toolkit-build ${EXTRA_LOCK:-}; do
    printf '\n[[package]]\nname = "%s"\nversion = "0.2.1-rc.47"\nsource = "%s"\n' "${p%:*}" "$src" >> "$dir/Cargo.lock"
  done
  echo "$dir"
}
run() {
  : > "$CARGO_LOG"; : > "$root/out"
  (cd "$1" && GITHUB_OUTPUT="$root/out" /bin/bash "$script" >/dev/null)
}
check() {
  local name=$1 want=$2 dir
  dir=$(fixture "$name" "${3:-}")
  run "$dir" && rc=0 || rc=$?
  is "$name: exit 0" "$rc" 0
  is "$name: versions" "$(cat "$root/out")" "versions=orca-plugin-toolkit@$want,orca-plugin-toolkit-build@$want"
  is "$name: manifest pinned" "$(grep -c "= \"=$want\"" "$dir/Cargo.toml")" 2
  is "$name: precise updates" "$(paste -sd';' - < "$CARGO_LOG")" "update -p orca-plugin-toolkit --precise $want;update -p orca-plugin-toolkit-build --precise $want"
}

publish orca-plugin-toolkit 0.2.1-rc.9 0.2.1-rc.47 0.2.1-rc.48 0.2.1-rc.49!
publish orca-plugin-toolkit-build 0.2.1-rc.9 0.2.1-rc.47 0.2.1-rc.48 0.2.1-rc.49!
check same-patch-rc 0.2.1-rc.48

publish orca-plugin-toolkit 0.2.1-rc.47 0.2.2-rc.1 0.2.1-rc.48
publish orca-plugin-toolkit-build 0.2.1-rc.47 0.2.2-rc.1 0.2.1-rc.48
check next-patch-rc 0.2.2-rc.1

publish orca-plugin-toolkit 0.2.1-rc.47 0.2.1 0.2.1-rc.50
publish orca-plugin-toolkit-build 0.2.1-rc.47 0.2.1 0.2.1-rc.50
check stable 0.2.1

dir=$(fixture exact-version)
: > "$root/out"; (cd "$dir" && VERSION=0.2.1-rc.50 GITHUB_OUTPUT="$root/out" /bin/bash "$script" >/dev/null) && rc=0 || rc=$?
is 'exact-version: exit 0' "$rc" 0
is 'exact-version: versions' "$(cat "$root/out")" 'versions=orca-plugin-toolkit@0.2.1-rc.50,orca-plugin-toolkit-build@0.2.1-rc.50'

dir=$(EXTRA_LOCK=orca-contract fixture exact-version-stray)
: > "$root/out"; (cd "$dir" && VERSION=0.2.1-rc.50 GITHUB_OUTPUT="$root/out" /bin/bash "$script" >"$root/err" 2>&1) && rc=0 || rc=$?
is 'exact-version-stray: non-zero exit' "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes
is 'exact-version-stray: names the crate' "$(grep -c 'orca-contract@0.2.1-rc.47' "$root/err")" 1

dir=$(fixture exact-version-unpublished)
: > "$root/out"; (cd "$dir" && VERSION=0.9.9 GITHUB_OUTPUT="$root/out" /bin/bash "$script" >/dev/null 2>&1) && rc=0 || rc=$?
is 'exact-version-unpublished: non-zero exit' "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes

pin_fails() {
  local name=$1 dir=$2 want=$3
  : > "$CARGO_LOG"
  (cd "$dir" && VERSION=0.2.1-rc.50 GITHUB_OUTPUT="$root/out" /bin/bash "$script" >"$root/err" 2>&1) && rc=0 || rc=$?
  is "$name: non-zero exit" "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes
  is "$name: error" "$(grep -c -- "$want" "$root/err")" 1
}

mkdir "$root/exact-no-lock"
pin_fails exact-no-lock "$root/exact-no-lock" 'no Cargo.lock; cannot pin'

dir=$(fixture exact-toolkit-missing)
sed -i.bak '/^name = "orca-plugin-toolkit"$/,+2d' "$dir/Cargo.lock"
pin_fails exact-toolkit-missing "$dir" 'orca-plugin-toolkit is not in Cargo.lock'

dir=$(fixture exact-path)
sed -i.bak '/^source = /d' "$dir/Cargo.lock"
pin_fails exact-path "$dir" 'a path or workspace member, not a registry'

dir=$(fixture exact-git "" "git+https://example.invalid/orca?tag=v1#abc")
pin_fails exact-git "$dir" 'comes from git+https://example.invalid/orca'
is 'exact-git: no cargo calls' "$(cat "$CARGO_LOG")" ''

dir=$(EXTRA_LOCK=orca-contract fixture exact-stray-path)
awk '/^name = "orca-contract"$/{c=1} c && /^source = /{c=0; next} {print}' "$dir/Cargo.lock" > "$dir/Cargo.lock.new"
mv "$dir/Cargo.lock.new" "$dir/Cargo.lock"
sed -i.bak '/^name = "orca-contract"$/{n;s/.*/version = "0.2.1-rc.50"/;}' "$dir/Cargo.lock"
pin_fails exact-stray-path "$dir" 'orca-contract@0.2.1-rc.50 (path)'

dir=$(fixture exact-not-updated)
cat > "$root/bin/cargo" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CARGO_LOG"
STUB
pin_fails exact-not-updated "$dir" 'orca-plugin-toolkit@0.2.1-rc.47,orca-plugin-toolkit-build@0.2.1-rc.47'
cp "$root/cargo.stub" "$root/bin/cargo"

check shorthand 0.2.1 'orca-plugin-toolkit = ">=0.2.1-rc.47"

[build-dependencies.orca-plugin-toolkit-build]
version = ">=0.2.1-rc.47"
registry = "gitea"'

check dotted-package 0.2.1 '[dependencies.plugin-toolkit]
registry = "gitea"
version = ">=0.2.1-rc.47"
package = "orca-plugin-toolkit"

[target."cfg(unix)".build-dependencies.plugin-toolkit-build]
package = "orca-plugin-toolkit-build"
version = ">=0.2.1-rc.47"'

fails() {
  local name=$1 dir
  dir=$(fixture "$name" "${2:-}" "${3:-}")
  run "$dir" 2>/dev/null && rc=0 || rc=$?
  is "$name: non-zero exit" "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes
}

dir=$(fixture git-sourced "" "git+https://example.invalid/orca?tag=v1#abc")
run "$dir" && rc=0 || rc=$?
is 'git-sourced: exit 0' "$rc" 0
is 'git-sourced: plain updates' "$(paste -sd';' - < "$CARGO_LOG")" 'update -p orca-plugin-toolkit;update -p orca-plugin-toolkit-build'
is 'git-sourced: manifest untouched' "$(grep -c '>=0.2.1-rc.47' "$dir/Cargo.toml")" 2

dir=$(fixture registry-git "" "registry+https://example.invalid/index")
run "$dir" && rc=0 || rc=$?
is 'registry+ git index: plain updates' "$(paste -sd';' - < "$CARGO_LOG")" 'update -p orca-plugin-toolkit;update -p orca-plugin-toolkit-build'

rm -f "$index/or/ca/orca-plugin-toolkit-build"
fails absent-404

publish orca-plugin-toolkit-build 0.2.1-rc.47! 0.2.1!
fails all-yanked

publish orca-plugin-toolkit-build 0.2.1-rc.47
dir=$(fixture build-lags)
(cd "$dir" && GITHUB_OUTPUT="$root/out" /bin/bash "$script" >"$root/err" 2>&1) && rc=0 || rc=$?
is 'build-lags: non-zero exit' "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes
is 'build-lags: lockstep error' "$(grep -c 'orca-plugin-toolkit-build has no published (non-yanked) 0.2.1 ' "$root/err")" 1
is 'build-lags: no cargo calls' "$(cat "$CARGO_LOG")" ''

dir=$(fixture toolkit-only 'plugin-toolkit = { version = ">=0.2.1-rc.47", registry = "gitea", package = "orca-plugin-toolkit" }')
sed -i.bak '/orca-plugin-toolkit-build/,+2d' "$dir/Cargo.lock"
run "$dir" && rc=0 || rc=$?
is 'toolkit-only: exit 0' "$rc" 0
is 'toolkit-only: versions' "$(cat "$root/out")" 'versions=orca-plugin-toolkit@0.2.1'

publish orca-plugin-toolkit-build 0.2.1
runtime='[dependencies]
plugin-toolkit = { version = ">=0.2.1-rc.47", registry = "gitea", package = "orca-plugin-toolkit" }
plugin-runtime = { version = "0.2.1-rc.47", registry = "gitea", package = "orca-plugin-runtime" }

[build-dependencies]
plugin-toolkit-build = { version = ">=0.2.1-rc.47", registry = "gitea", package = "orca-plugin-toolkit-build" }'
publish orca-plugin-runtime 0.2.1-rc.47 0.2.1
dir=$(EXTRA_LOCK=orca-plugin-runtime fixture other-orca-crate "$runtime")
run "$dir" && rc=0 || rc=$?
is 'other-orca-crate: exit 0' "$rc" 0
is 'other-orca-crate: versions' "$(cat "$root/out")" 'versions=orca-plugin-toolkit@0.2.1,orca-plugin-toolkit-build@0.2.1,orca-plugin-runtime@0.2.1'
is 'other-orca-crate: manifest pinned' "$(grep -c '= "=0.2.1"' "$dir/Cargo.toml")" 3
is 'other-orca-crate: precise updates' "$(paste -sd';' - < "$CARGO_LOG")" 'update -p orca-plugin-toolkit --precise 0.2.1;update -p orca-plugin-toolkit-build --precise 0.2.1;update -p orca-plugin-runtime --precise 0.2.1'

publish orca-plugin-runtime 0.2.1-rc.47
dir=$(EXTRA_LOCK=orca-plugin-runtime fixture other-orca-crate-lags "$runtime")
(cd "$dir" && GITHUB_OUTPUT="$root/out" /bin/bash "$script" >"$root/err" 2>&1) && rc=0 || rc=$?
is 'other-orca-crate-lags: non-zero exit' "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes
is 'other-orca-crate-lags: lockstep error' "$(grep -c 'orca-plugin-runtime has no published (non-yanked) 0.2.1 ' "$root/err")" 1

fails no-requirement '[dependencies]
serde = "1"'

rejects() {
  local name=$1 dir
  dir=$(fixture "$name")
  run "$dir" 2>"$root/err" && rc=0 || rc=$?
  is "$name: non-zero exit" "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes
  is "$name: non-semver error" "$(grep -c 'non-semver version' "$root/err")" 1
}

publish orca-plugin-toolkit '0.2.1-rc.1\nx'
rejects newline-version

publish orca-plugin-toolkit '0.2.1-rc.1;rm -rf /'
rejects semicolon-version

publish orca-plugin-toolkit 0.2.1
EXTRA_LOCK=orca-plugin-toolkit fails duplicate-lock-entries

CARGO_FAIL="error: package ID specification did not match any packages" fails non-transient-cargo-error
is 'non-transient: single attempt' "$(wc -l < "$CARGO_LOG" | tr -d ' ')" 1

mkdir "$root/member"
cat > "$root/member/Cargo.lock" <<LOCK
[[package]]
name = "orca-plugin-toolkit"
version = "0.2.1"

[[package]]
name = "orca-plugin-toolkit-build"
version = "0.2.1"
LOCK
run "$root/member" && rc=0 || rc=$?
is 'workspace members: exit 0' "$rc" 0
is 'workspace members: empty versions' "$(cat "$root/out")" 'versions='
is 'workspace members: no cargo calls' "$(cat "$CARGO_LOG")" ''

mkdir "$root/nolock"
run "$root/nolock" && rc=0 || rc=$?
is 'no lock: exit 0' "$rc" 0

gitdeps='[dependencies]
plugin-toolkit = { git = "https://github.com/argyle-labs/orca", branch = "main", package = "orca-plugin-toolkit", default-features = false }

[build-dependencies]
plugin-toolkit-build = { git = "https://github.com/argyle-labs/orca", branch = "main", package = "orca-plugin-toolkit-build" }'
old=e0fec0465732cc67f314e544684f68bce4f9c99e
newrepo() {
  git init -q -b main "$root/$1"
  git -C "$root/$1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$2"
  git -C "$root/$1" rev-parse HEAD
}
head=$(newrepo mirror one)
export ORCA_GIT_URL="$root/mirror" ORCA_UPSTREAM_GIT_URL="$root/mirror"
git_run() {
  : > "$CARGO_LOG"; : > "$root/out"
  (cd "$1" && VERSION=${2:-} GITHUB_OUTPUT="$root/out" /bin/bash "$script" >"$root/err" 2>&1)
}
for want in "" 0.2.1; do
  name="git-main${want:+-version}"
  dir=$(EXTRA_LOCK=orca-plugin-macros fixture "$name" "$gitdeps" "git+https://github.com/argyle-labs/orca?branch=main#$old")
  cp "$dir/Cargo.toml" "$root/git-main.toml"
  git_run "$dir" "$want" && rc=0 || rc=$?
  is "$name: exit 0" "$rc" 0
  is "$name: one precise update moves the git source" "$(paste -sd';' - < "$CARGO_LOG")" "update -p orca-plugin-toolkit --precise $head"
  is "$name: lock at main" "$(grep -c "#$head\"" "$dir/Cargo.lock")" 3
  is "$name: versions carry sha" "$(cat "$root/out")" "versions=orca-plugin-toolkit@0.2.1-rc.47#$head,orca-plugin-toolkit-build@0.2.1-rc.47#$head,orca-plugin-macros@0.2.1-rc.47#$head"
  is "$name: manifest untouched" "$(cmp -s "$dir/Cargo.toml" "$root/git-main.toml" && echo same)" same
done
dir=$(EXTRA_LOCK=orca-plugin-macros fixture git-main-drops "$gitdeps" "git+https://github.com/argyle-labs/orca?branch=main#$old")
CARGO_DROP=orca-plugin-macros git_run "$dir" && rc=0 || rc=$?
is 'git main drops a crate: exit 0' "$rc" 0
is 'git main drops a crate: no update for the dropped crate' "$(paste -sd';' - < "$CARGO_LOG")" "update -p orca-plugin-toolkit --precise $head"
is 'git main drops a crate: versions omit it' "$(cat "$root/out")" "versions=orca-plugin-toolkit@0.2.1-rc.47#$head,orca-plugin-toolkit-build@0.2.1-rc.47#$head"

dir=$(fixture git-pinned-sha "$gitdeps" "git+https://github.com/argyle-labs/orca?branch=main#$head")
git_run "$dir" "0.2.1-rc.47#$old" && rc=0 || rc=$?
is 'git pinned sha: exit 0' "$rc" 0
is 'git pinned sha: lock at requested sha' "$(grep -c "#$old\"" "$dir/Cargo.lock")" 2

upstream_head=$(newrepo upstream two)
dir=$(fixture git-mirror-lags "$gitdeps" "git+https://github.com/argyle-labs/orca?branch=main#$old")
ORCA_MIRROR_TRIES=1 ORCA_UPSTREAM_GIT_URL="$root/upstream" git_run "$dir" && rc=0 || rc=$?
is 'git mirror lags: non-zero exit' "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes
is 'git mirror lags: error' "$(grep -c "mirror lags.*$head.*$upstream_head" "$root/err")" 1
is 'git mirror lags: no cargo calls' "$(cat "$CARGO_LOG")" ''

dir=$(fixture git-mirror-missing "$gitdeps" "git+https://github.com/argyle-labs/orca?branch=main#$old")
ORCA_GIT_URL="$root/nope" git_run "$dir" && rc=0 || rc=$?
is 'git mirror unreachable: non-zero exit' "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes

dir=$(fixture git-not-moved "$gitdeps" "git+https://github.com/argyle-labs/orca?branch=main#$old")
CARGO_NOOP_GIT=1 git_run "$dir" && rc=0 || rc=$?
is 'git not moved: non-zero exit' "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes
is 'git not moved: names stale crates' "$(grep -c "orca-plugin-toolkit#$old,orca-plugin-toolkit-build#$old" "$root/err")" 1

dir=$(fixture git-other-branch "$gitdeps" "git+https://github.com/argyle-labs/orca?branch=dev#$old")
: > "$CARGO_LOG"
(cd "$dir" && VERSION=0.2.1 GITHUB_OUTPUT="$root/out" /bin/bash "$script" >/dev/null 2>&1) && rc=0 || rc=$?
is 'git other branch with VERSION: non-zero exit' "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes

exit "$fail"
