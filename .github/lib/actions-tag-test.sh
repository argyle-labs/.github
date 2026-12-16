#!/usr/bin/env bash
set -euo pipefail

tool="$(cd "$(dirname "$0")" && pwd)/actions-tag.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0
is() {
  if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: want '$3', got '$2'" >&2; fail=1; fi
}

git init -q --bare "$work/origin.git"
git init -q "$work/repo"
cd "$work/repo"
git config user.name t; git config user.email t@t
git remote add origin "$work/origin.git"
commit() { git commit -q --allow-empty -m "$1"; git rev-parse HEAD; }
remote_tag() { git ls-remote origin "refs/tags/$1^{}" "refs/tags/$1" | tail -1 | cut -f1; }

c1=$(commit one)
"$tool" release "$c1" >/dev/null
is "first release" "$(remote_tag v0.0.1)" "$c1"
is "first major" "$(remote_tag v0)" "$c1"

git tag v1.0.0 "$c1"; git tag v1.4.9-rc.1 "$c1"; git tag v1.3.9 "$c1"
c2=$(commit two)
"$tool" release "$c2" >/dev/null
is "patch from highest stable" "$(remote_tag v1.3.10)" "$c2"
is "major moved" "$(remote_tag v1)" "$c2"

is "already tagged is a no-op" "$("$tool" release "$c2")" "${c2} already released as v1.3.10"
is "no extra tag" "$(git tag -l 'v1.3.1[1-9]')" ""

c3=$(commit three)
is "dry run pushes nothing" "$(DRY_RUN=1 "$tool" release "$c3" | grep -c '^dry-run: git push')" 2
is "dry run leaves remote" "$(remote_tag v1.3.11)" ""

git tag v2.0.0 "$c3"; git push -q origin v2.0.0
"$tool" move v2.0.0 >/dev/null
is "move" "$(remote_tag v2)" "$c3"
if "$tool" move v2.0 2>/dev/null; then echo "FAIL: move rejects non-vX.Y.Z" >&2; fail=1; else echo "ok: move rejects non-vX.Y.Z"; fi

exit "$fail"
