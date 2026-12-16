#!/usr/bin/env bash
# Usage: actions-tag.sh release <sha>   tag <sha> with the next patch in RELEASE_MAJOR, then move the major tag
#        actions-tag.sh move <vX.Y.Z>   point the major tag at an existing release tag
# DRY_RUN=1 prints the pushes to stderr instead of running them.
set -euo pipefail

# shellcheck source=/dev/null
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/semver.sh"

RELEASE_MAJOR=${RELEASE_MAJOR:-1}
[[ $RELEASE_MAJOR =~ ^[0-9]+$ ]] || { echo "::error::RELEASE_MAJOR '$RELEASE_MAJOR' is not a number" >&2; exit 2; }

tag() {
  if [ -n "${DRY_RUN:-}" ]; then echo "dry-run: git tag $*" >&2; return; fi
  git -c user.name=actions-major-tag -c user.email=actions-major-tag@argyle-labs.local tag "$@"
}

push() {
  if [ -n "${DRY_RUN:-}" ]; then echo "dry-run: git push $*" >&2; else git push "$@"; fi
}

stable_tags() {
  git tag -l 'v*' "$@" | semver_jq -Rr 'include "semver"; select(ltrimstr("v") | stable)'
}

latest_in_major() {
  stable_tags "$@" | { grep "^v${RELEASE_MAJOR}\." || true; } | semver_max --stable
}

move_major() {
  local version=$1 sha=${2-} major
  semver_valid_tag --stable "$version" || { echo "::error::'$version' is not vX.Y.Z" >&2; return 1; }
  major=${version#v}
  major="v${major%%.*}"
  [ -n "$sha" ] || sha=$(git rev-parse "refs/tags/${version}^{commit}")
  tag -f "$major" "$sha" >/dev/null
  push -f origin "refs/tags/${major}"
  echo "${major} -> ${version} (${sha})"
}

release() {
  local sha head latest existing version higher
  sha=$(git rev-parse "${1:?sha}^{commit}")

  higher=$(stable_tags | awk -F. -v m="$RELEASE_MAJOR" 'substr($1, 2) + 0 > m' | head -1)
  if [ -n "$higher" ]; then
    echo "::error::${higher} is above v${RELEASE_MAJOR}; set RELEASE_MAJOR to release a new major" >&2
    return 1
  fi

  # A re-run of an older main commit must not tag it above, or move the major tag back from, a newer release.
  head=$(git ls-remote origin refs/heads/main | cut -f1)
  if [ "$sha" != "$head" ]; then
    echo "::notice::${sha} is not main HEAD (${head}); skipping"
    return
  fi
  latest=$(latest_in_major)
  if [ -n "$latest" ] && ! git merge-base --is-ancestor "refs/tags/${latest}" "$sha"; then
    echo "::notice::${latest} is not an ancestor of ${sha}; skipping"
    return
  fi

  existing=$(latest_in_major --points-at "$sha")
  if [ -n "$existing" ]; then
    echo "${sha} already released as ${existing}"
    move_major "$existing"
    return
  fi

  if [ -n "$latest" ]; then
    latest=${latest#v}
    version="v${latest%.*}.$(( ${latest##*.} + 1 ))"
  else
    version="v${RELEASE_MAJOR}.0.0"
  fi
  tag -a "$version" -m "$version" "$sha"
  push origin "refs/tags/${version}"
  echo "${version} (${sha})"
  move_major "$version" "$sha"
}

case ${1-} in
  release) release "${2-}" ;;
  move) move_major "${2-}" ;;
  *) echo "usage: $0 release <sha> | move <vX.Y.Z>" >&2; exit 2 ;;
esac
