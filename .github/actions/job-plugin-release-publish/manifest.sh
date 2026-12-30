#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob
bins=()
for f in dist/*-"${TAG}"-*; do
  case "$f" in *.sha256|*.minisig) ;; *) bins+=("$f") ;; esac
done
[ ${#bins[@]} -gt 0 ] || { echo "::error::no plugin binaries to derive the plugin id from"; exit 1; }
names=$(for f in "${bins[@]}"; do n=$(basename "$f"); echo "${n%-"${TAG}"-*}"; done | sort -u)
abi_pkg=$(awk '
  /^\[\[package\]\]/           { want=0; next }
  /^name = "orca-plugin-abi"$/ { want=1; next }
  want && /^version = /        { gsub(/"/, "", $3); print $3; exit }
' Cargo.lock 2>/dev/null || true)
[ -n "$abi_pkg" ] || { echo "::error::orca-plugin-abi not resolved in Cargo.lock"; exit 1; }
[[ "$abi_pkg" =~ ^([0-9]+)\.([0-9]+)\. ]] || { echo "::error::unparseable orca-plugin-abi version $abi_pkg"; exit 1; }
# orca-plugin-abi has no ABI_VERSION constant; encode its major.minor as major<<16 | minor.
abi=$(( (BASH_REMATCH[1] << 16) | BASH_REMATCH[2] ))
# orca-plugin-abi is versioned with the orca workspace, so its resolved version is the orca release at the toolkit's git rev.
min_orca="${MIN_ORCA:-$abi_pkg}"
min_orca="${min_orca#v}"
rel_version="${VERSION#v}"
semver='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
[[ "$rel_version" =~ $semver ]] || { echo "::error::release version $rel_version is not semver"; exit 1; }
[[ "$min_orca" =~ $semver ]] || { echo "::error::minOrca $min_orca is not semver"; exit 1; }
while read -r name; do
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "::error::invalid plugin id '$name'"; exit 1; }
  jq -n --arg name "$name" --arg version "$rel_version" --argjson abi "$abi" --arg minOrca "$min_orca" \
    '{name:$name, version:$version, abi:$abi, minOrca:$minOrca}' > "dist/plugin-${name}.json"
  [ -s "dist/plugin-${name}.json" ] || { echo "::error::plugin-${name}.json was not written"; exit 1; }
  cat "dist/plugin-${name}.json"
done <<< "$names"
[ -n "$PLUGIN_SIGNING_PUBKEY" ] || { echo "::error::no public key to publish"; exit 1; }
printf 'untrusted comment: minisign public key\n%s\n' "$PLUGIN_SIGNING_PUBKEY" > dist/minisign.pub
printf '%s\n' "$names" > "$RUNNER_TEMP/plugin-ids"
