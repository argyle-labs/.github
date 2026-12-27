#!/usr/bin/env bash
set -euo pipefail
case "$CHANNEL" in
  stable) prerelease=false ;;
  beta|rc) prerelease=true ;;
  *)
    echo "::error::channel must be beta|stable (got '$CHANNEL')"; exit 1 ;;
esac
{
  echo "version=$STABLE_VERSION"
  echo "tag=$STABLE_TAG"
  echo "prerelease=$prerelease"
} >> "$GITHUB_OUTPUT"
echo "→ $CHANNEL ($BUMP) from ${PREVIOUS_STABLE}: $STABLE_TAG"
