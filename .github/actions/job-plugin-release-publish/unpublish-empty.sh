#!/usr/bin/env bash
# A published release with no assets advertises a version nothing can install;
# turn it back into a draft so it stops being offered.
set -euo pipefail
api="${API_URL:?}/repos/${REPO:?}/releases"
auth="Authorization: token ${GITEA_TOKEN:?}"
rel=$(curl -fsS -H "$auth" -H "Accept: application/json" "$api/tags/${TAG:?}" 2>/dev/null || true)
id=$(printf '%s' "$rel" | jq -r '.id // empty' 2>/dev/null || true)
[ -n "$id" ] || { echo "no release for $TAG"; exit 0; }
if [ "$(printf '%s' "$rel" | jq -r '.draft')" = true ]; then echo "$TAG is a draft"; exit 0; fi
count=$(printf '%s' "$rel" | jq '.assets | length')
[ "$count" = 0 ] || { echo "$TAG has $count assets"; exit 0; }
if curl -fsS -X PATCH -H "$auth" -H "Content-Type: application/json" "$api/$id" -d '{"draft":true}' >/dev/null; then
  echo "::error title=empty release::$TAG had 0 assets; returned it to draft"
else
  echo "::error title=empty release::$TAG has 0 assets and could not be returned to draft (needs contents: write)"
fi
