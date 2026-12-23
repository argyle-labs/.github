#!/usr/bin/env bash
set -euo pipefail

src="$(cd "$(dirname "$0")/../.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R "$src" "$work/gh"
script="$work/gh/actions/crate-hashes/hashes.sh"
mkdir "$work/repo"
cd "$work/repo"
git init -q
git config user.email t@t
git config user.name t

mkdir -p .github/workflows a/src b/src c/src
cat > .github/workflows/ci.yml <<'T'
on: push
env:
  X: "1"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: argyle-labs/.github/.github/actions/ci-pass-cache@main
  other:
    runs-on: ubuntu-latest
    steps:
      - run: echo other
T
cat > Cargo.toml <<'T'
[workspace]
members = ["a", "b", "c"]
resolver = "2"

[workspace.dependencies]
foo = "1"
bar = "1"

[workspace.lints.clippy]
dbg_macro = "warn"

[profile.dev]
debug = 0
T
for c in a b c; do
  printf '[package]\nname = "%s"\nversion = "0.0.0"\nedition = "2021"\n' "$c" > "$c/Cargo.toml"
  echo 'pub fn f() {}' > "$c/src/lib.rs"
done
printf '[dependencies]\nfoo.workspace = true\n' >> a/Cargo.toml
printf '[dependencies]\nbar.workspace = true\n' >> b/Cargo.toml
printf '[dependencies]\nb = { path = "../b" }\n' >> c/Cargo.toml
reg='registry+https://github.com/rust-lang/crates.io-index'
cat > Cargo.lock <<T
version = 4

[[package]]
name = "a"
version = "0.0.0"
dependencies = [
 "foo",
]

[[package]]
name = "b"
version = "0.0.0"
dependencies = [
 "bar",
]

[[package]]
name = "bar"
version = "1.0.0"
source = "$reg"
checksum = "bbbb"

[[package]]
name = "c"
version = "0.0.0"
dependencies = [
 "b",
]

[[package]]
name = "foo"
version = "1.0.0"
source = "$reg"
checksum = "aaaa"
T
git add -A

run() { WORKFLOW_FILE=.github/workflows/ci.yml GITHUB_JOB=build NARROW=true bash "$script"; }
fail=0
edit() {
  local want=$1 label=$2 file=$3 expr=$4 before after c moved=""
  before=$(run)
  perl -0pi -e "$expr" "$file"
  git add -A
  after=$(run)
  for c in a b c; do
    [ "$(jq -r --arg c "$c" '.[$c]' <<< "$before")" = "$(jq -r --arg c "$c" '.[$c]' <<< "$after")" ] || moved+="$c "
  done
  if [ "$moved" = "$want" ]; then
    echo "ok: $label moves ${want:-nothing}"
  else
    echo "FAIL: $label moved '${moved}', want '${want}'" >&2
    fail=1
  fi
}
edit 'a ' 'lock entry only a reaches' Cargo.lock 's/checksum = "aaaa"/checksum = "aaab"/'
edit 'b c ' 'lock entry b and its dependent reach' Cargo.lock 's/checksum = "bbbb"/checksum = "bbbc"/'
edit 'a ' 'workspace dependency only a uses' Cargo.toml 's/^foo = "1"$/foo = "1.0"/m'
edit 'b c ' 'workspace dependency features b uses' Cargo.toml 's/^bar = "1"$/bar = { version = "1", features = ["x"] }/m'
edit 'a b c ' '[profile.dev]' Cargo.toml 's/debug = 0/debug = 1/'
edit 'a b c ' '[workspace.lints]' Cargo.toml 's/dbg_macro = "warn"/dbg_macro = "deny"/'
edit '' "another job's block" .github/workflows/ci.yml 's/echo other/echo changed/'
edit 'a b c ' "the calling job's block" .github/workflows/ci.yml 's/    runs-on: ubuntu-latest\n    steps:\n      - uses/    runs-on: ubuntu-24.04\n    steps:\n      - uses/'
edit 'a b c ' 'top-level env' .github/workflows/ci.yml 's/X: "1"/X: "2"/'
edit 'a ' 'own manifest' a/Cargo.toml 's/edition = "2021"/edition = "2021"\ndescription = "x"/'
edit '' 'an action outside the job closure' "$work/gh/actions/eslint/action.yml" 's/\z/\n# changed\n/'
edit 'a b c ' 'an action inside the job closure' "$work/gh/actions/ci-pass-cache/s3.sh" 's/\z/\n# changed\n/'

mkdir -p d/src
printf '[package]\nname = "d"\nversion = "0.0.0"\nedition = "2021"\n' > d/Cargo.toml
echo 'pub fn f() {}' > d/src/lib.rs
before=$(run)
perl -0pi -e 's/members = \["a", "b", "c"\]/members = ["a", "b", "c", "d"]/' Cargo.toml
printf '\n[[package]]\nname = "d"\nversion = "0.0.0"\n' >> Cargo.lock
git add -A
after=$(run)
if [ "$(jq -c '{a, b, c}' <<< "$before")" = "$(jq -c '{a, b, c}' <<< "$after")" ] && [ "$(jq -r .d <<< "$after")" != null ]; then
  echo "ok: a new member moves no existing crate"
else
  echo "FAIL: adding member d moved existing crates" >&2
  fail=1
fi

expect_fail() {
  local label=$1 err=$2 errs
  shift 2
  if errs=$("$@" 2>&1 >/dev/null); then
    echo "FAIL: $label should fail" >&2
    fail=1
  elif [[ "$errs" == *"$err"* ]]; then
    echo "ok: $label (fail)"
  else
    echo "FAIL: $label failed without '$err': $errs" >&2
    fail=1
  fi
}
expect_fail 'no GITHUB_JOB' 'narrow needs GITHUB_JOB' env -u GITHUB_JOB WORKFLOW_FILE=.github/workflows/ci.yml NARROW=true bash "$script"
expect_fail 'unknown job' "workflow has no job 'nope'" env WORKFLOW_FILE=.github/workflows/ci.yml GITHUB_JOB=nope NARROW=true bash "$script"
expect_fail 'job without shared actions' 'no shared actions' env WORKFLOW_FILE=.github/workflows/ci.yml GITHUB_JOB=other NARROW=true bash "$script"
perl -0pi -e 's/ "foo",\n/ "foo 9.9.9",\n/' Cargo.lock
git add -A
expect_fail 'unresolvable lock dependency' 'resolves to 0 packages' run
exit "$fail"
