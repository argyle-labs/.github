#!/usr/bin/env bash
set -euo pipefail

if [ ! -f Cargo.lock ]; then
  [ -z "${VERSION:-}" ] || { echo "::error::no Cargo.lock; cannot pin the orca crates to $VERSION"; exit 1; }
  echo "no Cargo.lock; skipping"; exit 0
fi
here=$(cd "$(dirname "$0")" && pwd)
export CARGO_NET_RETRY=${CARGO_NET_RETRY:-5}
entries() {
  awk -v want="$1" '
    function flush() { if (n == want) print v, (s == "" ? "-" : s) }
    /^\[\[package\]\]/ { flush(); n = v = s = ""; next }
    /^name = /         { gsub(/"/, "", $3); n = $3 }
    /^version = /      { gsub(/"/, "", $3); v = $3 }
    /^source = /       { gsub(/"/, "", $3); s = $3 }
    END                { flush() }
  ' Cargo.lock
}
transient='network|timed? ?out|connection|could not resolve|failed to (download|get|fetch|query|update)|spurious|tls|ssl|reset by peer|50[234]'
to=(); command -v timeout >/dev/null && to=(timeout 300)
retry() {
  local attempts=3 n rc log
  log=$(mktemp)
  for n in $(seq 1 "$attempts"); do
    rc=0
    ${to[@]+"${to[@]}"} "$@" > >(tee "$log") 2>&1 || rc=$?
    [ "$rc" -eq 0 ] && { rm -f "$log"; return 0; }
    if [ "$rc" -ne 124 ] && ! grep -qiE "$transient" "$log"; then
      echo "::error title=cargo update failed::$* failed (exit $rc, not a network error)"
      rm -f "$log"; return 1
    fi
    if [ "$n" -eq "$attempts" ]; then
      echo "::error title=cargo update failed::$* failed after $attempts attempts"
      rm -f "$log"; return 1
    fi
    echo "::warning title=cargo update retry::attempt $n/$attempts failed; retrying in $((n * 30))s"
    sleep $((n * 30))
  done
}
pin() {
  P="$1" V="$2" perl -0777 -i -pe '
    my ($p, $v) = ($ENV{P}, $ENV{V});
    my $line = sub {
      my $l = shift;
      if ($l =~ /^\s*([\w-]+)\s*=\s*\{.*\}/) {
        my $key = $1;
        my ($pkg) = $l =~ /package\s*=\s*"([^"]*)"/;
        $main::hits += $l =~ s/version\s*=\s*"[^"]*"/version = "=$v"/ if ($pkg // $key) eq $p;
      } elsif ($l =~ /^\s*\Q$p\E\s*=\s*"/) {
        $main::hits += $l =~ s/=\s*"[^"]*"/= "=$v"/;
      }
      $l;
    };
    my @parts = split /^(?=\s*\[)/m;
    for (@parts) {
      if (/\A\s*\[(?:[^\]]*\.)?(?:dev-|build-)?dependencies\.([^\]\s]+)\]/) {
        (my $key = $1) =~ s/["\x27]//g;
        my ($pkg) = /^\s*package\s*=\s*"([^"]*)"/m;
        $main::hits += s/^(\s*version\s*=\s*)"[^"]*"/$1"=$v"/m if ($pkg // $key) eq $p;
      } else {
        $_ = join "", map { $line->($_) } split /(?<=\n)/;
      }
    }
    $_ = join "", @parts;
    END { print STDERR (($main::hits // 0) . "\n") }
  ' "${manifests[@]}" 2>&1 >/dev/null | awk '{ s += $1 } END { print s + 0 }'
}
manifests=()
while IFS= read -r f; do manifests+=("$f"); done < <(git ls-files -- '*Cargo.toml' 2>/dev/null)
[ "${#manifests[@]}" -gt 0 ] || while IFS= read -r f; do manifests+=("$f"); done < <(find . -name Cargo.toml -not -path './target/*')

published() {
  local index=${1#sparse+} name=$2
  index=${index%/}
  curl -fsSL --retry 3 --retry-all-errors --max-time 30 "$index/${name:0:2}/${name:2:2}/$name" | jq -r 'select(.yanked | not) | .vers'
}

crates=(orca-plugin-toolkit orca-plugin-toolkit-build)
if [ "${#manifests[@]}" -gt 0 ]; then
  while IFS= read -r c; do
    case " ${crates[*]} " in *" $c "*) ;; *) crates+=("$c") ;; esac
  done < <(perl -ne 'print "$1\n" while /(?:package\s*=\s*"|^\s*|dependencies\.)(orca-[a-z0-9-]+)(?="|\s*=|\])/g' "${manifests[@]}" | sort -u)
fi

git_main='git+https://github.com/argyle-labs/orca?branch=main#'
git_deps=()
pins=()
plain=()
v=${VERSION:-}
for p in "${crates[@]}"; do
  found=(); while IFS= read -r e; do found+=("$e"); done < <(entries "$p")
  [ "${#found[@]}" -le 1 ] || { echo "::error::Cargo.lock has ${#found[@]} entries for $p (${found[*]}); expected one"; exit 1; }
  if [ -z "${found[0]:-}" ]; then
    [ -z "${VERSION:-}" ] || [ "$p" != orca-plugin-toolkit ] || { echo "::error::$p is not in Cargo.lock; cannot pin it to $VERSION"; exit 1; }
    echo "$p: not in Cargo.lock; skipping"; continue
  fi
  src=${found[0]#* }
  case "$src" in
    "$git_main"*) git_deps+=("$p"); continue ;;
  esac
  case "$src" in
    sparse+*) ;;
    *) [ -z "${VERSION:-}" ] || { echo "::error::$p comes from ${src/#-/a path or workspace member}, not a registry; cannot pin it to $VERSION"; exit 1; } ;;
  esac
  case "$src" in
    -) echo "$p: workspace member or path dependency; skipping" ;;
    sparse+*)
      if [ -z "$v" ]; then
        v=$(INDEX_URL=$src /bin/bash "$here/../crate-latest/latest.sh" orca-plugin-toolkit) || { echo "::error::index lookup for orca-plugin-toolkit failed ($src)"; exit 1; }
        [ -n "$v" ] || { echo "::error::no published (non-yanked) version of orca-plugin-toolkit in $src"; exit 1; }
      fi
      if [ "$p" != orca-plugin-toolkit ] || [ -n "${VERSION:-}" ]; then
        vers=$(published "$src" "$p") || { echo "::error::index lookup for $p failed ($src)"; exit 1; }
        grep -qxF -- "$v" <<< "$vers" || { echo "::error title=toolkit lockstep::$p has no published (non-yanked) $v in $src; orca-plugin-toolkit and $p are pinned to the same version"; exit 1; }
      fi
      n=$(pin "$p" "$v")
      [ "$n" -gt 0 ] || { echo "::error::no manifest requirement for $p was rewritten to =$v"; exit 1; }
      pins+=("$p@$v")
      ;;
    *) echo "$p: $src is not a sparse index; plain cargo update"; plain+=("$p") ;;
  esac
done
orca_git_entries() {
  awk -v src="$git_main" '
    function flush() { if (n ~ /^orca-/ && index(s, src) == 1) print n, substr(s, length(src) + 1) }
    /^\[\[package\]\]/ { flush(); n = v = s = ""; next }
    /^name = /         { gsub(/"/, "", $3); n = $3 }
    /^source = /       { gsub(/"/, "", $3); s = $3 }
    END                { flush() }
  ' Cargo.lock
}
main_sha() {
  local url=$1 out
  out=$(git ls-remote "$url" refs/heads/main) || { echo "::error title=orca main lookup failed::git ls-remote $url refs/heads/main failed" >&2; return 1; }
  out=${out%%[[:space:]]*}
  [[ "$out" =~ ^[0-9a-f]{40}$ ]] || { echo "::error title=orca main lookup failed::$url has no refs/heads/main" >&2; return 1; }
  echo "$out"
}
if [ "${#git_deps[@]}" -gt 0 ]; then
  while read -r n _; do
    case " ${git_deps[*]} " in *" $n "*) ;; *) git_deps+=("$n") ;; esac
  done < <(orca_git_entries)
  case "${VERSION:-}" in
    *#*) sha=${VERSION#*#} ;;
    *)
      mirror=${ORCA_GIT_URL:-https://github.com/argyle-labs/orca}
      sha=$(main_sha "$mirror")
      server=${GITHUB_SERVER_URL:-}
      upstream=${ORCA_UPSTREAM_GIT_URL-${server:+$server/argyle-labs/orca}}
      case "$upstream" in ""|https://github.com/*) ;; *)
        tries=${ORCA_MIRROR_TRIES:-6}
        for n in $(seq 1 "$tries"); do
          up=$(main_sha "$upstream")
          [ "$up" != "$sha" ] || break
          if [ "$n" -eq "$tries" ]; then
            echo "::error title=orca mirror lags::$mirror main is $sha but $upstream main is $up after $tries checks; refusing to build against a stale toolkit. Check the push mirror on $upstream, then re-run."
            exit 1
          fi
          echo "::warning title=orca mirror lags::$mirror main is $sha, $upstream main is $up; re-checking in 30s ($n/$tries)"
          sleep 30
          sha=$(main_sha "$mirror")
        done
        ;;
      esac
      ;;
  esac
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::'$sha' is not a full git sha"; exit 1; }
  echo "orca main: $sha"
  for p in "${git_deps[@]}"; do
    at=$(orca_git_entries | awk -v p="$p" '$1 == p { print $2 }')
    [ -n "$at" ] && [ "$at" != "$sha" ] || continue
    retry cargo update -p "$p" --precise "$sha"
  done
  stale=$(orca_git_entries | awk -v want="$sha" '$2 != want { print $1 "#" $2 }' | paste -sd, -)
  [ -z "$stale" ] || { echo "::error title=orca crates not at orca main $sha::$stale"; exit 1; }
fi
for pv in ${pins[@]+"${pins[@]}"}; do
  retry cargo update -p "${pv%@*}" --precise "${pv#*@}"
done
for p in ${plain[@]+"${plain[@]}"}; do
  retry cargo update -p "$p"
done

if [ -n "${VERSION:-}" ] && [ "${#git_deps[@]}" -eq 0 ]; then
  stray=$(awk -v want="$VERSION" '
    function flush() { if (n ~ /^orca-/ && (v != want || s !~ /^sparse\+/)) print n "@" v (s ~ /^sparse\+/ ? "" : " (" (s == "" ? "path" : s) ")") }
    /^\[\[package\]\]/ { flush(); n = v = s = ""; next }
    /^name = /         { gsub(/"/, "", $3); n = $3 }
    /^version = /      { gsub(/"/, "", $3); v = $3 }
    /^source = /       { gsub(/"/, "", $3); s = $3 }
    END                { flush() }
  ' Cargo.lock | paste -sd, -)
  [ -z "$stray" ] || { echo "::error title=orca crates not at $VERSION::$stray"; exit 1; }
  [ "$(entries orca-plugin-toolkit | cut -d' ' -f1)" = "$VERSION" ] \
    || { echo "::error::Cargo.lock has no orca-plugin-toolkit entry at exactly $VERSION"; exit 1; }
fi

versions=()
for p in "${crates[@]}" ${git_deps[@]+"${git_deps[@]}"}; do
  case " ${versions[*]-} " in *" $p@"*) continue ;; esac
  e=$(entries "$p")
  case "$e" in ""|*" -") continue ;; esac
  v=${e%% *}
  case "${e#* }" in "$git_main"*) v="$v#${e##*#}" ;; esac
  echo "$p $v"
  versions+=("$p@$v")
done
out=$(IFS=,; echo "${versions[*]-}")
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "versions=$out" >> "$GITHUB_OUTPUT"
fi
exit 0
