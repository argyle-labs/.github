#!/bin/bash
# actions_hash <shared-dir> <action>...: sha256 over every file of the named
# shared actions and each shared action they reach, through
# `argyle-labs/.github/.github/actions/<name>@` uses and
# `$GITHUB_ACTION_PATH/../<name>/` script references (both must name a shared
# action), plus any other `../<name>` path naming a shared action dir
# (`$(dirname "$0")/../<name>`, `$here/../<name>`), plus `lib/`. READMEs,
# Markdown, test scripts, fixtures and test dirs are skipped.
behaviour_files() {
  find "$@" -type f ! -name 'README*' ! -name '*.md' ! -name test.sh ! -name 'test-*.sh' ! -path '*/fixtures/*' ! -path '*/test/*' -print0
}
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
    done < <(behaviour_files "$shared/actions/$a" | xargs -0 grep -hoE 'argyle-labs/\.github/\.github/actions/[A-Za-z0-9_-]+@|GITHUB_ACTION_PATH}?/\.\./[A-Za-z0-9_-]+/' | sed -E 's#.*actions/([^@]+)@#\1#; s#.*/\.\./([^/]+)/#\1#')
    while IFS= read -r dep; do
      [ -d "$shared/actions/$dep" ] && queue+=("$dep")
    done < <(behaviour_files "$shared/actions/$a" | xargs -0 grep -hoE '\.\./[A-Za-z0-9_-]+' | cut -c4- | sort -u)
  done
  digest=$(cd "$shared/actions" && behaviour_files "${!seen[@]}" | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
  { echo "$digest"; cd "$shared" && behaviour_files lib | LC_ALL=C sort -z | xargs -0 sha256sum; } | sha256sum | cut -d' ' -f1
}
