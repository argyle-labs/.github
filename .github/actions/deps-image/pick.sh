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
