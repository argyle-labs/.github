#!/bin/bash
set -euo pipefail
. "$(dirname "$0")/../crate-hashes/manifest-inputs.sh"
: "${NAME:?}" "${KEY_PATHS:?}" "${REGISTRY:?}"
out=${GITHUB_OUTPUT:-/dev/null}
read -r -a paths <<< "$KEY_PATHS"
read -r -a suffixes <<< "${SUFFIXES:-}"
[ "${#suffixes[@]}" -gt 0 ] || suffixes=("")
key=lock-$(git ls-files -s -- "${paths[@]}" | manifest_inputs | { cat; printf '%s\n' "${EXTRA:-}"; } | sha256sum | cut -c1-32)
echo "key=$key" >> "$out"
missing=false images="" first=""
for suffix in "${suffixes[@]}"; do
  image="$REGISTRY/$NAME:$key${suffix:+-$suffix}"
  [ -n "$first" ] || { first=$image; printf '%s\n' "tag=${image##*:}" "image=$image" >> "$out"; }
  if docker buildx imagetools inspect "$image" >/dev/null 2>&1; then
    echo "prebuilt dependencies: $image"
  else
    echo "no $image yet"
    missing=true image=""
  fi
  images="$images${images:+,}\"$suffix\":\"$image\""
done
printf '%s\n' "missing=$missing" "images={$images}" >> "$out"
