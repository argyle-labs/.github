#!/usr/bin/env bash
# Prints a JSON map crate -> sha256 of every input that can change that crate's
# build or test result. Run from the workspace root. Env: IMAGE (CI image tag),
# WORKFLOW_FILE (calling workflow path; GITHUB_WORKFLOW_REF when empty),
# EXTRA_PATHS (lines of `crate: path [path...]`; `*` applies to every crate),
# SLICES (lines of `path: jq-filter`, run with $crate over the committed file
# and hashed into that crate alone), NARROW (`true`: see action.yml `narrow`).
# Literal include!/include_str!/include_bytes!/include_dir!/sqlx::migrate!/
# #[folder] targets outside a crate are added to it automatically. Any
# unresolvable input (workflow file, path, crate, include) fails the run rather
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


workflow=${WORKFLOW_FILE:-}
# GITHUB_WORKFLOW_REF is `owner/repo/<path>@<ref>`, <path> relative to the repo
# root.
if [ -z "$workflow" ] && [ -n "${GITHUB_WORKFLOW_REF:-}" ]; then
  workflow=${GITHUB_WORKFLOW_REF#"${GITHUB_REPOSITORY:-}/"}
  workflow=${workflow%%@*}
fi
workflow_blob=""
[ -z "$workflow" ] || workflow_blob=$(git ls-files -s -- ":(top)$workflow")
if [ -z "$workflow_blob" ]; then
  echo "::error title=crate-hashes::calling workflow file '$workflow' not tracked (workflow-file / GITHUB_WORKFLOW_REF)" >&2
  exit 1
fi

# This repo's actions and workflows, as checked out for this action.
actions=$(cd "$(dirname "$0")/../.." && find actions workflows -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)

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

# Literal include!/include_str!/include_bytes!, include_dir!, sqlx::migrate! and
# rust-embed #[folder] targets outside their crate's directory count as that
# crate's extra paths. include!/include_str!/include_bytes! resolve against the
# including file's dir; include_dir!, migrate! and #[folder] name a directory
# relative to the crate root. env!("OUT_DIR") paths are build outputs and skipped.
owner() {
  local best="" best_dir="" name dir
  while IFS=$'\t' read -r name dir; do
    if [ "$dir" = . ] || [[ "$1" == "$dir"/* ]]; then
      if [ -z "$best" ] || [ "${#dir}" -gt "${#best_dir}" ] || [ "$best_dir" = . ]; then
        best=$name best_dir=$dir
      fi
    fi
  done <<< "$members"
  printf '%s\t%s\n' "$best" "$best_dir"
}
embed_macro_re='\b(include|include_str|include_bytes|include_dir|migrate)!\('
embed_re='\b(include|include_str|include_bytes|include_dir|migrate)!\( *"[^"]+" *\)|#\[folder *= *"[^"]+"\]|\b(include|include_str|include_bytes|include_dir)!\( *(concat!\( *)?env!\( *"[^"]+"'
source "$(dirname "$0")/../path-utils/normpath.sh"
idx() {
  local pre=${1%%"$2"*}
  if [ "$pre" = "$1" ]; then echo 0; else echo $((${#pre} + 1)); fi
}
code_only() {
  local in=$1 out="" i=0 n=${#1} c prev j hashes body pfx
  while [ "$i" -lt "$n" ]; do
    c=${in:i:1}
    if [ "$c" = $'\n' ]; then
      out+=' '
      i=$((i + 1))
      continue
    elif [ "${in:i:2}" = '//' ]; then
      j=$(idx "${in:i+2}" $'\n')
      [ "$j" -gt 0 ] || break
      i=$((i + 2 + j - 1))
      continue
    elif [ "${in:i:2}" = '/*' ]; then
      j=$(idx "${in:i+2}" '*/')
      [ "$j" -gt 0 ] || break
      i=$((i + 2 + j + 1))
      continue
    elif [ "$c" = "'" ] && [ "${in:i+2:1}" = "'" ]; then
      i=$((i + 3))
      continue
    elif [ "$c" = "'" ] && [ "${in:i+1:1}" = "\\" ]; then
      j=$(idx "${in:i+2}" "'")
      [ "$j" -gt 0 ] || break
      i=$((i + 2 + j))
      continue
    fi
    body="" hashes="" pfx=0
    [[ "$c" == [bc] && "${in:i+1:1}" = r ]] && pfx=1
    if [[ "$c" = r || "$pfx" -eq 1 ]] && [[ "$i" -eq 0 || ! "${in:i-1:1}" =~ [A-Za-z0-9_] ]] && [[ "${in:i+1+pfx}" =~ ^(#*)\" ]]; then
      hashes=${BASH_REMATCH[1]}
      j=$(idx "${in:i+pfx+2+${#hashes}}" "\"$hashes")
      [ "$j" -gt 0 ] || break
      body=${in:i+pfx+2+${#hashes}:j-1}
      i=$((i + pfx + 2 + ${#hashes} + j + ${#hashes}))
    elif [ "$c" = '"' ]; then
      j=$((i + 1))
      while [ "$j" -lt "$n" ] && [ "${in:j:1}" != '"' ]; do
        [ "${in:j:1}" = "\\" ] && j=$((j + 1))
        j=$((j + 1))
      done
      [ "$j" -lt "$n" ] || break
      body=${in:i+1:j-i-1}
      i=$((j + 1))
    else
      out+=$c
      i=$((i + 1))
      continue
    fi
    prev=$(sed -E 's/[[:space:]]+$//' <<< "$out")
    prev=${prev: -1}
    if [[ "$prev" == [\(=,] && "$body" != *'"'* ]]; then
      out+="\"$body\""
    else
      out+='""'
    fi
  done
  printf '%s\n' "$out"
}
unliteral() {
  local macros literals bare
  macros=$(grep -oE "$embed_macro_re" <<< "$1" | grep -c . || true)
  literals=$(grep -oE "$embed_re" <<< "$1" | grep -cv '^#' || true)
  bare=$(grep -oE "\bmigrate!\( *\)" <<< "$1" | grep -c . || true)
  [ "$macros" -gt $((literals + bare)) ]
}
balance() {
  local bare opens closes
  bare=$(sed -E 's/"[^"]*"//g' <<< "$1")
  opens=${bare//[^(]/} closes=${bare//[^)]/}
  echo $((${#opens} - ${#closes}))
}
while IFS= read -r file; do
  stripped=$(perl -0pe 's{((?<![A-Za-z0-9_])[bc]?r(#*)".*?"\2|(?:(?<![A-Za-z0-9_])[bc])?"(?:\\.|[^"\\])*"|\x27(?:\\.|[^\x27\\\n])\x27|//[^\n]*)|/\*.*?\*/}{defined $1 ? $1 : $& =~ s/[^\n]//gr}gse' "$file")
  mapfile -t src <<< "$stripped"
  while IFS= read -r hit; do
    ln=${hit%%:*}
    raw=${hit#*:}
    line=$(code_only "$raw")
    if unliteral "$line"; then
      start=$ln
      depth=$(balance "$line")
      while [ "$depth" -gt 0 ]; do
        if [ "$ln" -ge "${#src[@]}" ] || [ $((ln - start)) -ge 50 ]; then
          echo "::error title=crate-hashes::$file has an embed whose parentheses never close" >&2
          exit 1
        fi
        raw+=$'\n'${src[ln]}
        depth=$((depth + $(balance "$(code_only "${src[ln]}")")))
        ln=$((ln + 1))
      done
      line=$(code_only "$raw")
      if unliteral "$line"; then
        echo "::error title=crate-hashes::$file has a non-literal embed; add an extra-paths entry instead" >&2
        exit 1
      fi
    fi
    IFS=$'\t' read -r crate cdir < <(owner "$file")
    [ -n "$crate" ] || continue
    while IFS= read -r arg; do
      if [[ "$arg" == *'env!('* ]]; then
        [[ "$arg" =~ env!\(\ *\"OUT_DIR\"$ ]] && continue
        echo "::error title=crate-hashes::$file uses env!() in an include path; add an extra-paths entry instead" >&2
        exit 1
      fi
      path=$(sed -E 's/^[^"]*"([^"]+)".*$/\1/' <<< "$arg")
      base=$(dirname "$file")
      dir_arg=false
      if [[ "$arg" =~ ^(#|include_dir!|migrate!) ]]; then
        dir_arg=true
        base=$cdir
      fi
      # shellcheck disable=SC2016 # literal variable names
      for v in '${CARGO_MANIFEST_DIR}' '$CARGO_MANIFEST_DIR'; do
        if [[ "$path" == "$v"* ]]; then
          path=.${path#"$v"}
          base=$cdir
        fi
      done
      if [[ "$path" == *'$'* ]]; then
        echo "::error title=crate-hashes::$file embeds '$path' with an unresolvable variable; add an extra-paths entry instead" >&2
        exit 1
      fi
      if $dir_arg; then
        target=$(normpath "$base/$path")
      else
        target=$(normpath "$base/$(dirname "$path")")
      fi
      if [ "$cdir" = . ]; then
        case "$target" in ..|../*) ;; *) continue ;; esac
      elif [ "$target" = "$cdir" ] || [[ "$target" == "$cdir"/* ]]; then
        continue
      fi
      if [ -z "$(git ls-files -- "$target")" ]; then
        echo "::error title=crate-hashes::$file embeds '$path' but '$target' has no tracked files" >&2
        exit 1
      fi
      if ! $dir_arg && [ -z "$(git ls-files -- "$base/$path")" ]; then
        echo "::error title=crate-hashes::$file embeds '$path' but it is not a tracked file" >&2
        exit 1
      fi
      extra[$crate]="${extra[$crate]:-} $target"
    done < <(grep -oE "$embed_re" <<< "$line")
  done < <(grep -nE "$embed_macro_re|#\\[folder" <<< "$stripped" || true)
done < <(git grep -lE "(^|[^A-Za-z0-9_])${embed_macro_re#\\b}|#\\[folder" -- '*.rs' || true)

narrow=$(dirname "$0")/narrow.pl
declare -A lock_of meta_of
if [ "${NARROW:-false}" = true ]; then
  if [ -z "${GITHUB_JOB:-}" ]; then
    echo "::error title=crate-hashes::narrow needs GITHUB_JOB to pick the calling job's block" >&2
    exit 1
  fi
  job_text=$(git show ":$workflow" | perl "$narrow" job "$GITHUB_JOB")
  shared=$(cd "$(dirname "$0")/../.." && pwd)
  mapfile -t queue < <(grep -oE 'argyle-labs/\.github/\.github/actions/[A-Za-z0-9_-]+@' <<< "$job_text" \
    | sed -E 's#.*actions/([^@]+)@#\1#' | sort -u)
  if [ "${#queue[@]}" -eq 0 ]; then
    echo "::error title=crate-hashes::narrow found no shared actions in job '$GITHUB_JOB'" >&2
    exit 1
  fi
  declare -A seen=()
  while ((${#queue[@]})); do
    a=${queue[0]}
    queue=("${queue[@]:1}")
    [ -n "${seen[$a]:-}" ] && continue
    if [ ! -d "$shared/actions/$a" ]; then
      echo "::error title=crate-hashes::job '$GITHUB_JOB' uses '$a', which is not a shared action" >&2
      exit 1
    fi
    seen[$a]=1
    while IFS= read -r dep; do
      queue+=("$dep")
    done < <(grep -rhoE 'argyle-labs/\.github/\.github/actions/[A-Za-z0-9_-]+@|GITHUB_ACTION_PATH}?/\.\./[A-Za-z0-9_-]+/' "$shared/actions/$a" \
      | sed -E 's#.*actions/([^@]+)@#\1#; s#.*/\.\./([^/]+)/#\1#')
  done
  actions=$( {
    cd "$shared/actions" && printf '%s\0' "${!seen[@]}" | LC_ALL=C sort -z | xargs -0 -I{} find {} -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
    cd "$shared" && find lib -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r sha256sum
  } | sha256sum | cut -d' ' -f1)
  workflow_blob="job $GITHUB_JOB $(sha256sum <<< "$job_text" | cut -d' ' -f1)"
  root_manifest=$(git show ":./Cargo.toml" | perl "$narrow" manifest | sha256sum | cut -d' ' -f1)
  mapfile -t names < <(cut -f1 <<< "$members")
  while IFS=$'\t' read -r name h; do
    lock_of[$name]=$h
  done < <(git show ":./Cargo.lock" | perl "$narrow" lock "${names[@]}")
  while IFS=$'\t' read -r name h; do
    meta_of[$name]=$h
  done < <(jq -r '.workspace_members as $ids
    | .packages[] | select(.id as $id | $ids | index($id))
    | [.name, (del(.id, .manifest_path) | .targets |= map(del(.src_path)) | .dependencies |= map(del(.path)) | tojson)]
    | @tsv' <<< "$meta" | while IFS=$'\t' read -r name json; do printf '%s\t%s\n' "$name" "$(sha256sum <<< "$json" | cut -d' ' -f1)"; done)
  for n in "${names[@]}"; do
    if [ -z "${lock_of[$n]:-}" ] || [ -z "${meta_of[$n]:-}" ]; then
      echo "::error title=crate-hashes::narrow could not resolve '$n' in Cargo.lock or cargo metadata" >&2
      exit 1
    fi
  done
  common=$(
    {
      echo "image=${IMAGE:-}"
      echo "workflow=$workflow_blob"
      echo "actions=$actions"
      echo "manifest=$root_manifest"
      rustc -vV 2>/dev/null || true
      git ls-files -s -- ':(glob)rust-toolchain*' .cargo/config.toml
    } | sha256sum | cut -d' ' -f1
  )
else
  common=$(
    {
      echo "image=${IMAGE:-}"
      echo "workflow=$workflow_blob"
      echo "actions=$actions"
      rustc -vV 2>/dev/null || true
      git ls-files -s -- Cargo.lock Cargo.toml ':(glob)rust-toolchain*' .cargo/config.toml
    } | sha256sum | cut -d' ' -f1
  )
fi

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
      [ -z "${meta_of[$name]:-}" ] || echo "meta=${meta_of[$name]}"
    } | sha256sum | cut -d' ' -f1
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
      [ -z "${lock_of[$name]:-}" ] || echo "lock=${lock_of[$name]}"
      while IFS= read -r d; do
        if [ -n "$d" ]; then echo "dep $d=${own[$d]}"; fi
      done <<< "$deps"
    } | sha256sum | cut -d' ' -f1
  )
  printf '%s\t%s\n' "$name" "$h"
done <<< "$members" | jq -Rn '[inputs | split("\t") | {key: .[0], value: .[1]}] | from_entries'
