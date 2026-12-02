#!/usr/bin/env bash
set -euo pipefail

allow=${ALLOW:-$'orca-plugin-toolkit\norca-plugin-toolkit-build'}
allow_json=$(jq -Rn '[inputs | gsub("^\\s+|\\s+$"; "") | select(length > 0)]' <<< "$allow")

if ! meta=$(cargo metadata --no-deps --format-version 1); then
  echo "::error title=Plugin deps policy::cargo metadata failed: the workspace manifest did not load. The \`gitea\` registry must be configured (CARGO_REGISTRIES_GITEA_INDEX or .cargo/config.toml)."
  exit 1
fi
bad=$(jq -r --argjson allow "$allow_json" '
  .packages[] as $p
  | $p.dependencies[]
  | select(.name | startswith("orca-"))
  | select(.path == null and .source != null)
  | select(.source | test("crates\\.io-index|index\\.crates\\.io") | not)
  | select(.name as $n | $allow | index($n) | not)
  | [$p.name, $p.manifest_path, .name, (.kind // "normal"), .req, (.rename // .name), (.target // "")] | @tsv
' <<< "$meta" | sort -u)

if [ -z "$bad" ]; then
  echo "plugin deps policy: only toolkit seam crates linked"
  exit 0
fi
while IFS=$'\t' read -r pkg manifest dep kind req key target; do
  echo "::error file=${manifest#"$PWD/"},title=Plugin links orca core crate::$pkg has a $kind dependency on $dep ($req) as \`$key\`${target:+ for target \`$target\`}; plugins link only orca-plugin-toolkit (and orca-plugin-toolkit-build) — use the toolkit re-export instead"
done <<< "$bad"
exit 1
