#!/usr/bin/env bash
# Prints a JSON map crate -> sha256 of every input that can change that crate's
# build or test result. Run from the workspace root. Env: IMAGE (CI image tag),
# EXTRA_PATHS (lines of `crate: path [path...]`; `*` applies to every crate),
# SLICES (lines of `path: jq-filter`, run with $crate over the committed file
# and hashed into that crate alone).
# Literal include!/include_str!/include_bytes!/include_dir!/sqlx::migrate!/
# #[folder] targets outside a crate are added to it automatically. Any
# unresolvable input (path, crate, include) fails the run rather
# than hashing less.
set -euo pipefail

meta=$(cargo metadata --format-version 1 --no-deps)
root=$(jq -r '.workspace_root' <<< "$meta")

# name<TAB>relative dir, one line per workspace member.
members=$(jq -r --arg root "$root/" '
  .workspace_members as $ids
  | .packages[] | select(.id as $id | $ids | index($id))
  | [.name, (.manifest_path | ltrimstr($root) | sub("/?Cargo.toml$"; "") | if . == "" then "." else . end)]
  | @tsv' <<< "$meta")

# Transitive closure of workspace-internal deps (normal, dev and build) per
# crate. A closure rather than a recursive hash-of-hashes so dev-dependency
# cycles (A dev-depends on B, B depends on A) still terminate.
# Declared path deps (optional, dev, build and every target included) so no
# registry resolution or download is needed.
closure=$(jq -c '
  (.workspace_members) as $ids
  | [.packages[] | select(.id as $id | $ids | index($id))] as $ws
  | ($ws | map(.name)) as $names
  | ($ws
     | map({key: .name,
            value: [.dependencies[] | select(.path != null and (.name as $n | $names | index($n))) | .name] | unique})
     | from_entries) as $g
  | def reach($seen):
      ($seen + [$seen[] | $g[.][]?] | unique) as $next
      | if $next == $seen then $seen else reach($next) end;
    $g | with_entries(.value = (reach(.value) - [.key]))' <<< "$meta")

declare -A extra
extra_all=()
while IFS= read -r line; do
  [ -n "${line//[[:space:]]/}" ] || continue
  if [[ "$line" != *:* ]]; then
    echo "::error title=crate-hashes::extra-paths line is not \`crate: path [path...]\`: $line" >&2
    exit 1
  fi
  key=$(tr -d '[:space:]' <<< "${line%%:*}")
  read -ra paths <<< "${line#*:}"
  if [ -z "$key" ] || [ "${#paths[@]}" -eq 0 ]; then
    echo "::error title=crate-hashes::extra-paths line needs a crate and at least one path: $line" >&2
    exit 1
  fi
  for p in ${paths[@]+"${paths[@]}"}; do
    if [ -z "$(git ls-files -- "$p")" ]; then
      echo "::error title=crate-hashes::extra-paths entry '$p' ($key) matches no tracked files" >&2
      exit 1
    fi
  done
  if [ "$key" = '*' ]; then
    extra_all+=(${paths[@]+"${paths[@]}"})
  else
    extra[$key]="${extra[$key]:-} ${paths[*]}"
  fi
done <<< "${EXTRA_PATHS:-}"

slice_paths=()
slice_filters=()
while IFS= read -r line; do
  [ -n "${line//[[:space:]]/}" ] || continue
  path=$(tr -d '[:space:]' <<< "${line%%:*}")
  filter=${line#*:}
  if [[ "$line" != *:* ]] || [ -z "$path" ] || [ -z "${filter//[[:space:]]/}" ]; then
    echo "::error title=crate-hashes::slices line is not \`path: jq-filter\`: $line" >&2
    exit 1
  fi
  if ! git cat-file -e ":./$path" 2>/dev/null; then
    echo "::error title=crate-hashes::slices path '$path' is not a tracked file" >&2
    exit 1
  fi
  slice_paths+=("$path")
  slice_filters+=("$filter")
done <<< "${SLICES:-}"

source "$(dirname "$0")/manifest-inputs.sh"
embeds=$(bash "$(dirname "$0")/embeds.sh" <<< "$members")
while IFS=$'\t' read -r crate target; do
  [ -n "$crate" ] || continue
  extra[$crate]="${extra[$crate]:-} $target"
done <<< "$embeds"

common=$(
  {
    echo "image=${IMAGE:-}"
    rustc -vV 2>/dev/null || true
    git ls-files -s -- Cargo.lock Cargo.toml ':(glob)rust-toolchain*' .cargo/config.toml \
      .config/nextest.toml clippy.toml .clippy.toml rustfmt.toml .rustfmt.toml | manifest_inputs
  } | sha256sum | cut -d' ' -f1
)

declare -A own slice_of
while IFS=$'\t' read -r name dir; do
  # A member nested inside another member's directory is that member's input,
  # not this one's.
  excludes=()
  while IFS=$'\t' read -r _ other; do
    if [ "$other" != "$dir" ] && { [ "$dir" = . ] || [[ "$other" == "$dir"/* ]]; }; then
      excludes+=(":(exclude)$other")
    fi
  done <<< "$members"
  slices=""
  for i in "${!slice_paths[@]}"; do
    if ! slice=$(git show ":./${slice_paths[i]}" | jq -cS --arg crate "$name" "${slice_filters[i]}"); then
      echo "::error title=crate-hashes::slices filter for '${slice_paths[i]}' failed on crate '$name'" >&2
      exit 1
    fi
    slices+="slice ${slice_paths[i]}=$(sha256sum <<< "$slice" | cut -d' ' -f1)"$'\n'
  done
  slice_of[$name]=$slices
  read -ra mine <<< "${extra[$name]:-}"
  unset "extra[$name]"
  # Excludes apply to the crate dir only, never to its extra paths.
  own[$name]=$(
    {
      git ls-files -s -- "$dir" ${excludes[@]+"${excludes[@]}"}
      extras=(${extra_all[@]+"${extra_all[@]}"} ${mine[@]+"${mine[@]}"})
      [ "${#extras[@]}" -eq 0 ] || git ls-files -s -- ${extras[@]+"${extras[@]}"}
    } | manifest_inputs | sha256sum | cut -d' ' -f1
  )
done <<< "$members"
for k in "${!extra[@]}"; do
  echo "::error title=crate-hashes::extra-paths names unknown crate '$k'" >&2
  exit 1
done

while IFS=$'\t' read -r name _; do
  deps=$(jq -r --arg n "$name" '.[$n][]?' <<< "$closure" | sort)
  h=$(
    {
      echo "common=$common"
      echo "own=${own[$name]}"
      printf '%s' "${slice_of[$name]}"
      while IFS= read -r d; do
        if [ -n "$d" ]; then echo "dep $d=${own[$d]}"; fi
      done <<< "$deps"
    } | sha256sum | cut -d' ' -f1
  )
  printf '%s\t%s\n' "$name" "$h"
done <<< "$members" | jq -Rn '[inputs | split("\t") | {key: .[0], value: .[1]}] | from_entries'
