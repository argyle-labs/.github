#!/bin/bash
set -euo pipefail
: "${NAME:?}" "${KEY_PATHS:?}" "${REGISTRY:?}" "${BASE:?}" "${FILE:?}" "${KEY_TARGET:?}"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
out=${GITHUB_OUTPUT:-/dev/null}
read -r -a paths <<< "$KEY_PATHS"
read -r -a suffixes <<< "${SUFFIXES:-}"
[ "${#suffixes[@]}" -gt 0 ] || suffixes=("")
base="$BASE@$(docker buildx imagetools inspect "$BASE" --format '{{.Manifest.Digest}}')"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
docker buildx build --quiet -f "$FILE" --target "$KEY_TARGET" --build-arg "BASE=$base" \
  --build-context "deps-image-action=$here" --output "type=local,dest=$work" . >/dev/null
deps=$(cat "$work/deps-key.txt")
key=lock-$({ printf '%s\n' "$deps"; git ls-files -s -- "${paths[@]}"; printf '%s\n' "$base"; } | sha256sum | cut -c1-32)
printf '%s\n' "key=$key" "base=$base" >> "$out"
exists() { docker buildx imagetools inspect "$1" >/dev/null 2>&1; }
missing=false images="" first=""
for suffix in "${suffixes[@]}"; do
  image="$REGISTRY/$NAME:$key${suffix:+-$suffix}"
  if [ -z "$first" ]; then
    first=$image
    seed="$REGISTRY/$NAME:seed${suffix:+-$suffix}"
    printf '%s\n' "tag=${image##*:}" "image=$image" "seed-tag=${seed##*:}" >> "$out"
    exists "$seed" || seed=""
    echo "seed=$seed" >> "$out"
  fi
  if exists "$image"; then
    echo "prebuilt dependencies: $image"
  else
    echo "no $image yet"
    missing=true image=""
  fi
  images="$images${images:+,}\"$suffix\":\"$image\""
done
printf '%s\n' "missing=$missing" "images={$images}" >> "$out"
