#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/hashes.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
git init -q
git config user.email t@t
git config user.name t

mkdir -p .github/workflows a/src b/src c/src d/src shared/assets migrations
echo 'on: push' > .github/workflows/ci.yml
cat > Cargo.toml <<'T'
[workspace]
members = ["a", "b", "c", "d"]
resolver = "2"

[workspace.package]
version = "0.0.0"
T
for c in a b c; do
  printf '[package]\nname = "%s"\nversion = "0.0.0"\nedition = "2021"\n' "$c" > "$c/Cargo.toml"
done
printf '[package]\nname = "d"\nversion.workspace = true\nedition = "2021"\n' > d/Cargo.toml
printf '[dependencies]\na = { path = "../a", version = "=0.0.0", optional = true }\n[dev-dependencies]\nb = { path = "../b" }\n' >> c/Cargo.toml
echo 'pub const X: u8 = 1;' > shared/x.rs
echo 'one' > shared/assets/one.txt
echo '-- m' > migrations/0001.sql
echo 'include!("../../shared/x.rs");' > a/src/lib.rs
# shellcheck disable=SC2016 # literal variable names
echo 'static D: Dir = include_dir!("$CARGO_MANIFEST_DIR/../shared/assets");' > b/src/lib.rs
echo 'static M: Migrator = sqlx::migrate!("../migrations");' > c/src/lib.rs
echo 'include!(concat!(env!("OUT_DIR"), "/gen.rs"));' > d/src/lib.rs
git add -A
cargo generate-lockfile -q --offline
git add -A

run() { bash "$script"; }
fail=0
check() {
  local crate=$1 file=$2 before after
  before=$(run | jq -r --arg c "$crate" '.[$c]')
  echo changed >> "$file"
  git add -A
  after=$(run | jq -r --arg c "$crate" '.[$c]')
  if [ "$before" = "$after" ]; then
    echo "FAIL: $crate hash ignores $file" >&2
    fail=1
  else
    echo "ok: $crate tracks $file"
  fi
}
check a shared/x.rs
before=$(run)
echo '// one-crate change' >> a/src/lib.rs
git add -A
changed=$(jq -rn --argjson b "$before" --argjson a "$(run)" '[$a | keys[] | select($a[.] != $b[.])] | join(" ")')
if [ "$changed" = "a c" ]; then
  echo "ok: a one-crate change selects it and its dependents"
else
  echo "FAIL: a one-crate change selected '$changed', want 'a c'" >&2
  fail=1
fi
before=$(run)
echo 'jobs: {}' >> .github/workflows/ci.yml
git add -A
if [ "$before" = "$(run)" ]; then
  echo "ok: a workflow change keeps every crate hash"
else
  echo "FAIL: a workflow change moved crate hashes" >&2
  fail=1
fi
check b shared/assets/one.txt
check c migrations/0001.sql
check c a/src/lib.rs
check c b/src/lib.rs

expect() {
  local want=$1 name=$2 got=pass err="" errs
  shift 2
  if [ "$want" = fail ]; then
    err=$1
    shift
  fi
  printf '%s\n' "$@" > d/src/lib.rs
  git add -A
  errs=$(run 2>&1 >/dev/null) || got=fail
  if [ "$got" = "$want" ] && [[ "$errs" == *"$err"* ]]; then
    echo "ok: $name ($want)"
  else
    echo "FAIL: $name should $want [$err], got $got: $errs" >&2
    fail=1
  fi
}
expect fail 'unresolvable include!' "embeds '../../shared/missing.rs' but it is not a tracked file" 'include!("../../shared/missing.rs");'
expect pass 'commented-out embed' \
  'let s = 1; // include_str!("../../nope/x")' \
  '/* include_str!("../../nope/x") */' \
  'const R: &str = r#"include_str!("../../nope/x")"#;'
echo generated > d/src/gen.txt
expect pass 'in-crate untracked include' 'const G: &str = include_str!("gen.txt");'
rm d/src/gen.txt
# shellcheck disable=SC2016 # literal variable names
expect fail 'env!("CARGO_MANIFEST_DIR") include' 'uses env!() in an include path' 'include!(concat!(env!("CARGO_MANIFEST_DIR"), "/../shared/x.rs"));'
expect fail 'unclosed multi-line embed' 'parentheses never close' 'const X: &str = include_str!(' '  "../../shared/x.rs"'
expect fail 'multi-line non-literal embed' 'has a non-literal embed' 'const X: &str = include_str!(' '  PATH);'
expect pass 'multi-line OUT_DIR include' 'include!(concat!(' '    env!("OUT_DIR"),' '    "/gen.rs"' '));'
expect pass 'multi-line block comment embed' '/*' '  include_str!("../../nope/x")' '*/' 'const Y: u8 = 1;'

echo raw > shared/raw.txt
echo hashed > shared/hashed.txt
echo multi > shared/multi.txt
echo bytes > shared/bytes.txt
printf '%s\n' 'const A: &str = include_str!(r"../../shared/raw.txt");' \
  'const B: &str = include_str!(r#"../../shared/hashed.txt"#);' \
  'const C: &str = include_str!(' '  "../../shared/multi.txt"' ');' \
  'const D: (&[u8], &str) = (br"x\", include_str!("../../shared/bytes.txt"));' > d/src/lib.rs
git add -A
check d shared/raw.txt
check d shared/hashed.txt
check d shared/multi.txt
check d shared/bytes.txt

echo star > shared/star.txt
printf '%s\n' 'const P: &str = "assets/*";' 'const S: &str = include_str!("../../shared/star.txt");' '/* c */' > d/src/lib.rs
git add -A
check d shared/star.txt
echo slash > shared/slash.txt
printf '%s\n' '// see dir/*' 'const S: &str = include_str!("../../shared/slash.txt");' '/* c */' > d/src/lib.rs
git add -A
check d shared/slash.txt
echo paren > shared/paren.txt
printf '%s\n' 'const S: (&str, &str) = (include_str!(' '  "../../shared/paren.txt"), "(");' 'const T: u8 = 0;' > d/src/lib.rs
git add -A
check d shared/paren.txt
echo spec > shared/spec.json
echo other > shared/other.txt
printf '%s\n' 'const S: &str = include_str!("../../shared/spec.json");' > d/src/lib.rs
git add -A
check d shared/spec.json
before=$(run | jq -r .d)
echo changed >> shared/other.txt
git add -A
if [ "$before" = "$(run | jq -r .d)" ]; then
  echo "ok: include_str! tracks its file, not its siblings"
else
  echo "FAIL: d hash moved for a sibling of its include_str! file" >&2
  fail=1
fi
mkdir -p cfg
printf '%s\n' '{"linux":{"a":{"l":{"x":1}},"b":{"l":{"y":1}}},"macos":{"a":{"l":{"x":2}}}}' > cfg/baseline.json
git add -A
# shellcheck disable=SC2016 # literal jq variable
slice_run() { SLICES='cfg/baseline.json: [.[][$crate]]' run; }
slice_edit() {
  local want=$1 edit=$2 before after c moved=""
  before=$(slice_run)
  jq -c "$edit" cfg/baseline.json > cfg/baseline.tmp && mv cfg/baseline.tmp cfg/baseline.json
  git add -A
  after=$(slice_run)
  for c in a b c d; do
    [ "$(jq -r --arg c "$c" '.[$c]' <<< "$before")" = "$(jq -r --arg c "$c" '.[$c]' <<< "$after")" ] || moved+="$c "
  done
  if [ "$moved" = "$want" ]; then
    echo "ok: slice edit '$edit' moves only: ${want:-none}"
  else
    echo "FAIL: slice edit '$edit' moved '${moved}', want '${want}'" >&2
    fail=1
  fi
}
if [ "$(run)" = "$(SLICES='' run)" ]; then
  echo "ok: no slices leaves hashes unchanged"
else
  echo "FAIL: empty slices changed hashes" >&2
  fail=1
fi
slice_edit 'a ' '.linux.a.l.x = 5'
slice_edit 'a ' '.macos.a.l.z = 1'
slice_edit 'b ' '.linux.b.l.y = 7'
slice_edit 'c ' '.linux.c = {"l":{"w":1}}'
slice_edit '' '.linux.zz = {"l":{"w":1}}'
before=$(run)
echo '{"other": 1}' > cfg/unsliced.json
git add -A
slice_edit '' '.'
if [ "$before" = "$(run)" ]; then
  echo "ok: untracked-by-slice file outside crates moves nothing"
else
  echo "FAIL: a file no crate names moved hashes" >&2
  fail=1
fi
slices_expect_fail() {
  local name=$1 slices=$2 err=$3 errs
  if errs=$(SLICES=$slices run 2>&1 >/dev/null); then
    echo "FAIL: $name should fail" >&2
    fail=1
  elif [[ "$errs" == *"$err"* ]]; then
    echo "ok: $name (fail)"
  else
    echo "FAIL: $name failed without '$err': $errs" >&2
    fail=1
  fi
}
slices_expect_fail 'untracked slice path' 'cfg/missing.json: .' 'is not a tracked file'
slices_expect_fail 'slice line without filter' 'cfg/baseline.json:' 'slices line is not'
slices_expect_fail 'failing slice filter' 'cfg/baseline.json: error("x")' 'slices filter'

filler=()
for _ in $(seq 1500); do filler+=('const Z: u8 = 0;'); done
t0=$(date +%s)
expect fail 'unclosed embed before 1500 lines' 'parentheses never close' 'const X: &str = include_str!(' ${filler[@]+"${filler[@]}"}
if [ $(($(date +%s) - t0)) -ge 5 ]; then
  echo "FAIL: unclosed embed took $(($(date +%s) - t0))s" >&2
  fail=1
fi
printf '%s\n' 'pub const D: u8 = 0;' > d/src/lib.rs
git add -A
shared_copy=$(mktemp -d)
cp -R "$(dirname "$script")/../.." "$shared_copy/gh"
copied="$shared_copy/gh/actions/crate-hashes/hashes.sh"
copy_run() { bash "$copied"; }
actions_check() {
  local name=$1 file=$2 want=$3 before after
  before=$(copy_run | jq -c .)
  echo "# changed" >> "$shared_copy/gh/$file"
  after=$(copy_run | jq -c .)
  if { [ "$want" = moves ] && [ "$before" != "$after" ]; } || { [ "$want" = keeps ] && [ "$before" = "$after" ]; }; then
    echo "ok: $name"
  else
    echo "FAIL: $name: expected hashes to $want on a $file change" >&2
    fail=1
  fi
}
actions_check 'an action off the Rust CI path moves nothing' actions/mirror-github/action.yml keeps
actions_check 'an action the test job reaches moves nothing' actions/cargo-test/action.yml keeps
actions_check 'a job action moves nothing' actions/job-rust-build/action.yml keeps
rm -rf "$shared_copy"

git commit -qm fixture
before=$(run | jq -cS .)
sed -i.bak 's/"=\{0,1\}0\.0\.0"/"0.2.26"/; s/version = "=0\.0\.0"/version = "=0.2.26"/' Cargo.toml a/Cargo.toml b/Cargo.toml c/Cargo.toml
rm -f ./*.bak ./*/*.bak
cargo update -q --workspace --offline
git add -A
if [ "$(git diff --cached --name-only | tr '\n' ' ')" != "Cargo.lock Cargo.toml a/Cargo.toml b/Cargo.toml c/Cargo.toml " ]; then
  echo "FAIL: version bump fixture touched $(git diff --cached --name-only | tr '\n' ' ')" >&2
  fail=1
elif [ "$(run | jq -cS .)" = "$before" ]; then
  echo "ok: a version-only change keeps every hash"
else
  echo "FAIL: a version-only change moved crate hashes" >&2
  fail=1
fi
printf '[features]\nx = []\n' >> a/Cargo.toml
git add -A
if [ "$(run | jq -r .a)" != "$(jq -r .a <<< "$before")" ]; then
  echo "ok: a non-version manifest change moves the crate hash"
else
  echo "FAIL: a non-version manifest change kept the crate hash" >&2
  fail=1
fi
exit "$fail"
