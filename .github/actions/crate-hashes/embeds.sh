#!/usr/bin/env bash
# Reads `name<TAB>dir` member lines on stdin; prints `crate<TAB>path` for each
# embed target outside its crate.
set -euo pipefail

members=$(cat)

# Literal include!/include_str!/include_bytes!, include_dir!, sqlx::migrate! and
# rust-embed #[folder] targets outside their crate's directory count as that
# crate's extra paths. include!/include_str!/include_bytes! resolve against the
# including file's dir; include_dir!, migrate! and #[folder] name a directory
# relative to the crate root. include_str!/include_bytes! count the file alone;
# include! counts its directory, since included source can reach its siblings.
# env!("OUT_DIR") paths are build outputs and skipped.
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
      if $dir_arg || [[ "$arg" =~ ^include_(str|bytes)! ]]; then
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
      printf '%s\t%s\n' "$crate" "$target"
    done < <(grep -oE "$embed_re" <<< "$line")
  done < <(grep -nE "$embed_macro_re|#\\[folder" <<< "$stripped" || true)
done < <(git grep -lE "(^|[^A-Za-z0-9_])${embed_macro_re#\\b}|#\\[folder" -- '*.rs' || true)
