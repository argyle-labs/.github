#!/bin/bash
set -euo pipefail
. "$(dirname "$0")/../crate-hashes/manifest-inputs.sh"
: "${NAME:?}" "${KEY_PATHS:?}" "${REGISTRY:?}"
read -r -a paths <<< "$KEY_PATHS"
key=lock-$(git ls-files -s -- "${paths[@]}" | manifest_inputs | { cat; printf '%s\n' "${EXTRA:-}"; } | sha256sum | cut -c1-32)
tag=$key${SUFFIX:+-$SUFFIX}
image="$REGISTRY/$NAME:$tag"
printf '%s\n' "key=$key" "tag=$tag" "image=$image" >> "${GITHUB_OUTPUT:-/dev/null}"
if docker buildx imagetools inspect "$image" >/dev/null 2>&1; then
  echo "missing=false" >> "${GITHUB_OUTPUT:-/dev/null}"
  echo "prebuilt dependencies: $image"
else
  echo "missing=true" >> "${GITHUB_OUTPUT:-/dev/null}"
  echo "no $image yet; the image build job publishes it before dependent jobs run"
fi
