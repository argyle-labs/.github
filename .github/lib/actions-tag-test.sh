#!/usr/bin/env bash
set -euo pipefail

tool="$(cd "$(dirname "$0")" && pwd)/actions-tag.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0
is() {
  if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: want '$3', got '$2'" >&2; fail=1; fi
}
fails() {
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then echo "FAIL: $name: want failure" >&2; fail=1; else echo "ok: $name"; fi
}

git init -q --bare "$work/origin.git"
git init -q -b main "$work/repo"
cd "$work/repo"
git config user.name t; git config user.email t@t
git remote add origin "$work/origin.git"
commit() { git commit -q --allow-empty -m "$1"; git push -q origin HEAD:main; git rev-parse HEAD; }
remote_tag() { git ls-remote origin "refs/tags/$1^{}" "refs/tags/$1" | tail -1 | cut -f1; }
release() { "$tool" release "$1" >/dev/null 2>&1; }

c1=$(commit one)
release "$c1"
is "first release in major" "$(remote_tag v1.0.0)" "$c1"
is "first major" "$(remote_tag v1)" "$c1"

git tag v1.4.9-rc.1 "$c1"; git tag v1.3.9 "$c1"; git tag v0.9.0 "$c1"
c2=$(commit two)
release "$c2"
is "patch from highest stable in major" "$(remote_tag v1.3.10)" "$c2"
is "major moved" "$(remote_tag v1)" "$c2"
is "no config written" "$(git config --local user.email)" "t@t"

is "already tagged is a no-op" "$("$tool" release "$c2" 2>/dev/null | head -1)" "${c2} already released as v1.3.10"
is "no extra tag" "$(git tag -l 'v1.3.1[1-9]')" ""

git push -q -f origin "$c1:refs/tags/v1"
release "$c2"
is "re-run repairs a failed major move" "$(remote_tag v1)" "$c2"

git checkout -q -b side "$c1"
old=$(git commit -q --allow-empty -m old && git rev-parse HEAD)
git checkout -q main
c3=$(commit three)
release "$old"
is "older commit not tagged" "$(git tag --points-at "$old")" ""
is "older commit leaves v1" "$(remote_tag v1)" "$c2"
git push -q -f origin "$old:refs/heads/main"
release "$old"
is "non-descendant of latest not tagged" "$(git tag --points-at "$old")" ""
is "non-descendant leaves v1" "$(remote_tag v1)" "$c2"
git push -q -f origin "$c3:refs/heads/main"

is "dry run pushes nothing" "$(DRY_RUN=1 "$tool" release "$c3" 2>&1 >/dev/null | grep -c '^dry-run: git push')" 2
is "dry run stays off stdout" "$(DRY_RUN=1 "$tool" release "$c3" 2>/dev/null | grep -c dry-run || true)" 0
is "dry run leaves remote" "$(remote_tag v1.3.11)" ""
is "dry run creates no local tag" "$(git tag -l v1.3.11)" ""

a=$(commit a)
b=$(commit b)
release "$a"
is "non-HEAD A skipped" "$(git tag --points-at "$a")" ""
release "$b"
is "B released after skipped A" "$(remote_tag v1.3.11)" "$b"
is "v1 on B containing A" "$(remote_tag v1)" "$b"
c3=$b

fails "non-numeric RELEASE_MAJOR rejected" env RELEASE_MAJOR=x "$tool" release "$c3"

git tag v2.0.0 "$c3"; git push -q origin v2.0.0
c4=$(commit four)
fails "higher major fails loudly" "$tool" release "$c4"
is "higher major leaves v1" "$(remote_tag v1)" "$b"
RELEASE_MAJOR=2 release "$c4"
is "explicit major releases" "$(remote_tag v2.0.1)" "$c4"

"$tool" move v2.0.0 >/dev/null 2>&1
is "move" "$(remote_tag v2)" "$c3"
fails "move rejects non-vX.Y.Z" "$tool" move v2.0
# Same shell and pipe as the actions-major-tag step.
fails "workflow step fails on bad move" bash --noprofile --norc -eo pipefail -c "\"$tool\" move v2.0 | tee -a /dev/null"

exit "$fail"
