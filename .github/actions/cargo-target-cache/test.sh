#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/cache.sh"
work=$(mktemp -d)
root="$work/root"
mkdir -p "$root" "$work/bin"
cat > "$work/bin/rustc" <<'RUSTC'
#!/bin/sh
case "$1" in
  -V) echo "rustc 1.0.0 (abc 2020-01-01)" ;;
  -vV) echo "host: x86_64-unknown-linux-gnu" ;;
esac
RUSTC
chmod +x "$work/bin/rustc"
export PATH="$work/bin:$PATH" HOLD_POLL_SECS=1
fail=0
trap 'rm -rf "$work"' EXIT

job() {
  local hold="$work/hold.$1"
  mkdir -p "$hold"
  ROOT=$root REPO=org/app PROFILE=${2:-dev} HOLD=$hold BUDGET_GB=1 BUDGET_KB=${3:-1000000} bash "$script" 2>/dev/null
}
is() {
  if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: want '$3', got '$2'" >&2; fail=1; fi
}
exists() { [ -e "$1" ] && echo yes || echo no; }

is 'absent root prints nothing' "$(ROOT=$root/none REPO=org/app PROFILE=dev HOLD=$work BUDGET_GB=1 bash "$script")" ''

base="$root/target/org_app/1.0.0-x86_64-unknown-linux-gnu-dev"
a=$(job a)
is 'first job takes slot 0' "$a" "$base/s0"
is 'quota marker written' "$(exists "$base/.orca-quota-ok")" yes

b=$(job b)
is 'concurrent second job takes the second slot' "$b" "$base/s1"
is 'third concurrent job gets no slot' "$(job c)" ''
is 'another profile has its own slots' "$(job d release)" "$root/target/org_app/1.0.0-x86_64-unknown-linux-gnu-release/s0"

linked=$(CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS='-C link-arg=-fuse-ld=mold' job h)
case "$linked" in "$base"-*/s0) echo "ok: rustflags get their own slots" ;; *) echo "FAIL: rustflags get their own slots: got '$linked'" >&2; fail=1 ;; esac
is 'debuginfo gets its own slots' "$([ "$(CARGO_PROFILE_DEV_DEBUG=0 job i)" != "$linked" ] && echo yes)" yes
rm -rf "$work/hold.h" "$work/hold.i"

rm -rf "$work/hold.a"
sleep 3
is 'a finished job frees its slot' "$(job e)" "$base/s0"

echo built > "$b/lib.rlib"
rm -rf "$work/hold.b" "$work/hold.e" "$work/hold.d"
sleep 3
head -c 400000 /dev/zero > "$base/s0/blob"
touch -t 202001010000 "$base/s0/.last-used"
head -c 400000 /dev/zero > "$b/blob"
touch -t 202001020000 "$b/.last-used"
held=$(job f release)
head -c 400000 /dev/zero > "$held/blob"
touch -t 201901010000 "$held/.last-used"
job g other 1000 >/dev/null
is 'oldest unlocked slot pruned over budget' "$(exists "$base/s0")" no
is 'locked slot kept even when oldest' "$(exists "$held/blob")" yes
is 'newer slot kept once under budget' "$(exists "$b/lib.rlib")" yes

proot="$work/proot" pwd0=$PWD
mkdir -p "$proot" "$work/repo"
cd "$work/repo"
pjob() {
  local hold="$work/hold.$1"
  mkdir -p "$hold"
  ROOT=$proot REPO=org/app PROFILE=dev HOLD=$hold BUDGET_GB=100 BRANCH=$2 DEFAULT_BRANCH=main bash "$script" 2>"$work/err.$1"
}
release() { rm -rf "$work/hold.$1"; }
echo one > Cargo.lock
lbase="$proot/target/org_app/1.0.0-x86_64-unknown-linux-gnu-dev-lock$(cksum < Cargo.lock | awk '{print $1}')"
is 'the key includes Cargo.lock' "$(pjob m1 main)" "$lbase/s0"
is 'a concurrent branch job takes the next slot' "$(pjob f1 feat)" "$lbase/s1"
echo main-build > "$lbase/s0/lib.rlib"
: > "$lbase/s0/.src-mtimes"
echo feat-build > "$lbase/s1/lib.rlib"
: > "$lbase/s1/.src-mtimes"
release m1; release f1
sleep 3
is 'a branch gets back the slot it used last' "$(pjob f2 feat)" "$lbase/s1"
is 'a new branch falls back to the default branch slot' "$(pjob n1 newbranch)" "$lbase/s0"
release f2; release n1
sleep 3
pjob m2 main >/dev/null
release m2
sleep 3
echo two > Cargo.lock
seeded=$(pjob s1 feat)
case "$seeded" in "$proot"/target/org_app/1.0.0-x86_64-unknown-linux-gnu-dev-lock*/s0)
  if [ "$seeded" != "$lbase/s0" ]; then echo "ok: a new Cargo.lock gets its own key"; else echo "FAIL: a new Cargo.lock reused the old key" >&2; fail=1; fi ;;
  *) echo "FAIL: a new Cargo.lock slot: got '$seeded'" >&2; fail=1 ;;
esac
is 'a new key is seeded from the default branch build' "$(cat "$seeded/lib.rlib" 2>/dev/null)" main-build
is 'the seeded slot belongs to its new branch' "$(cat "$seeded/.branch")" feat
release s1
lockfile() {
  printf '[[package]]\nname = "app"\nversion = "%s"\ndependencies = ["dep"]\n\n' "$1"
  printf '[[package]]\nname = "dep"\nversion = "%s"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n' "$2"
}
lockfile 0.1.0 1.0.0 > Cargo.lock
v1=$(pjob v1 main)
release v1
sleep 3
lockfile 0.2.0 1.0.0 > Cargo.lock
is 'a workspace version bump keeps the key' "$(pjob v2 main)" "$v1"
release v2
sleep 3
lockfile 0.2.0 1.1.0 > Cargo.lock
dep=$(pjob v3 main)
is 'a dependency change gets a new key' "$([ "${dep%/s*}" != "${v1%/s*}" ] && echo yes)" yes
release v3
echo held > "$v1/lib.rlib"
sleep 1
touch "$v1/.last-used"
mkdir -p "$work/hold.v4"
lockfile 0.2.0 1.2.0 > Cargo.lock
warmed=$(ROOT=$proot REPO=org/app PROFILE=dev HOLD="$work/hold.v4" BUDGET_GB=100 BRANCH=main DEFAULT_BRANCH=main bash "$script" 2>/dev/null)
is 'a dependency change is seeded from the newest slot of the same profile and triple' "$(cat "$warmed/lib.rlib" 2>/dev/null)" held
is 'a donor-seeded slot is not warm' "$(exists "$work/hold.v4/.cargo-target-cache.warm")" no
release v4
sleep 3
mkdir -p "$work/hold.v5"
ROOT=$proot REPO=org/app PROFILE=dev HOLD="$work/hold.v5" BUDGET_GB=100 BRANCH=main DEFAULT_BRANCH=main bash "$script" >/dev/null 2>&1
is 'a slot built under the same key is warm' "$(exists "$work/hold.v5/.cargo-target-cache.warm")" yes
release v5
mkdir -p "$work/prebuilt/debug"
echo deps > "$work/prebuilt/debug/dep.rlib"
mkdir -p "$work/hold.p1"
fresh=$(ROOT=$proot REPO=org/fresh PROFILE=dev HOLD="$work/hold.p1" BUDGET_GB=100 CI_PREBUILT_TARGET="$work/prebuilt" bash "$script" 2>/dev/null)
is 'a key with no build anywhere is seeded from the prebuilt dependencies' "$(cat "$fresh/debug/dep.rlib" 2>/dev/null)" deps
cd "$pwd0"

mtimes="$(dirname "$script")/mtimes.sh"
mt() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
old=202001010000
src="$work/src" slot="$work/slot"
mkdir -p "$src/d" "$slot"
git -C "$src" init -q
commit() { git -C "$src" add -A && git -C "$src" -c user.name=t -c user.email=t commit -qm "$1"; }
printf a > "$src/same"; printf b > "$src/edit"; printf e > "$src/d/f"; ln -s same "$src/link"
commit one
job() {
  bash "$mtimes" restore "$slot" "$src" >/dev/null
  touch -h -t "$old" "$src/same" "$src/edit" "$src/d/f" "$src/d" "$src/link"
  if [ "${1:-}" = rewrite ]; then printf q > "$src/same"; fi
  bash "$mtimes" record "$slot" "$src" >/dev/null
  git -C "$src" checkout -q -- .
  touch "$src/same" "$src/edit" "$src/d/f" "$src/d"
}
first=$(touch -t "$old" "$work/ref" && mt "$work/ref")
is 'no record stamps everything now' "$(bash "$mtimes" restore "$slot" "$src")" 'source mtimes: 4 of 4 tracked paths stamped now (no recorded checkout)'
job
printf c > "$src/edit"; commit two
bash "$mtimes" restore "$slot" "$src" >/dev/null
is 'unchanged file gets its recorded mtime back' "$(mt "$src/same")" "$first"
is 'unchanged directory gets its recorded mtime back' "$(mt "$src/d")" "$first"
is 'changed file is stamped now' "$([ "$(mt "$src/edit")" -gt "$first" ] && echo yes || echo no)" yes
is 'restore consumes the record until the job records again' "$(exists "$slot/.src-mtimes")" no
job rewrite
bash "$mtimes" restore "$slot" "$src" >/dev/null
is 'a file rewritten after setup is not fresh in the next job' "$([ "$(mt "$src/same")" -gt "$first" ] && echo yes || echo no)" yes
job
printf z > "$src/same"
bash "$mtimes" restore "$slot" "$src" >/dev/null
is 'an uncommitted edit is stamped now' "$([ "$(mt "$src/same")" -gt "$first" ] && echo yes || echo no)" yes
git -C "$src" checkout -q -- .
job
rm "$src/link"; ln -s edit "$src/link"; commit three
is 'a changed tracked symlink stamps everything now' "$(bash "$mtimes" restore "$slot" "$src")" 'source mtimes: 4 of 4 tracked paths stamped now (a tracked symlink changed)'
job
perm=$(stat -c %a "$slot/.src-mtimes" 2>/dev/null || stat -f %Lp "$slot/.src-mtimes")
is 'the record is group-readable' "$([ $((0$perm & 040)) -ne 0 ] && echo yes || echo no)" yes
is 'no temp files are left' "$(find "$slot" -name '*.tmp.*' | wc -l | tr -d ' ')" 0
is 'not a repo is a no-op' "$(bash "$mtimes" restore "$slot" "$work/root" && echo ok)" ok
: > "$work/not-a-dir"
is 'a failure warns once and does not fail the step' "$(bash "$mtimes" record "$work/not-a-dir" "$src" 2>/dev/null | grep -c '::warning'; echo "rc=${PIPESTATUS[0]}")" "1
rc=0"

exit "$fail"
