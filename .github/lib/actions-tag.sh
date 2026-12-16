#!/usr/bin/env bash
# Usage: actions-tag.sh release <sha>   tag <sha> with the next patch vX.Y.Z, then move its major tag
#        actions-tag.sh move <vX.Y.Z>   point the major tag at an existing release tag
# DRY_RUN=1 prints the pushes instead of running them.
set -euo pipefail

# shellcheck source=/dev/null
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/semver.sh"

push() {
  if [ -n "${DRY_RUN:-}" ]; then echo "dry-run: git push $*"; else git push "$@"; fi
}

next_patch() {
  local latest
  latest=$(git tag -l 'v*' | semver_max --stable)
  [ -n "$latest" ] || { echo v0.0.1; return; }
  latest=${latest#v}
  echo "v${latest%.*}.$(( ${latest##*.} + 1 ))"
}

move_major() {
  local version=$1 major sha
  semver_valid_tag --stable "$version" || { echo "::error::'$version' is not vX.Y.Z" >&2; return 1; }
  major=${version#v}
  major="v${major%%.*}"
  sha=$(git rev-parse "refs/tags/${version}^{commit}")
  git tag -f "$major" "$sha" >/dev/null
  push -f origin "refs/tags/${major}"
  echo "${major} -> ${version} (${sha})"
}

release() {
  local sha existing version
  sha=$(git rev-parse "${1:?sha}^{commit}")
  existing=$(git tag -l 'v*' --points-at "$sha" | semver_max --stable)
  if [ -n "$existing" ]; then
    echo "${sha} already released as ${existing}"
    return
  fi
  version=$(next_patch)
  git tag -a "$version" -m "$version" "$sha"
  push origin "refs/tags/${version}"
  echo "${version} (${sha})"
  move_major "$version"
}

git config user.name  "actions-release"
git config user.email "actions-release@argyle-labs.local"

case ${1-} in
  release) release "${2-}" ;;
  move) move_major "${2-}" ;;
  *) echo "usage: $0 release <sha> | move <vX.Y.Z>" >&2; exit 2 ;;
esac
