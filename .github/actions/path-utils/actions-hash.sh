#!/bin/bash
# actions_hash <shared-dir> <action>...: sha256 over every file of the named
# shared actions and each shared action they reach, through
# `argyle-labs/.github/.github/actions/<name>@` uses and
# `$GITHUB_ACTION_PATH/../<name>/` script references (both must name a shared
# action), plus any other `../<name>` path naming a shared action dir
# (`$(dirname "$0")/../<name>`, `$here/../<name>`), plus `lib/`.
actions_hash() {
  local shared=$1 a dep digest
  shift
  local queue=("$@")
  local -A seen=()
  while ((${#queue[@]})); do
    a=${queue[0]}
    queue=("${queue[@]:1}")
    [ -n "${seen[$a]:-}" ] && continue
    if [ ! -d "$shared/actions/$a" ]; then
      echo "::error title=actions-hash::'$a' is not a shared action" >&2
      return 1
    fi
    seen[$a]=1
    while IFS= read -r dep; do
      queue+=("$dep")
    done < <(grep -rhoE 'argyle-labs/\.github/\.github/actions/[A-Za-z0-9_-]+@|GITHUB_ACTION_PATH}?/\.\./[A-Za-z0-9_-]+/' "$shared/actions/$a" | sed -E 's#.*actions/([^@]+)@#\1#; s#.*/\.\./([^/]+)/#\1#')
    while IFS= read -r dep; do
      [ -d "$shared/actions/$dep" ] && queue+=("$dep")
    done < <(grep -rhoE '\.\./[A-Za-z0-9_-]+' "$shared/actions/$a" | cut -c4- | sort -u)
  done
  digest=$(cd "$shared/actions" && printf '%s\0' "${!seen[@]}" | LC_ALL=C sort -z | xargs -0 -I{} find {} -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
  { echo "$digest"; cd "$shared" && find lib -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum; } | sha256sum | cut -d' ' -f1
}
