#!/bin/bash
strip_versions() {
  case "$1" in
    Cargo.lock | */Cargo.lock)
      awk '
        function flush() {
          if (!src) gsub(/\nversion = "[^"]*"/, "", blk)
          printf "%s", blk
          blk = ""; src = 0
        }
        /^\[\[package\]\]/ { flush() }
        { blk = blk $0 "\n" }
        /^source = / { src = 1 }
        END { flush() }'
      ;;
    *)
      awk '
        /^[[:space:]]*\[/ { sec = $0; gsub(/[[:space:]]|#.*/, "", sec) }
        (sec == "[package]" || sec == "[workspace.package]") && /^[[:space:]]*version[[:space:]]*(\.[[:space:]]*workspace[[:space:]]*)?=/ { next }
        /(^|[{,[:space:]])path[[:space:]]*=/ { gsub(/,?[[:space:]]*version[[:space:]]*=[[:space:]]*"[^"]*"/, "") }
        { print }'
      ;;
  esac
}

manifest_inputs() {
  local meta path digest
  while IFS=$'\t' read -r meta path; do
    case "$path" in
      Cargo.toml | */Cargo.toml | Cargo.lock | */Cargo.lock)
        digest=$(git show ":./$path" | strip_versions "$path" | sha256sum | cut -d' ' -f1)
        meta="${meta%% *} $digest ${meta##* }"
        ;;
    esac
    printf '%s\t%s\n' "$meta" "$path"
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  "$@"
fi
