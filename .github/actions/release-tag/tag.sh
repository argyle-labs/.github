#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/../../lib/semver.sh"
tag=$(printf '%s' "${TAG:-}" | tr -d '[:space:]')
[ -n "$tag" ] && [ "${tag#v}" = "$tag" ] && tag="v$tag"
if semver_valid_tag --rc "$tag"; then
  legacy_rc=true
elif semver_valid_tag --stable "$tag"; then
  legacy_rc=false
else
  echo "::error::tag '$TAG' is neither vX.Y.Z nor a legacy vX.Y.Z-rc.N"
  exit 1
fi
pre=${EVENT_PRERELEASE:-}
if [ -z "$pre" ] && [ "$legacy_rc" = false ] && [ -n "${API_URL:-}" ]; then
  pre=$(curl -fsS ${RELEASE_TOKEN:+-H "Authorization: token ${RELEASE_TOKEN}"} \
    "${API_URL}/repos/${REPO}/releases/tags/${tag}" 2>/dev/null | jq -r '.prerelease // empty' || true)
fi
pre=${pre:-$legacy_rc}
if [ "$legacy_rc" = true ] && [ "$pre" != true ]; then
  echo "::error::legacy tag $tag must stay a prerelease"
  exit 1
fi
{
  echo "version=${tag#v}"
  echo "tag=$tag"
  echo "rel-name=${REPO##*/} $tag"
  echo "prerelease=$pre"
} >> "${GITHUB_OUTPUT:-/dev/stdout}"
