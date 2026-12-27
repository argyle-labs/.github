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

mtimes="$(dirname "$script")/mtimes.sh"
mt() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
src="$work/src" slot="$work/slot"
mkdir -p "$src" "$slot"
git -C "$src" init -q
printf a > "$src/same"; printf b > "$src/edit"
git -C "$src" add . && git -C "$src" -c user.name=t -c user.email=t commit -qm one
bash "$mtimes" "$slot" "$src" >/dev/null
touch -t 202001010000 "$src/same" "$src/edit"
first=$(mt "$src/same")
awk -F'\t' -v t="$first" 'BEGIN { OFS = "\t" } { $2 = t; print }' "$slot/.src-mtimes" > "$slot/x" && mv "$slot/x" "$slot/.src-mtimes"
printf c > "$src/edit"; printf d > "$src/new"
git -C "$src" add . && git -C "$src" -c user.name=t -c user.email=t commit -qm two
touch "$src/same"
bash "$mtimes" "$slot" "$src" >/dev/null
is 'unchanged file gets the last checkout mtime back' "$(mt "$src/same")" "$first"
is 'changed file keeps a fresh mtime' "$([ "$(mt "$src/edit")" -gt "$first" ] && echo yes || echo no)" yes
is 'new file is recorded' "$(grep -c "	new$" "$slot/.src-mtimes")" 1
mkdir -p "$src/d"; printf e > "$src/d/f"
git -C "$src" add . && git -C "$src" -c user.name=t -c user.email=t commit -qm three
bash "$mtimes" "$slot" "$src" >/dev/null
touch -t 202001010000 "$src/d"
awk -F'\t' -v t="$first" 'BEGIN { OFS = "\t" } { $2 = t; print }' "$slot/.src-mtimes" > "$slot/x" && mv "$slot/x" "$slot/.src-mtimes"
touch "$src/d"
bash "$mtimes" "$slot" "$src" >/dev/null
is 'unchanged directory gets the last checkout mtime back' "$(mt "$src/d")" "$first"
printf z > "$src/same"
bash "$mtimes" "$slot" "$src" >/dev/null
is 'an uncommitted edit counts as changed' "$([ "$(mt "$src/same")" -gt "$first" ] && echo yes || echo no)" yes
is 'not a repo is a no-op' "$(bash "$mtimes" "$slot" "$work/root" && echo ok)" ok

exit "$fail"
