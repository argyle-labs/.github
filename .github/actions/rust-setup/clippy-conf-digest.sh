#!/bin/bash
# Digest over every tracked clippy.toml / .clippy.toml (path + content). sccache keys
# on CARGO_* env but never reads clippy config, so rust-setup exports this as CARGO_CI_CLIPPY_CONF.
set -euo pipefail
cd "${1:-.}"
git -c core.quotePath=false ls-files -z -- ':(glob)**/clippy.toml' ':(glob)**/.clippy.toml' \
  | LC_ALL=C sort -z \
  | while IFS= read -r -d '' f; do
      printf '%s\t%s\n' "$f" "$(sha256sum < "$f" | cut -d' ' -f1)"
    done \
  | sha256sum | cut -d' ' -f1
