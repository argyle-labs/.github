#!/usr/bin/env bash
# Usage: sync.sh [--check] [repo-dir]
# Writes rust-lints.toml into repo-dir/Cargo.toml: [lints.*] for a single
# crate, [workspace.lints.*] plus `[lints] workspace = true` in every member
# for a workspace. --check writes nothing and exits 1 on any drift.
set -euo pipefail

check=false
if [ "${1:-}" = --check ]; then
  check=true
  shift
fi
repo="${1:-.}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
canonical="$here/rust-lints.toml"
root="$repo/Cargo.toml"
[ -f "$root" ] || { echo "no Cargo.toml in $repo" >&2; exit 2; }

is_workspace() {
  awk '/^\[workspace\]/{w=1; next} /^\[/{w=0} w && /^[[:space:]]*members[[:space:]]*=/{found=1} END{exit !found}' "$1"
}

# Body lines of the canonical table, with section headers renamed to $1.
render() {
  awk -v prefix="$1" '
    /^\[[a-z]+\]$/ { started = 1; print "[" prefix "." substr($0, 2); next }
    started { print }
  ' "$canonical"
}

# Replaces the manifest's $2 sections ($2 and $2.*) with stdin, at the
# position of the first one removed, or appended when there was none.
splice() {
  local manifest="$1" table="$2" block
  block="$(cat)"
  BLOCK="$block" awk -v table="$table" '
    function emit() {
      if (done) return
      if (NR > 1 && last != "") print ""
      print ENVIRON["BLOCK"]
      print ""
      done = 1
    }
    /^\[/ {
      name = $0
      sub(/^\[/, "", name)
      sub(/\][[:space:]]*$/, "", name)
      if (name == table || index(name, table ".") == 1) { emit(); skip = 1; kept = ""; next }
      if (skip && kept != "") printf "%s", kept
      skip = 0
    }
    # Comments trailing a removed section belong to the next one.
    skip && /^[[:space:]]*#/ { kept = kept $0 "\n"; next }
    skip && /[^[:space:]]/ { kept = ""; next }
    skip { next }
    { print; last = $0 }
    END {
      if (skip && kept != "") printf "%s", kept
      if (!done) { if (last != "") print ""; print ENVIRON["BLOCK"] }
    }
  ' "$manifest"
}

drift=0
apply() {
  local manifest="$1" table="$2" wanted
  wanted="$(splice "$manifest" "$table")"
  if [ "$wanted" = "$(cat "$manifest")" ]; then
    return
  fi
  if $check; then
    echo "::error file=$manifest::lint table differs from canonical; run $here/sync.sh $repo"
    diff <(cat "$manifest") <(printf '%s\n' "$wanted") || true
    drift=1
  else
    printf '%s\n' "$wanted" > "$manifest"
    echo "synced $manifest"
  fi
}

if is_workspace "$root"; then
  apply "$root" workspace.lints < <(render workspace.lints)
  manifests="$(cargo metadata --format-version 1 --no-deps --manifest-path "$root" \
    | jq -r '.packages[].manifest_path')"
  while IFS= read -r manifest; do
    [ -n "$manifest" ] || continue
    apply "$manifest" lints <<< $'[lints]\nworkspace = true'
  done <<< "$manifests"
else
  apply "$root" lints < <(render lints)
fi

exit "$drift"
